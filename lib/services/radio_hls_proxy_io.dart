import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'cast_log.dart';

/// 电台 HLS 本地代理。
///
/// 动机（蜻蜓 FM 等电台源）：
/// 1. 直播清单里的分片是**协议相对**写法（`//host/x.ts`），部分内核
///    （ffmpeg/fvp 的 HLS demuxer）解析不了，直接报错或拉空；
/// 2. 内核按顺序逐片拉取，网络稍抖就会在分片边界断流（缓冲永远贴边）。
///
/// 经本地代理后：
/// - `/live.m3u8` 每次请求都重新拉远端清单（直播清单会滚动），把非 `#`
///   行规范成绝对地址，再改写成 `/seg/<序号>` 返回，标签原样保留；
/// - `/seg/<n>` 命中内存 LRU 直接返回，未命中现拉；返回后后台并行预取
///   后面 3 片，让缓冲始终领先播放位置。
///
/// 只在「电台 + HLS + 非投屏」时启用；起播失败一律回退原地址，绝不抛异常
/// 打断播放（与 [CastStreamProxy] 同一套「条件导入 + 本地 HttpServer」模式）。
class RadioHlsProxy {
  /// 分片缓存上限：条数 / 字节数，任一超限即按 LRU 淘汰最旧的
  static const int _kMaxSegs = 24;
  static const int _kMaxCacheBytes = 16 * 1024 * 1024;

  /// 预取窗口：紧跟当前片之后最多 3 片，同时也是预取并发上限
  static const int _kPrefetchAhead = 3;

  static HttpServer? _server;
  static String _playlistUrl = '';
  static String _userAgent = '';
  static String _referer = '';

  /// 分片地址 -> 序号（清单重写时登记，保证同一片序号稳定）
  static final Map<String, int> _idByUrl = <String, int>{};
  static final Map<int, String> _urlById = <int, String>{};
  static int _nextId = 0;

  /// 内存 LRU：key = 分片序号，value = 分片字节
  static final LinkedHashMap<int, Uint8List> _cache =
      LinkedHashMap<int, Uint8List>();
  static int _cacheBytes = 0;

  /// 正在预取中的分片序号（去重，避免同一片被拉多次）
  static final Set<int> _prefetching = <int>{};

  /// 把电台 HLS 清单包装成本地代理地址。
  ///
  /// 返回给播放器用的地址（`http://127.0.0.1:<port>/live.m3u8`）；
  /// 任何失败都返回 [playlistUrl] 原件，调用方不需要处理异常。
  static Future<String> start(
    String playlistUrl, {
    String userAgent = '',
    String referer = '',
  }) async {
    // 单例：同时只有一路电台，先停掉上一次（换台/重载）
    await stop();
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
      // 起播前先探一次清单：远端拒绝（UA/防盗链/域名只对浏览器放开）时
      // 直接回退直连，绝不让内核拿到一个必然 502 的本地地址。
      // 探测复用正式请求的那条路径，顺带把首屏分片序号先登记好。
      final probe = await _fetchPlaylist().timeout(
        const Duration(seconds: 6),
        onTimeout: () => null,
      );
      if (probe == null) {
        CastLog.write('radio hls proxy probe FAILED, fallback direct');
        await stop();
        return playlistUrl;
      }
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
    final text = await _fetchPlaylist();
    if (text == null) {
      await _closeQuietly(req.response, HttpStatus.badGateway);
      return;
    }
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

  static Future<String?> _fetchPlaylist() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final uri = Uri.parse(_playlistUrl);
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
      return _rewritePlaylist(raw, uri);
    } catch (e) {
      CastLog.write('radio hls proxy playlist FAILED: $e');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  /// 把非 `#` 行（分片/子清单地址）规范成绝对地址，并换成 `/seg/<序号>`。
  /// `#EXTINF`、`#EXT-X-MEDIA-SEQUENCE`、`#EXT-X-TARGETDURATION` 等标签
  /// 原样保留，不自造标签。
  static String _rewritePlaylist(String text, Uri base) {
    final out = StringBuffer();
    final used = <int>{};
    for (final rawLine in text.split('\n')) {
      final line = rawLine.trimRight();
      if (line.trim().isEmpty || line.trimLeft().startsWith('#')) {
        out.writeln(line);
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
    try {
      req.response.statusCode = HttpStatus.ok;
      // 电台 HLS 分片是 MPEG-TS 封装的音频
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
