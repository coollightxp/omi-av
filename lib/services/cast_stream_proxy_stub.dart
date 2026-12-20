/// Web 端空实现：浏览器无法起本地 HTTP 服务
class CastStreamProxy {
  CastStreamProxy._();
  static final CastStreamProxy instance = CastStreamProxy._();

  Future<String?> wrapUrl(String rawUrl) async => null;
  Future<void> stop() async {}

  /// Web 端没有中转、也没有直链缓存
  static Future<String?> cachedDirect(String rawUrl) async => null;
}
