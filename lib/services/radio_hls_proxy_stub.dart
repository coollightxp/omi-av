/// Web 端空实现：浏览器无法起本地 HTTP 服务，直接把原地址交给播放器
class RadioHlsProxy {
  /// Web 端永远不做代理，调用方不需要据此换源
  static bool lastStartOk = false;

  /// 返回给播放器用的地址：Web 端不做代理，原样返回
  static Future<String> start(
    String playlistUrl, {
    String userAgent = '',
    String referer = '',
  }) async =>
      playlistUrl;

  static Future<void> stop() async {}
}
