// 条件导出：Web 端空实现（原样返回地址），桌面/移动端为本地 HLS 代理
export 'radio_hls_proxy_stub.dart'
    if (dart.library.io) 'radio_hls_proxy_io.dart';
