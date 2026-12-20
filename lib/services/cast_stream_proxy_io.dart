import 'dart:async';
import 'dart:convert';
import 'dart:io';

// 仅用于 OSD 提示图标（Icons.cast_connected）；本文件其余部分纯 dart:io
import 'package:flutter/material.dart' show Icons;

import 'cast_log.dart';
import 'osd_bus.dart';

/// 投屏流本地中转代理。
///
/// 动机：mdk 内核对视频号 CDN（finder.video.qq.com）的 Range 断点请求
/// 会挂死——服务器接受请求但永不回数据（同 URL 在 mpv 上随便拖秒开）。
/// 经本地代理后 HTTP 层完全由我们控制：
/// - 每个请求使用全新连接（不复用可能被 CDN 挂起的连接）；
/// - 首字节停滞 15 秒：未向内核输出过字节，换全新连接整请求重试（≤3 次）；
/// - body 中途停滞 15 秒：直接断开，内核侧已开启的 avio.reconnect
///   会携当前位置重新经代理发请求（同样拿到全新连接），等价于
///   mpv 的断点续传行为。
class CastStreamProxy {
  CastStreamProxy._();
  static final CastStreamProxy instance = CastStreamProxy._();

  HttpServer? _server;

  /// 把 [rawUrl] 包装为本地代理地址；代理启动失败时返回 null（回退直连）。
  ///
  /// [live] = 表示这是直播流（FLV/TS 等）：断点续传对它没有意义——上游
  /// 根本不认 Range，每次重连都从「当前直播头」重发，内核按旧偏移继续
  /// 解析就会错位卡死（安卓实测：断流后 5 次重连各传 60 万字节、画面
  /// 一动不动，直到超时判结束）。直播模式下代理忽略内核的 Range：
  /// 带偏移的重连直接回空响应，让内核当作流结束，由播放器自己重拉一路
  /// 全新的直播（位置归零、时间戳重来）。
  Future<String?> wrapUrl(String rawUrl, {bool live = false}) async {
    try {
      if (_server == null) {
        final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        s.listen(_handle, onError: (_) {});
        _server = s;
        CastLog.write('cast proxy listen 127.0.0.1:${s.port}');
      }
      return 'http://127.0.0.1:${_server!.port}/cast?url='
          '${Uri.encodeComponent(rawUrl)}${live ? '&live=1' : ''}';
    } catch (e) {
      CastLog.write('cast proxy start FAILED: $e');
      return null;
    }
  }

  Future<void> stop() async {
    final s = _server;
    _server = null;
    if (s != null) {
      try {
        await s.close(force: true);
      } catch (_) {}
    }
  }

  static const _hopByHop = {
    'connection',
    'keep-alive',
    'transfer-encoding',
    'te',
    'trailer',
    'upgrade',
  };

  Future<void> _handle(HttpRequest req) async {
    final target = req.uri.queryParameters['url'];
    if (target == null || !target.startsWith('http')) {
      req.response.statusCode = 400;
      try {
        await req.response.close();
      } catch (_) {}
      return;
    }
    final range = req.headers.value(HttpHeaders.rangeHeader);
    final live = req.uri.queryParameters['live'] == '1';
    // 直播流 + 带偏移的重连：上游不认 Range，硬续接只会错位卡死。
    // 直接回空响应，内核按「流结束」处理，播放器随后重拉全新一路。
    if (live && range != null && !range.startsWith('bytes=0-')) {
      CastLog.write('cast proxy live eof range=$range');
      try {
        await req.response.close();
      } catch (_) {}
      return;
    }
    var sent = 0;
    // 直播无缝续接次数：上游每几十秒掐一次连接，以前只能断开让内核
    // 重拉（画面定住 1~2 秒、时间轴归零）。现在同一条下游响应里直接
    // 换新上游连接接着写，内核看不到「流结束」，停顿只剩拼接间隙
    var splices = 0;
    // 当前实际拉取地址：首跳是聚合页（如 de5.net），它会 302 到 CDN 直链。
    // 重连时直接命中 CDN，不再回聚合页——实测聚合页高频请求直接 429，
    // 这正是「断流后越重连越卡」的主要原因
    var currentTarget = target;
    // 直链缓存：解析过一次的 CDN 直链（含 wsSecret/wsTime 签名）在租约
    // 内直接复用，聚合页（如 de5.net）只在过期后才再碰一次——它高频
    // 请求会 429/Cloudflare 拦截，正是以前「越重连越卡」的根因
    if (live) {
      await _loadUrlCache();
      final hit = _urlCache[target];
      if (hit != null && _urlCacheValid(target)) {
        currentTarget = hit;
        CastLog.write('cast proxy cache hit host='
            '${Uri.tryParse(hit)?.host ?? "-"}');
      }
    }
    try {
      for (var attempt = 1;; attempt++) {
        final client = HttpClient()
          // 连接超时 15s→8s：连不上时早点失败早点重试，最坏黑洞时间
          // 从 45s（15×3）压到 ~17s（8+2+8+退避+...）
          ..connectionTimeout = const Duration(seconds: 8);
        try {
          final outReq = await client.getUrl(Uri.parse(currentTarget));
          // 裸请求转发（只带 Range）：实测给视频号 CDN 补 UA/Referer
          // 反而会被挂死（v1.0.131 实验），保持与可用直连一致。
          // 直播模式不带 Range：上游本来就不认，带了反而让某些 CDN 回半截
          if (range != null && !live) {
            outReq.headers.set(HttpHeaders.rangeHeader, range);
          }
          final outResp = await outReq
              .close()
              .timeout(Duration(seconds: live ? 8 : 15));
          // 记住 302 链最后一段（CDN 直链），后续重连/续接直接用它
          if (outResp.redirects.isNotEmpty) {
            final last = outResp.redirects.last.location.toString();
            if (last.startsWith('http') && last != currentTarget) {
              currentTarget = last;
              if (live) {
                _urlCache[target] = last;
                _urlCacheAt[target] = DateTime.now().millisecondsSinceEpoch;
                unawaited(_saveUrlCache());
              }
              CastLog.write(
                  'cast proxy resolved host=${Uri.tryParse(last)?.host ?? "-"}');
            }
          }
          if (sent == 0) {
            req.response.statusCode = outResp.statusCode;
            outResp.headers.forEach((name, values) {
              if (_hopByHop.contains(name.toLowerCase())) return;
              for (final v in values) {
                req.response.headers.set(name, v);
              }
            });
            // 明确声明支持断点续传（内核判定可 seek 的依据）；
            // 直播流不声明——直播不能 seek，避免内核发起偏移重连
            if (!live) {
              req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
            }
          }
          // 直播停滞阈值更短：这类直播源常几十秒就掐一次，15 秒才判死
          // 会让画面整整定住 15 秒；6 秒内没数据就换连接/让播放器重拉
          await for (final chunk in outResp
              .timeout(Duration(seconds: live ? 6 : 15))) {
            sent += chunk.length;
            req.response.add(chunk);
            await req.response.flush();
          }
          if (live && sent > 0 && _canSplice(splices)) {
            // 上游结束就接新连接。但必须限速：实测连得太勤（每 1~2 秒
            // 一条）会触发 CDN 限流，每条只给几百 KB 就又掐，越拼越卡
            splices++;
            _lastLiveSpliceAt = DateTime.now();
            CastLog.write('cast proxy live splice#$splices sent=$sent');
            await Future<void>.delayed(const Duration(milliseconds: 400));
            continue;
          }
          if (range != null || attempt > 1) {
            CastLog.write(
                'cast proxy ok range=${range ?? "-"} bytes=$sent attempt=$attempt');
          }
          _abortStreak = 0; // 这一路走通了，连续断流计数清零
          break;
        } catch (e) {
          // CDN 直链的 wsTime 租约到期会 403/401：退回聚合页重新签发。
          // 普通断流/停滞不动地址，继续用同一条直链重连更快
          final es = '$e';
          if (currentTarget != target &&
              (es.contains('403') ||
                  es.contains('401') ||
                  es.contains('410'))) {
            CastLog.write('cast proxy token refresh <- $es');
            currentTarget = target;
          }
          if (sent == 0 && attempt < 3) {
            // 还没向内核输出任何字节：安全地换全新连接整请求重试。
            // 重试间加退避（0.5s/2s），不在 CDN 最懵的瞬间连撞三次
            CastLog.write(
                'cast proxy retry#$attempt range=${range ?? "-"}: $e');
            await Future<void>.delayed(
                Duration(milliseconds: attempt == 1 ? 500 : 2000));
            continue;
          }
          if (live && sent > 0 && _canSplice(splices)) {
            // 中途停滞（6 秒没数据）：同样换新连接续写，稍等再连
            splices++;
            _lastLiveSpliceAt = DateTime.now();
            CastLog.write('cast proxy live splice#$splices after stall: $e');
            await Future<void>.delayed(const Duration(milliseconds: 600));
            continue;
          }
          // 已输出过字节的 body 中途停滞：断开，内核 avio.reconnect
          // 会携当前位置重新经代理请求（全新连接）
          CastLog.write(
              'cast proxy abort range=${range ?? "-"} sent=$sent: $e');
          // 直播源每几十秒重连一次是常态，不算「网络不稳」；
          // 这类提示只对投屏点播有意义（真正卡住不动才需要提示）
          if (!live) _noteAbort();
          break;
        } finally {
          client.close(force: true);
        }
      }
    } finally {
      try {
        await req.response.close();
      } catch (_) {}
    }
  }

  /// 上次「直播无缝续接」的时刻：两次拼接至少间隔 15 秒。
  ///
  /// 上游正常 40~90 秒才断一次，拼接能省掉一次内核重起播；但如果
  /// 1~2 秒就断一次（日志实测：40 秒内 20 次），说明 CDN 已经在按
  /// 连接限流，这时再拼只会越拼越卡，宁可断开让内核重新拉一路。
  DateTime? _lastLiveSpliceAt;

  bool _canSplice(int splices) {
    if (splices >= 6) return false;
    final last = _lastLiveSpliceAt;
    if (last == null) return true;
    return DateTime.now().difference(last).inSeconds >= 15;
  }

  // ==================== 直链缓存（跨重启） ====================

  /// 原地址 → 解析出的 CDN 直链（带签名）
  static final Map<String, String> _urlCache = {};
  static final Map<String, int> _urlCacheAt = {};
  static bool _urlCacheLoaded = false;
  static File? _urlCacheFile;

  /// 签名租约一般 5 分钟，留 1 分钟余量
  static const int _urlCacheTtlMs = 4 * 60 * 1000;

  /// [key] 是**原地址**（缓存表的键），不是解析后的直链
  static bool _urlCacheValid(String key) {
    final at = _urlCacheAt[key];
    if (at == null) return false;
    return DateTime.now().millisecondsSinceEpoch - at < _urlCacheTtlMs;
  }

  /// 取 [rawUrl] 已解析出的 CDN 直链（租约内才算命中）。
  ///
  /// 供网页形态探测复用：聚合页（de5.net 之类）对高频访问会 429，
  /// 但手上有未过期的直链时完全不必再问它一次，直接播。
  static Future<String?> cachedDirect(String rawUrl) async {
    await _loadUrlCache();
    final hit = _urlCache[rawUrl];
    if (hit == null || !_urlCacheValid(rawUrl)) return null;
    return hit;
  }

  static Future<void> _loadUrlCache() async {
    if (_urlCacheLoaded) return;
    _urlCacheLoaded = true;
    try {
      final p = await CastLog.path();
      if (p.isEmpty) return;
      final f = File(
          '${File(p).parent.path}${Platform.pathSeparator}cast_url_cache.json');
      _urlCacheFile = f;
      if (!await f.exists()) return;
      final m = jsonDecode(await f.readAsString());
      if (m is! Map) return;
      m.forEach((k, v) {
        if (k is String && v is Map) {
          final url = v['url'];
          final at = v['at'];
          if (url is String && at is int) {
            _urlCache[k] = url;
            _urlCacheAt[k] = at;
          }
        }
      });
    } catch (_) {}
  }

  static Future<void> _saveUrlCache() async {
    try {
      final f = _urlCacheFile;
      if (f == null) return;
      // 只留最近 200 条，避免文件无限增长
      final keys = _urlCacheAt.keys.toList()
        ..sort((a, b) => (_urlCacheAt[b] ?? 0).compareTo(_urlCacheAt[a] ?? 0));
      final data = <String, Map<String, Object>>{};
      for (final k in keys.take(200)) {
        final url = _urlCache[k];
        final at = _urlCacheAt[k];
        if (url == null || at == null) continue;
        data[k] = {'url': url, 'at': at};
      }
      await f.writeAsString(jsonEncode(data));
    } catch (_) {}
  }

  // ==================== 弱网提示（待办 G） ====================
  /// 连续断流计数：每次 abort +1，任意一路走通即清零。
  int _abortStreak = 0;

  /// 上次提示时刻：触发一次后冷却 30 秒，防止刷屏
  DateTime? _lastNetWarnAt;

  /// 连续 3 次 body 断流仍拉不通：OSD 明示「网络不稳」，不再静默黑屏。
  /// 弱网下用户看黑屏不知道是断网还是卡死，明示至少知道在重试。
  void _noteAbort() {
    _abortStreak++;
    if (_abortStreak < 3) return;
    final now = DateTime.now();
    final last = _lastNetWarnAt;
    if (last != null && now.difference(last) < const Duration(seconds: 30)) {
      return;
    }
    _lastNetWarnAt = now;
    _abortStreak = 0;
    OsdBus.show('网络不稳，正在自动重试…', icon: Icons.wifi_off);
  }
}
