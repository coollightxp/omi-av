/// 在线电台目录里的一条记录（Radio Browser 的瘦身版）。
///
/// 只留播放与展示需要的字段：地址用 `url_resolved`（服务端已经
/// 跟随过重定向），码率/编码用于在列表里给出「能不能播」的预期。
class RadioStation {
  const RadioStation({
    required this.id,
    required this.name,
    required this.url,
    this.altUrls = const <String>[],
    this.favicon = '',
    this.tags = '',
    this.country = '',
    this.codec = '',
    this.bitrate = 0,
    this.clickCount = 0,
  });

  /// stationuuid，去重与「已添加」判断都靠它
  final String id;
  final String name;
  final String url;

  /// 同一个台在目录里的其它流地址（合并时收集，主地址之外的备用源）。
  /// 添加进「我的电台」后这些会一起变成该台的节目源，可在播放页切换，
  /// 而不是在搜索结果里列成好几条同名电台。
  final List<String> altUrls;

  /// 全部流地址：主地址在前，其余按收集顺序，已去重
  List<String> get allUrls {
    final out = <String>[];
    for (final u in <String>[url, ...altUrls]) {
      final t = u.trim();
      if (t.isEmpty || out.contains(t)) continue;
      out.add(t);
    }
    return out;
  }

  /// 把另一条地址并成备用源（已在列表里则不重复添加）
  RadioStation withExtraUrl(String extra) {
    final t = extra.trim();
    if (t.isEmpty || t == url || altUrls.contains(t)) return this;
    return RadioStation(
      id: id,
      name: name,
      url: url,
      altUrls: <String>[...altUrls, t],
      favicon: favicon,
      tags: tags,
      country: country,
      codec: codec,
      bitrate: bitrate,
      clickCount: clickCount,
    );
  }

  final String favicon;
  final String tags;
  final String country;
  final String codec;
  final int bitrate;
  final int clickCount;

  /// 列表副标题：国家 · 码率 · 编码（缺什么省什么）
  String get subtitle {
    final parts = <String>[
      if (country.isNotEmpty) country,
      if (bitrate > 0) '${bitrate}kbps',
      if (codec.isNotEmpty) codec.toUpperCase(),
    ];
    return parts.join(' · ');
  }

  /// 标签取前三个，去掉空白项
  String get tagLine {
    final list = tags
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .take(3)
        .toList();
    return list.join(' / ');
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'url': url,
        if (altUrls.isNotEmpty) 'altUrls': altUrls,
        'favicon': favicon,
        'tags': tags,
        'country': country,
        'codec': codec,
        'bitrate': bitrate,
        'clickCount': clickCount,
      };

  factory RadioStation.fromJson(Map<String, dynamic> json) => RadioStation(
        id: (json['id'] ?? '').toString(),
        name: (json['name'] ?? '').toString(),
        url: (json['url'] ?? '').toString(),
        altUrls: <String>[
          for (final u in (json['altUrls'] as List? ?? const []))
            if (u != null && u.toString().trim().isNotEmpty) u.toString(),
        ],
        favicon: (json['favicon'] ?? '').toString(),
        tags: (json['tags'] ?? '').toString(),
        country: (json['country'] ?? '').toString(),
        codec: (json['codec'] ?? '').toString(),
        bitrate: (json['bitrate'] as num?)?.toInt() ?? 0,
        clickCount: (json['clickCount'] as num?)?.toInt() ?? 0,
      );
}
