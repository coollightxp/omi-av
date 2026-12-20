import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../../models/channel.dart';
import '../../services/channel_logo.dart';
import '../../services/radio_logo.dart';

/// 统一台标（电视 / 电台共用）。
///
/// 四级回退，逐级降级、永不空白：
/// 1. 内置 `assets/logos`（按台名匹配，离线可用、质量最好）
/// 2. 源里给的在线 `tvg-logo`
/// 3. Radio Browser 按台名补的 favicon（走 [RadioLogo] 的本地索引）
/// 4. 字母台标：深蓝渐变底 + 白色首字
///
/// 电台用圆形（广播台的行业惯例），电视用圆角方形，两者靠 [circular]
/// 区分，也可以由调用方显式指定。
///
/// 在线台标不走 Image.network：不少 IPTV 清单把 tvg-logo 指向已经挂掉的
/// 图床（典型 `epg.112114.xyz`，实测连 10 秒都不响应），而 Image.network
/// 没有超时、失败后也不记结果——列表每次重建（缩放窗口、切台刷新、滚动
/// 回收重排）都会把整批图重新请求一遍，表现就是台标一直"慢慢生成、还总
/// 刷新"。这里自己取字节：3 秒超时、成功后内存缓存、失败按 URL/按主机
/// 记一段时间不再重试，界面先显示字母台标，取到图再换。
class ChannelBadge extends StatefulWidget {
  const ChannelBadge({
    super.key,
    required this.channel,
    this.size = 24,
    this.width,
    this.circular,
    this.background = const Color(0x14FFFFFF),
    this.extraLogoUrls = const [],
    this.imageInset = 0.10,
  });

  final Channel channel;
  final double size;

  /// 容器宽度。不传 = 正方形 [size]×[size]。
  ///
  /// 不少台标是横向长图（圆标 + 台名文字，如各省卫视官方 logo），
  /// 塞进正方形里 contain 会缩成很小一团；底部信息面板这类横向空间
  /// 充裕的地方给 1.6 倍宽度，横向 logo 就能铺开显示
  final double? width;

  /// 为空时按频道类型决定：电台圆形、电视圆角方
  final bool? circular;

  /// 图片底衬色（透明台标叠在深色背景上更容易看清）
  final Color background;

  /// 额外的在线候选（如 EPG 匹配到的台标），按顺序排在
  /// `channel.logoUrl` 之后尝试；用于保留旧面板「EPG icon 优先」的行为
  final List<String> extraLogoUrls;

  /// 图片台标四周留白比例（0 = 图顶满占位）。
  ///
  /// 小面板/列表里 10% 留白看着舒服；但「正在收听」那种 176px 大圆里
  /// 一缩就变成「圆圈中间飘一张白底小卡片」，很难看——那里传 0 充满
  final double imageInset;

  @override
  State<ChannelBadge> createState() => _ChannelBadgeState();
}

class _ChannelBadgeState extends State<ChannelBadge> {
  Uint8List? _bytes;
  bool _loading = false;

  bool get _isRound => widget.circular ?? widget.channel.isRadio;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(covariant ChannelBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    final changed = oldWidget.channel.id != widget.channel.id ||
        oldWidget.channel.logoUrl != widget.channel.logoUrl ||
        oldWidget.channel.name != widget.channel.name ||
        oldWidget.extraLogoUrls.length != widget.extraLogoUrls.length;
    if (!changed) return;
    _bytes = null;
    _resolve();
  }

  /// 候选顺序：源 tvg-logo → EPG 匹配 → Radio Browser
  List<String> get _candidates => [
        if (widget.channel.logoUrl.isNotEmpty) widget.channel.logoUrl,
        ...widget.extraLogoUrls.where((u) => u.isNotEmpty),
        RadioLogo.logoFor(widget.channel),
      ].where((u) => u.isNotEmpty && !_LogoCache.isBlocked(u)).toList();

  Future<void> _resolve() async {
    if (_loading) return;
    final urls = _candidates;
    if (urls.isEmpty) return;
    _loading = true;
    try {
      for (final u in urls) {
        final cached = _LogoCache.memory(u);
        if (cached != null) {
          if (mounted) setState(() => _bytes = cached);
          return;
        }
        final b = await _LogoCache.fetch(u);
        if (b != null) {
          if (mounted) setState(() => _bytes = b);
          return;
        }
      }
    } finally {
      _loading = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(_isRound ? widget.size / 2 : widget.size * 0.22),
      child: Container(
        width: widget.width ?? widget.size,
        height: widget.size,
        color: widget.background,
        child: _content(),
      ),
    );
  }

  Widget _content() {
    final asset = ChannelLogo.assetFor(widget.channel);
    if (asset.isNotEmpty) {
      return _inset(Image.asset(
        asset,
        fit: BoxFit.contain,
        gaplessPlayback: true,
        errorBuilder: (_, __, ___) => _letter(),
      ));
    }
    final bytes = _bytes;
    if (bytes != null) {
      return _inset(Image.memory(
        bytes,
        fit: BoxFit.contain,
        gaplessPlayback: true,
        errorBuilder: (_, __, ___) => _letter(),
      ));
    }
    return _letter();
  }

  /// 台标图在容器内的留白：官方 logo 普遍顶满画布，视觉上比旁边的
  /// 文字大一圈。占位尺寸不动（保持与相邻元素的对齐/间距），图先
  /// 四周各缩 [widget.imageInset] 再 contain，看上去比例舒服。
  /// 字母台标不走这里——它自带 14% 内边距，再缩就太小了。
  Widget _inset(Widget child) {
    if (widget.imageInset <= 0) return child;
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: (widget.width ?? widget.size) * widget.imageInset,
        vertical: widget.size * widget.imageInset,
      ),
      child: child,
    );
  }

  /// 字母台标：深蓝底 + 白色首字。
  /// 电台取前两个字（「中国之声」→「中国」在 24px 下挤，仍只取首字），
  /// 英文取前两位（CNR / CRI 这类缩写比单字母好认）。
  Widget _letter() {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF1E3A8A), Color(0xFF0F172A)],
        ),
      ),
      alignment: Alignment.center,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Padding(
          padding: EdgeInsets.all(widget.size * 0.14),
          child: Text(
            _initials(widget.channel.name),
            maxLines: 1,
            style: TextStyle(
              color: Colors.white,
              fontSize: widget.size * 0.46,
              fontWeight: FontWeight.w700,
              height: 1,
              letterSpacing: 0,
            ),
          ),
        ),
      ),
    );
  }

  static String _initials(String name) {
    final s = name.trim();
    if (s.isEmpty) return '📻';
    // 中文/日韩：首字
    final first = s.characters.first;
    if (RegExp(r'[\u4e00-\u9fa5\u3040-\u30ff]').hasMatch(first)) {
      return first;
    }
    // 英文数字：取前两位字母（跳过空格与符号）
    final letters = s.replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
    if (letters.isEmpty) return first;
    return letters.substring(0, letters.length >= 2 ? 2 : 1).toUpperCase();
  }
}

/// 在线台标的进程内缓存。
class _LogoCache {
  _LogoCache._();

  /// 成功取到的图（按 URL），最多留 300 张，超出丢最早的一批
  static final Map<String, Uint8List> _ok = {};

  /// 失败过的 URL：到期前不再请求（图床挂了，重试只会更慢）
  static final Map<String, DateTime> _badUrls = {};

  /// 主机黑名单：同一主机连续失败 3 张后整段时间不再尝试，
  /// 避免 146 个台排队等同一个挂掉的图床（每个 3 秒超时）
  static final Map<String, DateTime> _badHosts = {};
  static final Map<String, int> _hostFails = {};

  /// 正在下载的 URL：同一张图被多处同时用到时只发一个请求
  static final Map<String, Future<Uint8List?>> _inflight = {};

  static const int _maxEntries = 300;
  static const int _maxBytes = 24 * 1024 * 1024;
  static int _totalBytes = 0;
  static const Duration _urlTtl = Duration(minutes: 30);
  static const Duration _hostTtl = Duration(minutes: 10);

  static bool isBlocked(String url) {
    final now = DateTime.now();
    final until = _badUrls[url];
    if (until != null && now.isBefore(until)) return true;
    final host = Uri.tryParse(url)?.host ?? '';
    final hostUntil = _badHosts[host];
    return hostUntil != null && now.isBefore(hostUntil);
  }

  static Uint8List? memory(String url) => _ok[url];

  static Future<Uint8List?> fetch(String url) {
    final existing = _inflight[url];
    if (existing != null) return existing;
    final fut = _download(url);
    _inflight[url] = fut;
    return fut.whenComplete(() => _inflight.remove(url));
  }

  static void _markBad(String url) {
    _badUrls[url] = DateTime.now().add(_urlTtl);
    final host = Uri.tryParse(url)?.host ?? '';
    if (host.isEmpty) return;
    final n = (_hostFails[host] ?? 0) + 1;
    _hostFails[host] = n;
    if (n >= 3) {
      _badHosts[host] = DateTime.now().add(_hostTtl);
      _hostFails[host] = 0;
      // 该主机下已缓存的失败 URL 一起清掉，防止无限增长
      _badUrls.removeWhere((u, _) => (Uri.tryParse(u)?.host ?? '') == host);
    }
  }

  static Future<Uint8List?> _download(String url) async {
    final client = http.Client();
    try {
      final req = http.Request('GET', Uri.parse(url));
      final resp = await client.send(req).timeout(const Duration(seconds: 3));
      if (resp.statusCode != 200) {
        _markBad(url);
        return null;
      }
      final ct = (resp.headers['content-type'] ?? '').toLowerCase();
      if (ct.isNotEmpty && !ct.contains('image')) {
        // 图床挂掉时常返回 HTML 错误页，别把它当图缓存
        _markBad(url);
        return null;
      }
      const cap = 512 * 1024;
      final bb = BytesBuilder(copy: false);
      await for (final chunk in resp.stream.timeout(const Duration(seconds: 4))) {
        bb.add(chunk);
        if (bb.length >= cap) break;
      }
      final bytes = bb.takeBytes();
      if (bytes.isEmpty) {
        _markBad(url);
        return null;
      }
      _ok[url] = bytes;
      _totalBytes += bytes.length;
      while (_ok.length > _maxEntries || _totalBytes > _maxBytes) {
        final firstKey = _ok.keys.first;
        final removed = _ok.remove(firstKey);
        if (removed == null) break;
        _totalBytes -= removed.length;
      }
      return bytes;
    } catch (_) {
      _markBad(url);
      return null;
    } finally {
      client.close();
    }
  }
}
