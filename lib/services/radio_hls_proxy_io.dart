import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'cast_log.dart';

/// 电台/电视 HLS 本地代理（类名沿用 `RadioHlsProxy`，现同时服务电视直播）。
///
/// 动机：
/// 1. 直播清单里的分片常是**协议相对**写法（`//host/x.ts`），部分内核
///    （ffmpeg/fvp 的 HLS demuxer）解析不了，直接报错或拉空；
/// 2. 内核按顺序逐片拉取，网络稍抖就会在分片边界断流（缓冲永远贴边）。
///
/// 经本地代理后：
/// - `/live.m3u8` 每次请求都重新拉远端清单（直播清单会滚动），把非 `#`
///   行规范成绝对地址，再改写成 `/seg/<序号>` 返回；`#EXT-X-KEY` /
///   `#EXT-X-MAP` / `#EXT-X-SESSION-KEY` 的 `URI="..."` 只做绝对化
///   （仍让内核直连远端取密钥/初始化段），其余标签原样保留；
/// - `/seg/<n>` 命中内存 LRU 直接返回，未命中现拉；返回后后台并行预取
///   后面 3 片，让缓冲始终领先播放位置。
///
/// 适用范围：「HLS 且非投屏」（电台与电视直播，投屏有自己的代理）。
/// 清单用了 `#EXT-X-BYTERANGE` 时**不代理**（同一 URL 多字节区间，整片
/// 缓存会播错），起播直接回退原地址；任何失败都回退原地址，绝不抛异常
/// 打断播放（与 [CastStreamProxy] 同一套「条件导入 + 本地 HttpServer」模式）。
class RadioHlsProxy {
  /// 分片缓存上限：条数 / 字节数，任一超限即按 LRU 淘汰最旧的
  static const int _kMaxSegs = 24;
  static const int _kMaxCacheBytes = 16 * 1024 * 1024;

  /// 预取窗口：紧跟当前片之后最多 3 片，同时也是预取并发上限
  static const int _kPrefetchAhead = 3;

  /// 上一次 [start] 是否真的代理起来了。调用方据此决定「这路 HLS 在本机
  /// 走不通，直接换下一个源」，而不是白等一个必然失败的起播超时。
  static bool lastStartOk = false;

  /// 连续流地址（`/live.ts`），[start] 成功且清单可代理时非空。
  ///
  /// 电台专用：本机内核（MDK）对「纯音频 HLS」既不报错也不起播（实测
  /// 连续 10 次 × 12 秒都是 pos=0 / playing=false / err=false），而同
  /// 一路分片本身很快（实测 133KB/s）；直连 mp3 又被源站限速到几乎
  /// 不发货。于是绕开 HLS 解封装：代理按清单顺序把 .ts 分片首尾相接
  /// 写进一个永不结束的响应，内核拿到的就是一路普通 MPEG-TS 直播流。
  static String liveTsUrl = '';

  static HttpServer? _server;
  static String _playlistUrl = '';
  static String _userAgent = '';
  static String _referer = '';

  /// 分片地址 -> 序号（清单重写时登记，保证同一片序号稳定）
  static final Map<String, int> _idByUrl = <String, int>{};
  static final Map<int, String> _urlById = <int, String>{};
  static int _nextId = 0;

  /// 幽灵视频轨只记一次日志（每片都记会把日志刷满）
  static bool _ghostLogged = false;

  /// 内存 LRU：key = 分片序号，value = 分片字节
  static final LinkedHashMap<int, Uint8List> _cache =
      LinkedHashMap<int, Uint8List>();
  static int _cacheBytes = 0;

  /// 正在预取中的分片序号（去重，避免同一片被拉多次）
  static final Set<int> _prefetching = <int>{};

  /// 起播探测拿到的清单：留给内核的首次 `/live.m3u8` 直接用，
  /// 免得「探测 + 内核首次拉取」把起播时间翻倍
  static String? _pendingPlaylist;

  /// 把 HLS 清单包装成本地代理地址。
  ///
  /// 返回给播放器用的地址（`http://127.0.0.1:<port>/live.m3u8`）；
  /// 任何失败（含清单不支持代理，如 BYTERANGE）都返回 [playlistUrl]
  /// 原件，调用方不需要处理异常。
  static Future<String> start(
    String playlistUrl, {
    String userAgent = '',
    String referer = '',
  }) async {
    // 单例：同时只有一路直播，先停掉上一次（换台/重载）
    await stop();
    lastStartOk = false;
    try {
      final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _server = s;
      _playlistUrl = playlistUrl.trim();
      _userAgent = userAgent.trim();
      _referer = referer.trim();
      // 字段就绪后再开始收请求（下一次 start 之前不会有客户端连进来）
      s.listen(_handle, onError: (Object _) {});
      final host = Uri.tryParse(_playlistUrl)?.host ?? '';
      CastLog.write('radio hls proxy listen 127.0.0.1:${s.port} <- $host');
      // 起播前先探一次清单：远端拒绝（UA/防盗链/域名只对浏览器放开）
      // 或清单不支持代理时直接回退直连，绝不让内核拿到一个必然 502 的
      // 本地地址
      final probe = await _fetchPlaylist().timeout(
        const Duration(seconds: 6),
        onTimeout: () => null,
      );
      if (probe == null) {
        CastLog.write('radio hls proxy probe FAILED, fallback direct');
        await stop();
        return playlistUrl;
      }
      if (probe.skipReason != null) {
        CastLog.write('proxy skip: ${probe.skipReason}');
        await stop();
        return playlistUrl;
      }
      _pendingPlaylist = probe.text;
      lastStartOk = true;
      liveTsUrl = 'http://127.0.0.1:${s.port}/live.ts';
      return 'http://127.0.0.1:${s.port}/live.m3u8';
    } catch (e) {
      CastLog.write('radio hls proxy start FAILED: $e');
      await stop();
      return playlistUrl;
    }
  }

  /// 关服务、清缓存与映射（幂等，可重复调用）
  static Future<void> stop() async {
    final s = _server;
    _server = null;
    _playlistUrl = '';
    _userAgent = '';
    _referer = '';
    _pendingPlaylist = null;
    liveTsUrl = '';
    _ghostLogged = false;
    _idByUrl.clear();
    _urlById.clear();
    _nextId = 0;
    _cache.clear();
    _cacheBytes = 0;
    _prefetching.clear();
    if (s != null) {
      try {
        await s.close(force: true);
      } catch (_) {}
    }
  }

  // ==================== 路由 ====================

  static Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    try {
      if (path == '/live.m3u8' || path == '/live.m3u') {
        await _servePlaylist(req);
      } else if (path == '/live.ts') {
        await _serveLiveTs(req);
      } else if (path.startsWith('/seg/')) {
        await _serveSegment(req, path.substring('/seg/'.length));
      } else {
        await _closeQuietly(req.response, HttpStatus.notFound);
      }
    } catch (e) {
      CastLog.write('radio hls proxy handle error $path: $e');
      // 出错时尽量返回 502，避免内核拿着半截响应死等
      await _closeQuietly(req.response, HttpStatus.badGateway);
    }
  }

  static Future<void> _closeQuietly(HttpResponse res, int status) async {
    // 已经输出过响应头时不能再改状态码：两步各自兜住，避免连接悬挂
    try {
      res.statusCode = status;
    } catch (_) {}
    try {
      await res.close();
    } catch (_) {}
  }

  // ==================== /live.m3u8 ====================

  static Future<void> _servePlaylist(HttpRequest req) async {
    if (_playlistUrl.isEmpty) {
      await _closeQuietly(req.response, HttpStatus.notFound);
      return;
    }
    // 起播探测已经拉过一次：首次请求直接用它，起播不再多一个来回
    final pending = _pendingPlaylist;
    _pendingPlaylist = null;
    final _PlaylistResult? result;
    if (pending != null) {
      result = _PlaylistResult.ok(pending);
    } else {
      result = await _fetchPlaylist();
    }
    if (result == null) {
      await _closeQuietly(req.response, HttpStatus.badGateway);
      return;
    }
    final text = result.text;
    if (text == null) {
      CastLog.write('proxy skip: ${result.skipReason ?? 'unsupported'}');
      await _closeQuietly(req.response, HttpStatus.badGateway);
      return;
    }
    await _sendPlaylistText(req, text);
  }

  /// 以 HLS 清单的 Content-Type 输出文本（清单每次都要重新取，禁缓存）
  static Future<void> _sendPlaylistText(HttpRequest req, String text) async {
    final body = utf8.encode(text);
    try {
      req.response.statusCode = HttpStatus.ok;
      req.response.headers
          .set(HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl');
      // 直播清单滚动更新：不要让任何一层缓存
      req.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      req.response.contentLength = body.length;
      req.response.add(body);
      await req.response.close();
    } catch (e) {
      CastLog.write('radio hls proxy playlist write FAILED: $e');
    }
  }

  static Future<_PlaylistResult?> _fetchPlaylist() async {
    final target = _playlistUrl;
    if (target.isEmpty) return null;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final uri = Uri.parse(target);
      final outReq = await client.getUrl(uri);
      _applyHeaders(outReq);
      final outResp =
          await outReq.close().timeout(const Duration(seconds: 12));
      if (outResp.statusCode != HttpStatus.ok) {
        CastLog.write('radio hls proxy playlist HTTP ${outResp.statusCode} '
            'host=${uri.host}');
        return null;
      }
      // 清单很小（几 KB），一次性读完再改写
      final raw = await outResp
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 12));
      // 慢响应期间已经换台/停代理：丢弃这次结果，别把旧台的分片序号
      // 写进新一轮的映射（序号从 0 重来，写错会播到上一个台的片）
      if (_playlistUrl != target) return null;
      final head = raw.startsWith('\uFEFF') ? raw.substring(1) : raw;
      // 后缀带 .m3u8/.m3u 但内容其实不是 HLS 清单（比如直接是一路音频流）：
      // 代理会把它改坏，回退直连
      if (!head.trimLeft().startsWith('#EXTM3U')) {
        return const _PlaylistResult.skip('not-hls');
      }
      // 能力检查：BYTERANGE 用「同一个 URL + 不同字节区间」表示多个分片，
      // 而我们的 /seg/<n> 是「一个 URL 一片、整段文件入缓存」，代理必然
      // 把第 2 片之后的字节给错 → 不支持，交给 start() 回退直连
      if (head.toUpperCase().contains('#EXT-X-BYTERANGE')) {
        return const _PlaylistResult.skip('byterange');
      }
      return _PlaylistResult.ok(_rewritePlaylist(head, uri));
    } catch (e) {
      CastLog.write('radio hls proxy playlist FAILED: $e');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 带 `URI="..."` 外部资源、需要做绝对化的标签。
  /// 这些资源不改写成 `/seg/`，让内核直连远端去取（密钥/初始化段与
  /// 分片缓存无关，代理反而容易出问题）。
  static const List<String> _uriAttrTags = <String>[
    '#EXT-X-KEY:',
    '#EXT-X-MAP:',
    '#EXT-X-SESSION-KEY:',
  ];

  static final RegExp _uriAttrRe = RegExp('URI="([^"]*)"');

  /// 把 `URI="..."` 里的值按 [base] 解析成绝对地址，引号与其余属性不变。
  static String _absolutizeUriAttrs(String line, Uri base) {
    return line.replaceAllMapped(_uriAttrRe, (Match m) {
      final raw = m.group(1) ?? '';
      final whole = m.group(0) ?? '';
      if (raw.isEmpty) return whole;
      try {
        return 'URI="${base.resolve(raw)}"';
      } catch (_) {
        return whole;
      }
    });
  }

  /// 把非 `#` 行（分片/子清单地址）规范成绝对地址，并换成 `/seg/<序号>`。
  /// `#EXTINF`、`#EXT-X-MEDIA-SEQUENCE`、`#EXT-X-TARGETDURATION` 等标签
  /// 原样保留，不自造标签；只有 `#EXT-X-KEY` / `#EXT-X-MAP` /
  /// `#EXT-X-SESSION-KEY` 的 `URI="..."` 会被绝对化（否则相对 URI 会被
  /// 内核解析到 127.0.0.1 上，取密钥/初始化段必然 404）。
  static String _rewritePlaylist(String text, Uri base) {
    // 少数源带 UTF-8 BOM：不去掉的话首行 `#EXTM3U` 会被当成分片地址
    final src = text.startsWith('\uFEFF') ? text.substring(1) : text;
    final out = StringBuffer();
    final used = <int>{};
    for (final rawLine in src.split('\n')) {
      final line = rawLine.trimRight();
      final trimmed = line.trimLeft();
      if (trimmed.isEmpty) {
        out.writeln(line);
        continue;
      }
      if (trimmed.startsWith('#')) {
        final needsUri =
            _uriAttrTags.any((String tag) => trimmed.startsWith(tag));
        out.writeln(needsUri ? _absolutizeUriAttrs(line, base) : line);
        continue;
      }
      Uri? abs;
      try {
        // 协议相对（//host/x）与相对路径都按 base 解析成绝对地址
        abs = base.resolve(line.trim());
      } catch (_) {
        abs = null;
      }
      final uri = abs;
      if (uri == null) {
        out.writeln(line);
        continue;
      }
      final url = uri.toString();
      var id = _idByUrl[url];
      if (id == null) {
        id = _nextId++;
        _idByUrl[url] = id;
      }
      _urlById[id] = url;
      used.add(id);
      out.writeln('/seg/$id');
    }
    // 长播（数小时）会不断产生新分片序号：只保留当前清单用到的映射，
    // 避免映射表无限增长。阈值远大于清单窗口（一般 6 片上下），
    // 不会误删播放器仍可能在拉的旧片。
    if (_urlById.length > 240) {
      _urlById.removeWhere((k, v) => !used.contains(k));
      _idByUrl.removeWhere((k, v) => !used.contains(v));
    }
    return out.toString();
  }

  // ==================== /live.ts（连续 TS 直播流） ====================

  /// 拉远端清单原文（不改写）。失败返回 null。
  static Future<({String text, Uri base})?> _fetchRaw() async {
    final target = _playlistUrl;
    if (target.isEmpty) return null;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final uri = Uri.parse(target);
      final outReq = await client.getUrl(uri);
      _applyHeaders(outReq);
      final outResp =
          await outReq.close().timeout(const Duration(seconds: 12));
      if (outResp.statusCode != HttpStatus.ok) return null;
      final raw = await outResp
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 12));
      final head = raw.startsWith('\uFEFF') ? raw.substring(1) : raw;
      if (_playlistUrl != target) return null;
      return (text: head, base: uri);
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static int _mediaSequenceOf(String text) {
    for (final line in text.split('\n')) {
      final t = line.trim();
      if (t.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
        return int.tryParse(
                t.substring('#EXT-X-MEDIA-SEQUENCE:'.length).trim()) ??
            0;
      }
    }
    return 0;
  }

  static List<String> _segmentUrls(String text, Uri base) {
    final out = <String>[];
    for (final rawLine in text.split('\n')) {
      final t = rawLine.trim();
      if (t.isEmpty || t.startsWith('#')) continue;
      try {
        out.add(base.resolve(t).toString());
      } catch (_) {}
    }
    return out;
  }

  /// 把分片按序拼成一路永不结束的 MPEG-TS 响应。
  ///
  /// 首包从清单**倒数第 3 片**开始：既贴上直播边界，又留 2 片余量顶住
  /// 网络抖动；之后按 `#EXT-X-MEDIA-SEQUENCE` 逐片往后接，清单滚过就
  /// 重拉。单片失败只跳过、不重试，绝不因为一片坏片把整路流卡死。
  /// `await flush()` 提供背压：内核不读时我们自然停住，不会把分片
  /// 无限堆在内存里。
  static Future<void> _serveLiveTs(HttpRequest req) async {
    if (_playlistUrl.isEmpty) {
      await _closeQuietly(req.response, HttpStatus.notFound);
      return;
    }
    final res = req.response;
    try {
      res.statusCode = HttpStatus.ok;
      res.headers.set(HttpHeaders.contentTypeHeader, 'video/mp2t');
      res.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    } catch (_) {}
    CastLog.write('radio ts stream start');
    var nextSeq = -1;
    var wrote = 0;
    try {
      while (true) {
        final raw = await _fetchRaw();
        if (raw == null) {
          if (wrote == 0) {
            await _closeQuietly(res, HttpStatus.badGateway);
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 500));
          continue;
        }
        // 换台/停代理（_playlistUrl 被清空）：结束本路流
        if (_playlistUrl.isEmpty) break;
        final seq = _mediaSequenceOf(raw.text);
        final urls = _segmentUrls(raw.text, raw.base);
        if (urls.isEmpty) {
          await Future<void>.delayed(const Duration(seconds: 1));
          continue;
        }
        if (nextSeq < 0) {
          final start = urls.length > 3 ? urls.length - 3 : 0;
          nextSeq = seq + start;
          CastLog.write('radio ts stream from seg=${nextSeq - seq}/'
              '${urls.length}');
        }
        if (nextSeq < seq) nextSeq = seq; // 落后太多：跳到最旧一片
        var progressed = false;
        while (nextSeq <= seq + urls.length - 1) {
          final idx = nextSeq - seq;
          if (idx < 0 || idx >= urls.length) break;
          final data = await _fetchSegment(urls[idx]);
          if (data == null) {
            nextSeq++; // 坏片/超时片：跳过，继续后面
            continue;
          }
          res.add(_stripGhostVideo(data));
          await res.flush();
          nextSeq++;
          wrote++;
          progressed = true;
          if (_playlistUrl.isEmpty) break;
        }
        if (!progressed) {
          // 已追平清单末尾：等下一批分片生成
          await Future<void>.delayed(const Duration(milliseconds: 400));
        }
      }
    } catch (_) {
      // 客户端断开 / 写失败：正常收尾
    } finally {
      try {
        await res.close();
      } catch (_) {}
      CastLog.write('radio ts stream end segs=$wrote');
    }
  }

  /// 计算 MPEG-2 节目表的 CRC32（多项式 0x04C11DB7，无初值异或）
  static int _crc32Mpeg(Uint8List b, int start, int end) {
    var crc = 0xFFFFFFFF;
    for (var i = start; i < end; i++) {
      crc ^= (b[i] & 0xFF) << 24;
      for (var k = 0; k < 8; k++) {
        crc = (crc & 0x80000000) != 0
            ? ((crc << 1) ^ 0x04C11DB7) & 0xFFFFFFFF
            : (crc << 1) & 0xFFFFFFFF;
      }
    }
    return crc & 0xFFFFFFFF;
  }

  /// 摘掉 PMT 里「声明了却没有数据」的幽灵视频轨。
  ///
  /// 实测蜻蜓电台的 TS：PMT 写了 `1B`(H.264) PID 256，`PCR_PID` 也指向
  /// 256，但整段 382 个包一个 256 都没有（380 个是 AAC PID 257）。
  /// 内核因此既等不到视频首帧、也拿不到 PCR 时钟，表现是**既不报错也不
  /// 起播**（连续 10 次 × 12 秒，pos=0 / playing=false / err=false）——
  /// 换成连续 TS 出口后症状一模一样，说明卡的就是这张表。
  ///
  /// 处理：该视频 PID 在本段里确实零包时，重写 PMT 只留音频，并把
  /// `PCR_PID` 置 0x1FFF（无 PCR），重算 CRC。真有视频数据的段原样返回。
  static Uint8List _stripGhostVideo(Uint8List seg) {
    final out = Uint8List.fromList(seg);
    final pidCount = <int, int>{};
    var pmtPacketAt = -1;
    var pmtPayloadAt = -1;
    var secAt = -1;
    var i = 0;
    while (i + 188 <= out.length) {
      if (out[i] != 0x47) {
        i++;
        continue;
      }
      final pid = ((out[i + 1] & 0x1F) << 8) | out[i + 2];
      pidCount[pid] = (pidCount[pid] ?? 0) + 1;
      final pusi = (out[i + 1] & 0x40) != 0;
      final afc = (out[i + 3] >> 4) & 0x03;
      var p = i + 4;
      if (afc == 2 || afc == 3) p += 1 + out[i + 4];
      if (pusi && pmtPacketAt < 0 && p + 1 < i + 188 && out[p + 1] == 0x02) {
        final s = p + 1 + out[p];
        final len = ((out[s + 1] & 0x0F) << 8) | out[s + 2];
        if (len > 9 && s + 3 + len <= i + 188) {
          pmtPacketAt = i;
          pmtPayloadAt = p;
          secAt = s;
        }
      }
      i += 188;
    }
    if (pmtPacketAt < 0 || secAt < 0) return out;
    final secLen = ((out[secAt + 1] & 0x0F) << 8) | out[secAt + 2];
    final secEnd = secAt + 3 + secLen; // CRC 之后
    final pil = ((out[secAt + 10] & 0x0F) << 8) | out[secAt + 11];
    var q = secAt + 12 + pil;
    final videoPids = <int>[];
    final keep = <List<int>>[]; // [stream_type, pid]
    while (q + 5 <= secEnd - 4) {
      final st = out[q];
      final epid = ((out[q + 1] & 0x1F) << 8) | out[q + 2];
      final esil = ((out[q + 3] & 0x0F) << 8) | out[q + 4];
      if (st == 0x01 || st == 0x02 || st == 0x1B || st == 0x24) {
        videoPids.add(epid);
      } else {
        keep.add(<int>[st, epid]);
      }
      q += 5 + esil;
    }
    if (videoPids.isEmpty || keep.isEmpty) return out;
    for (final vp in videoPids) {
      if ((pidCount[vp] ?? 0) > 0) return out; // 真有视频：不动
    }
    // 重写 PMT：只留音频，PCR 置「无」
    final newLen = 13 + 5 * keep.length;
    final s = secAt;
    out[pmtPayloadAt] = 0; // pointer_field
    var w = pmtPayloadAt + 1;
    out[w++] = 0x02;
    out[w++] = 0xB0 | ((newLen >> 8) & 0x0F);
    out[w++] = newLen & 0xFF;
    out[w++] = out[secAt + 3]; // program_number 高字节（沿用原节目号）
    out[w++] = out[secAt + 4];
    out[w++] = 0xC1;
    out[w++] = 0x00;
    out[w++] = 0x00;
    out[w++] = 0x1F; // PCR_PID = 0x1FFF（无 PCR）
    out[w++] = 0xFF;
    out[w++] = 0xF0; // program_info_length = 0
    out[w++] = 0x00;
    for (final e in keep) {
      out[w++] = e[0];
      out[w++] = 0xE0 | ((e[1] >> 8) & 0x1F);
      out[w++] = e[1] & 0xFF;
      out[w++] = 0xF0;
      out[w++] = 0x00;
    }
    final crc = _crc32Mpeg(out, s, w);
    out[w++] = (crc >> 24) & 0xFF;
    out[w++] = (crc >> 16) & 0xFF;
    out[w++] = (crc >> 8) & 0xFF;
    out[w++] = crc & 0xFF;
    // 余下填充 0xFF，保持包长 188
    final pktEnd = pmtPacketAt + 188;
    while (w < pktEnd) {
      out[w++] = 0xFF;
    }
    if (_ghostLogged) return out;
    _ghostLogged = true;
    CastLog.write('radio ts strip ghost video pids=$videoPids '
        'keep=${keep.map((e) => e[1]).toList()}');
    return out;
  }

  // ==================== /seg/<n> ====================

  static Future<void> _serveSegment(HttpRequest req, String rawId) async {
    // 允许 `/seg/12` 与 `/seg/12.ts` 两种写法
    final dot = rawId.indexOf('.');
    final id = int.tryParse(dot >= 0 ? rawId.substring(0, dot) : rawId);
    if (id == null) {
      await _closeQuietly(req.response, HttpStatus.notFound);
      return;
    }
    final cached = _cache.remove(id);
    if (cached != null) {
      // 命中：放回队尾（LRU 保活）
      _cache[id] = cached;
      await _sendSegment(req, id, cached);
      return;
    }
    final url = _urlById[id];
    if (url == null) {
      CastLog.write('radio hls proxy seg $id 404 (unknown id)');
      await _closeQuietly(req.response, HttpStatus.notFound);
      return;
    }
    final fetched = await _fetchSegment(url);
    if (fetched == null) {
      CastLog.write('radio hls proxy seg $id 502 (fetch failed)');
      await _closeQuietly(req.response, HttpStatus.badGateway);
      return;
    }
    _put(id, fetched);
    await _sendSegment(req, id, fetched);
  }

  /// 输出分片字节，然后触发后台预取（不阻塞本次响应）
  static Future<void> _sendSegment(
      HttpRequest req, int id, Uint8List bytes) async {
    // 多码率清单（master playlist）的 variant 也是「非 # 行」，会走到这里。
    // 子清单本身必须再重写一次，否则它的相对分片地址会被内核解析到
    // 127.0.0.1 上必然 404。TS 片首字节是 0x47，不会误判。
    final target = _urlById[id];
    if (target != null && _isPlaylistBytes(bytes)) {
      final text = utf8.decode(bytes, allowMalformed: true);
      await _sendPlaylistText(req, _rewritePlaylist(text, Uri.parse(target)));
      return;
    }
    try {
      req.response.statusCode = HttpStatus.ok;
      // HLS 分片一般是 MPEG-TS 封装的音视频
      req.response.headers.set(HttpHeaders.contentTypeHeader, 'audio/mp2t');
      req.response.contentLength = bytes.length;
      req.response.add(bytes);
      await req.response.close();
    } catch (e) {
      CastLog.write('radio hls proxy seg $id write FAILED: $e');
    }
    // 返回后触发后台预取：不 await，失败静默
    unawaited(_prefetchAhead(id));
  }

  /// 内容是否 HLS 清单（开头的 `#EXTM3U`，容忍 UTF-8 BOM）
  static bool _isPlaylistBytes(Uint8List bytes) {
    const sig = <int>[0x23, 0x45, 0x58, 0x54, 0x4D, 0x33, 0x55];
    var start = 0;
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      start = 3;
    }
    if (bytes.length < start + sig.length) return false;
    for (var i = 0; i < sig.length; i++) {
      if (bytes[start + i] != sig[i]) return false;
    }
    return true;
  }

  /// 并行预取 [id] 之后的若干片（最多 [_kPrefetchAhead] 路并发、去重）。
  /// 已在缓存/不在映射里的跳过；整段失败静默——预取只是锦上添花，
  /// 真正请求走到 `/seg/<n>` 时还会再拉一次。
  static Future<void> _prefetchAhead(int id) async {
    final tasks = <Future<void>>[];
    for (var n = id + 1; n <= id + _kPrefetchAhead; n++) {
      if (!_urlById.containsKey(n)) continue;
      if (_cache.containsKey(n)) continue;
      if (!_prefetching.add(n)) continue;
      tasks.add(_prefetchOne(n));
    }
    if (tasks.isEmpty) return;
    await Future.wait(tasks);
  }

  static Future<void> _prefetchOne(int id) async {
    try {
      final url = _urlById[id];
      if (url == null) return;
      final data = await _fetchSegment(url);
      if (data != null) _put(id, data);
    } catch (_) {
      // 预取失败无所谓：真正播放时会现拉
    } finally {
      _prefetching.remove(id);
    }
  }

  static Future<Uint8List?> _fetchSegment(String url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final outReq = await client.getUrl(Uri.parse(url));
      _applyHeaders(outReq);
      final outResp =
          await outReq.close().timeout(const Duration(seconds: 12));
      if (outResp.statusCode != HttpStatus.ok) {
        CastLog.write('radio hls proxy seg HTTP ${outResp.statusCode} '
            '${Uri.tryParse(url)?.path ?? ''}');
        return null;
      }
      final buf = BytesBuilder(copy: false);
      await for (final chunk
          in outResp.timeout(const Duration(seconds: 15))) {
        buf.add(chunk);
      }
      final bytes = buf.takeBytes();
      return bytes.isEmpty ? null : bytes;
    } catch (e) {
      CastLog.write('radio hls proxy seg FAILED: $e');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 请求头：频道声明的 UA/Referer 透传给源站（部分电台源校验 Referer）
  static void _applyHeaders(HttpClientRequest outReq) {
    outReq.headers.set(HttpHeaders.acceptHeader, '*/*');
    if (_userAgent.isNotEmpty) {
      outReq.headers.set(HttpHeaders.userAgentHeader, _userAgent);
    }
    if (_referer.isNotEmpty) {
      outReq.headers.set(HttpHeaders.refererHeader, _referer);
    }
  }

  // ==================== 内存 LRU ====================

  static void _put(int id, Uint8List data) {
    final old = _cache.remove(id);
    if (old != null) _cacheBytes -= old.length;
    _cache[id] = data;
    _cacheBytes += data.length;
    // 至少留最新一片：单片就超过上限时也不能把它自己淘汰掉
    while (_cache.length > 1 &&
        (_cache.length > _kMaxSegs || _cacheBytes > _kMaxCacheBytes)) {
      final first = _cache.keys.first;
      final removed = _cache.remove(first);
      if (removed == null) break;
      _cacheBytes -= removed.length;
    }
  }
}

/// 清单拉取结果：可代理时带重写后的文本，不可代理时带原因
/// （目前只有 `byterange`）。网络/HTTP 失败仍用 `null` 表示。
class _PlaylistResult {
  const _PlaylistResult.ok(this.text) : skipReason = null;

  const _PlaylistResult.skip(this.skipReason) : text = null;

  /// 重写后的清单；[skipReason] 非空时为 null
  final String? text;

  /// 不支持代理的原因；可代理时为 null
  final String? skipReason;
}
