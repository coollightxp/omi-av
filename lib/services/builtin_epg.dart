import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/epg_program.dart';
import '../models/epg_source.dart';
import '../models/playlist_source.dart';
import 'builtin_catalog.dart';
import 'yangshipin_epg.dart';

/// 内置节目单（央视网 + 央视频官方 EPG）。
///
/// 频道清单来自「内置央视频道」，节目单由两个官方接口拼成一份 XMLTV 缓存：
/// * 央视网那 20 个台（tvg-id `cctv1…`）：央视网公开接口按天取；
/// * 央视频那批台（tvg-id `ysp-<pid>` / `ysp-sat-<pid>`）：央视频官方
///   EPG 接口按 pid 取，覆盖央视频道、卫视、CGTN 等。
///
/// 两个接口给的 channel id 与内置清单的 tvg-id 完全一致，匹配零歧义；
/// 不依赖 epg.pw 之类的第三方节目单站点是否还活着。
///
/// 缓存按天更新（默认 1 天）。用户在 EPG 页仍可自己添加任意 xmltv 源，
/// 内置这个只是「开箱就有节目单」的默认项，随时可以换掉。
class BuiltinEpg {
  BuiltinEpg._();

  /// 作为 EpgSource 接入时的固定 id / 地址
  static const String sourceId = 'omi-builtin-epg';
  static const String localUrl = 'local://builtin-epg';
  static const String displayName = '内置节目单（央视网+央视频）';

  static const String _kCache = 'builtin_epg_cache';
  static const String _kAt = 'builtin_epg_at';
  static const String _kDays = 'builtin_epg_interval_days';

  /// 生成后的 XMLTV 文本（没有就返回 null）
  static Future<String?> readCache() async {
    final p = await SharedPreferences.getInstance();
    final s = p.getString(_kCache);
    if (s == null || s.trim().isEmpty) return null;
    return s;
  }

  static Future<DateTime?> fetchedAt() async {
    final p = await SharedPreferences.getInstance();
    final ms = p.getInt(_kAt);
    return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  static Future<int> intervalDays() async {
    final p = await SharedPreferences.getInstance();
    return p.getInt(_kDays) ?? 1;
  }

  static Future<void> setIntervalDays(int days) async {
    final p = await SharedPreferences.getInstance();
    await p.setInt(_kDays, days.clamp(0, 30));
  }

  /// 缓存里有多少条节目（界面显示用）
  static Future<int> programCount() async {
    final xml = await readCache();
    if (xml == null) return 0;
    return RegExp(r'<programme\b').allMatches(xml).length;
  }

  /// 最近一次自动刷新内置节目单的失败原因（成功则清空）。
  /// 自动刷新是静默的，失败后界面只能看到日期停在旧值；
  /// 设置页用它把真实原因显示出来
  static String? lastAutoUpdateError;

  /// 距上次抓取跨了几个自然日（按年月日，不是 24 小时滚动窗口）。
  ///
  /// 关键区别：昨天 22:00 抓的、今天 08:00 打开，`difference(at).inDays`
  /// 算的是 10 小时 = 0 天，会误判「还新鲜」而不刷新；按自然日算跨了 1 天，
  /// 才能在每天第一次打开时拉一次新节目单。同一天内再打开返回 0，不重复拉。
  static int _daysSinceFetch(DateTime at) {
    final now = DateTime.now();
    final a = DateTime(at.year, at.month, at.day);
    final b = DateTime(now.year, now.month, now.day);
    return b.difference(a).inDays;
  }

  /// 到期就后台刷一次（启动时调，失败静默）。
  /// 返回是否真的更新了数据——只有更新过才需要让界面重解析。
  static Future<bool> maybeAutoRefresh() async {
    final days = await intervalDays();
    if (days <= 0) return false;
    final at = await fetchedAt();
    final xml = await readCache();
    if (xml != null && at != null && _daysSinceFetch(at) < days) {
      return false;
    }
    final (ok, msg) = await refresh();
    if (!ok) lastAutoUpdateError = msg;
    return ok;
  }

  /// 抓今天 + 明天两天的节目单，拼成 XMLTV 落地。
  /// 返回 (成功?, 说明)。
  static Future<(bool, String)> refresh({bool force = false}) async {
    if (!force) {
      final days = await intervalDays();
      final at = await fetchedAt();
      final xml = await readCache();
      if (xml != null && days > 0 && at != null && _daysSinceFetch(at) < days) {
        return (true, '当前节目单已是最新');
      }
    }

    // 频道集合取内置清单里的央视网频道（tvg-id 就是接口要的 slug）
    final listText = await _readCctvList();
    final channels = _parseChannels(listText);
    var slugs = channels
        .map((c) => c.id.toLowerCase())
        .where((id) => RegExp(r'^cctv[0-9a-z+]+$').hasMatch(id))
        .toList();
    // 去重且保序
    slugs = <String>{...slugs}.toList();
    // 央视频那批台（ysp-*）：接口不认央视频 pid，但同一路 CCTV 频道的节目
    // 跟央视网完全一致，按台号映射过去复用（见 _toXmltv）
    final mirrors = channels
        .where((c) => c.id.toLowerCase().startsWith('ysp-'))
        .where((c) => _cctvEquivalent(c.name) != null)
        .toList();
    if (slugs.isEmpty) {
      try {
        slugs = await BuiltinCatalog.fetchSlugs();
      } catch (e) {
        return (false, '取不到频道列表：$e');
      }
    }
    if (slugs.isEmpty) return (false, '没有可用的央视频道');

    final now = DateTime.now();
    final merged = <String, dynamic>{};
    for (final day in [now, now.add(const Duration(days: 1))]) {
      try {
        final data =
            await BuiltinCatalog.fetchEpgRaw(slugs, BuiltinCatalog.ymdOf(day));
        data.forEach((k, v) {
          if (v is! Map) return;
          final target = merged.putIfAbsent(k, () => {
                'channelName': v['channelName'] ?? k,
                'list': <Map>[],
              });
          final list = v['list'];
          if (list is List) {
            (target['list'] as List).addAll(list.whereType<Map>());
          }
        });
      } catch (e) {
        debugPrint('[BuiltinEpg] 取 ${BuiltinCatalog.ymdOf(day)} 失败: $e');
      }
    }

    // 央视频那批台（ysp-*）：直接按 pid 拉央视频官方节目单。
    // 这是内置清单里数量最多的一组（央视频道 + 卫视 + CGTN），
    // 接口给的就是官方节目单，不再依赖 epg.pw 之类的第三方源。
    final yspPrograms = await _fetchYangshipinPrograms(channels);

    if (merged.isEmpty && yspPrograms.isEmpty) {
      return (false, '央视网 / 央视频节目单接口都没有返回数据（网络或接口变动）');
    }

    final xml = _toXmltv(merged, slugs, mirrors, channels, yspPrograms);
    final count = RegExp(r'<programme\b').allMatches(xml).length;
    if (count < 200) {
      return (false, '只取到 $count 条节目，疑似不完整，保留旧节目单');
    }

    final p = await SharedPreferences.getInstance();
    await p.setString(_kCache, xml);
    await p.setInt(_kAt, DateTime.now().millisecondsSinceEpoch);
    lastAutoUpdateError = null;
    final yspNote =
        yspPrograms.isEmpty ? '' : ' + ${yspPrograms.length} 个央视频台';
    return (true, '已更新 ${merged.length} 个频道$yspNote / $count 条节目');
  }

  /// 按 pid 拉央视频官方节目单，返回「内置清单 tvg-id → 节目列表」。
  ///
  /// `ysp-600001859` / `ysp-sat-600002309` 两种 id 都取末尾数字作为 pid。
  /// 任何一个台失败都只是少一个台，不影响其它频道。
  static Future<Map<String, List<EpgProgram>>> _fetchYangshipinPrograms(
    List<_WebChannel> channels,
  ) async {
    final pidToId = <String, String>{};
    for (final ch in channels) {
      final pid = _pidOf(ch.id);
      if (pid != null) pidToId[pid] = ch.id;
    }
    if (pidToId.isEmpty) return const {};
    try {
      final byPid = await YangshipinEpg.fetch(
        pidToId.keys.toList(growable: false),
      );
      final out = <String, List<EpgProgram>>{};
      byPid.forEach((pid, list) {
        final id = pidToId[pid];
        if (id == null || list.isEmpty) return;
        out[id] = [
          for (final p in list)
            EpgProgram(
              id: p.id,
              channelId: id,
              title: p.title,
              startTime: p.startTime,
              endTime: p.endTime,
            ),
        ];
      });
      return out;
    } catch (e) {
      debugPrint('[BuiltinEpg] 央视频节目单获取失败: $e');
      return const {};
    }
  }

  /// `ysp-600001859` / `ysp-sat-600002309` → `600001859` / `600002309`
  static String? _pidOf(String id) {
    final m = RegExp(r'^ysp-(?:sat-)?(\d+)$').firstMatch(id.toLowerCase());
    return m?.group(1);
  }

  // ==================== 内部 ====================

  static Future<String> _readCctvList() async {
    final p = await SharedPreferences.getInstance();
    final cached = p.getString('builtin_cctv_cache');
    if (cached != null && cached.trim().isNotEmpty) return cached;
    try {
      return await rootBundle.loadString(PlaylistSource.builtinCctvAsset);
    } catch (_) {
      return '';
    }
  }

  /// 从清单里逐条取「tvg-id + 台名」。
  ///
  /// 央视网那 20 条 id 是 `cctv1 … cctv17 / cctv5plus / cctveurope`，
  /// 央视频那 63 条是 `ysp-<pid>` / `ysp-sat-<pid>`，两种都要。
  static List<_WebChannel> _parseChannels(String m3u) {
    final re = RegExp(r'#EXTINF:[^\r\n]*tvg-id="([^"]+)"[^\r\n]*,([^\r\n]*)');
    final out = <_WebChannel>[];
    for (final m in re.allMatches(m3u)) {
      final id = m.group(1)!.trim();
      final name = m.group(2)!.trim();
      if (id.isEmpty || name.isEmpty) continue;
      out.add(_WebChannel(id, name));
    }
    return out;
  }

  /// 台名 → 央视网接口的 slug：`CCTV1` / `CCTV-1 综合` → `cctv1`，
  /// `CCTV-5+` / `CCTV5PLUS` → `cctv5plus`。
  ///
  /// 字母后缀要排除：`CCTV4K` 是 4K 超高清，不是 CCTV-4。
  static String? _cctvEquivalent(String name) {
    final m = RegExp(r'CCTV[-\s]?(\d{1,2})(\s*\+|PLUS)?(?![\dA-Za-z])',
            caseSensitive: false)
        .firstMatch(name);
    if (m == null) return null;
    final n = int.tryParse(m.group(1)!);
    if (n == null || n < 1 || n > 17) return null;
    return m.group(2) == null ? 'cctv$n' : 'cctv${n}plus';
  }

  static String _toXmltv(
    Map<String, dynamic> data,
    List<String> slugs,
    List<_WebChannel> mirrors,
    List<_WebChannel> channels,
    Map<String, List<EpgProgram>> yspPrograms,
  ) {
    final buf = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
      ..writeln('<tv generator-info-name="omi-builtin-epg">');

    for (final slug in slugs) {
      final info = data[slug];
      if (info is! Map) continue;
      final name = (info['channelName'] ?? slug).toString();
      buf.writeln('  <channel id="${_esc(slug)}">');
      buf.writeln('    <display-name>${_esc(name)}</display-name>');
      // 别名：清单里央视频那批台名是「CCTV6」「CCTV-5+」这种纯英数写法，
      // 而央视接口给的是「CCTV-6 电影」。把台号的各种写法都写成
      // display-name，播放器匹配时第 2 步（完整名精确）就能直接命中，
      // 不必依赖字母数字核心的模糊匹配
      for (final alias in _aliases(slug)) {
        if (alias != name) {
          buf.writeln('    <display-name>${_esc(alias)}</display-name>');
        }
      }
      buf.writeln('  </channel>');
    }

    // 央视频的 ysp-* 台：央视频接口没取到时，用同台号的央视网节目兜底。
    // 取到了官方节目单的台不再镜像，避免重复写入。
    final mirrorSrc = <String, String>{};
    for (final ch in mirrors) {
      if (yspPrograms.containsKey(ch.id)) continue;
      final src = _cctvEquivalent(ch.name);
      if (src == null || data[src] is! Map) continue;
      mirrorSrc[ch.id] = src;
      buf.writeln('  <channel id="${_esc(ch.id)}">');
      buf.writeln('    <display-name>${_esc(ch.name)}</display-name>');
      for (final alias in _aliases(src)) {
        if (alias != ch.name) {
          buf.writeln('    <display-name>${_esc(alias)}</display-name>');
        }
      }
      buf.writeln('  </channel>');
    }

    for (final entry in data.entries) {
      _writeProgrammes(buf, entry.key, entry.value);
    }
    for (final entry in mirrorSrc.entries) {
      _writeProgrammes(buf, entry.key, data[entry.value]);
    }

    // 央视频官方节目单：id 直接用内置清单的 tvg-id，播放器精确命中
    if (yspPrograms.isNotEmpty) {
      for (final ch in channels) {
        if (!yspPrograms.containsKey(ch.id)) continue;
        buf.writeln('  <channel id="${_esc(ch.id)}">');
        buf.writeln('    <display-name>${_esc(ch.name)}</display-name>');
        buf.writeln('  </channel>');
      }
      yspPrograms.forEach((id, list) => _writeEpgPrograms(buf, id, list));
    }

    buf.writeln('</tv>');
    return buf.toString();
  }

  /// 写央视频接口解析出来的节目（[EpgProgram]），时间转回 XMLTV 的 +0800。
  static void _writeEpgPrograms(
      StringBuffer buf, String channelId, List<EpgProgram> list) {
    for (final p in list) {
      final title = p.title.trim();
      if (title.isEmpty || !p.endTime.isAfter(p.startTime)) continue;
      buf.writeln('  <programme start="${_xmltvTimeFromDate(p.startTime)}" '
          'stop="${_xmltvTimeFromDate(p.endTime)}" channel="${_esc(channelId)}">');
      buf.writeln('    <title lang="zh">${_esc(title)}</title>');
      buf.writeln('  </programme>');
    }
  }

  static void _writeProgrammes(StringBuffer buf, String channelId, Object? info) {
    if (info is! Map) return;
    final list = info['list'];
    if (list is! List) return;
    for (final raw in list) {
      if (raw is! Map) continue;
      final title = (raw['title'] ?? '').toString().trim();
      final st = (raw['startTime'] as num?)?.toInt() ?? 0;
      final et = (raw['endTime'] as num?)?.toInt() ?? 0;
      if (title.isEmpty || st <= 0 || et <= st) continue;
      buf.writeln('  <programme start="${_xmltvTime(st)}" '
          'stop="${_xmltvTime(et)}" channel="${_esc(channelId)}">');
      buf.writeln('    <title lang="zh">${_esc(title)}</title>');
      buf.writeln('  </programme>');
    }
  }

  /// epoch 秒 → "20261113010200 +0800"（央视节目单是国内时间）
  static String _xmltvTime(int epochSec) {
    final t = DateTime.fromMillisecondsSinceEpoch(epochSec * 1000, isUtc: true)
        .add(const Duration(hours: 8));
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.year}${two(t.month)}${two(t.day)}'
        '${two(t.hour)}${two(t.minute)}${two(t.second)} +0800';
  }

  /// DateTime → "20261204183000 +0800"（公开源解析结果统一按国内时间回写）
  static String _xmltvTimeFromDate(DateTime t) {
    final u = t.toUtc().add(const Duration(hours: 8));
    String two(int v) => v.toString().padLeft(2, '0');
    return '${u.year}${two(u.month)}${two(u.day)}'
        '${two(u.hour)}${two(u.minute)}${two(u.second)} +0800';
  }

  /// 台号别名：cctv4 → [CCTV-4, CCTV4]，cctv5plus → [CCTV-5+, CCTV5+,
  /// CCTV5PLUS]；cctveurope 这类非数字台返回空（没有通用别名）
  static List<String> _aliases(String slug) {
    final m = RegExp(r'^cctv(\d+)(plus)?$').firstMatch(slug.toLowerCase());
    if (m == null) return const [];
    final n = m.group(1)!;
    final plus = m.group(2) != null;
    if (plus) return ['CCTV-$n+', 'CCTV$n+', 'CCTV${n}PLUS'];
    return ['CCTV-$n', 'CCTV$n'];
  }

  static String _esc(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');

  /// 构造内置 EPG 的源描述（首次启动注入用）
  static EpgSource builtinSource() => EpgSource(
        id: sourceId,
        name: displayName,
        url: localUrl,
        addedAt: DateTime.now(),
      );
}

/// 清单里的一条网页频道
class _WebChannel {
  const _WebChannel(this.id, this.name);
  final String id;
  final String name;
}
