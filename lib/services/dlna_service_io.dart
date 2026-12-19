import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'cast_log.dart';

/// DLNA/UPnP 回调集合：由播放器注入实际控制能力
class DlnaHooks {
  final void Function(String url, String title) onPlay;
  final void Function() onPause;
  final void Function() onResume;
  final void Function() onStop;
  final void Function(Duration position) onSeek;
  final void Function(double volume) onSetVolume;
  final void Function(bool muted) onSetMute;
  final String Function() transportState;
  final Duration Function() position;
  final Duration Function() duration;
  final double Function() volume;
  final bool Function() muted;

  const DlnaHooks({
    required this.onPlay,
    required this.onPause,
    required this.onResume,
    required this.onStop,
    required this.onSeek,
    required this.onSetVolume,
    required this.onSetMute,
    required this.transportState,
    required this.position,
    required this.duration,
    required this.volume,
    required this.muted,
  });
}

/// DLNA/UPnP MediaRenderer 服务（接收手机等设备投屏）
///
/// 实现：SSDP 组播发现（1900/UDP）+ HTTP 设备描述/SCPD + SOAP 控制端点。
/// 支持 AVTransport（SetAVTransportURI/Play/Pause/Stop/Seek）与
/// RenderingControl（音量），Stop 时由播放器恢复投屏前状态。
class DlnaService {
  HttpServer? _http;
  RawDatagramSocket? _ssdp;
  Timer? _aliveTimer;
  String _uuid = '';
  String _name = '';
  int _port = 0;
  String _ip = '127.0.0.1';

  /// 启动时缓存的本机网卡列表（供按对端子网选择 LOCATION IP 使用）
  List<NetworkInterface> _ifaces = [];
  DlnaHooks? _hooks;
  String? _currentUri;
  String _currentTitle = '';
  String _currentMetaData = '';

  /// 每张非回环网卡各绑一个 UDP 发送 socket。
  ///
  /// Dart 没有 IP_MULTICAST_IF，绑定本机 IP 是唯一能强制组播出口网卡的
  /// 办法。多网卡机器（有线 + WiFi、VMware/VirtualBox 虚拟网卡、VPN）上，
  /// 只从主 socket 发会走默认路由那张卡，手机所在子网根本收不到 alive/
  /// byebye——表现就是「投屏断了，手机还显示投屏中」或「搜不到设备」。
  final List<RawDatagramSocket> _ifaceSocks = [];

  /// 网络巡检定时器（见 [_watchNetwork]）：长期运行中网络会变，
  /// 组播成员关系与按网卡绑定的发送 socket 会静默失效
  Timer? _netWatchTimer;

  /// 上次记录的网卡指纹（网卡名 + IPv4 地址的有序集合）
  String _ifaceSig = '';

  /// 巡检节拍：网卡没变化时也用它驱动「定期补 join / 定期重建接收 socket」
  int _watchTick = 0;

  /// 最近一次记录 M-SEARCH 的时刻。
  /// 热点下「NewBox/SonicePlus 搜不到设备」时，先看这条包到底有没有到：
  /// 没有 = 热点的网络共享把组播过滤了，App 这边无能为力；有 = 我们的
  /// 应答丢了/地址不对，那时才需要改应答路径。
  DateTime? _lastSearchLogAt;

  /// alive 轮次计数：每 6 轮（约 30 秒）额外补发一次子网广播 / 网关单播
  int _aliveTick = 0;

  /// 巡检重入保护（_watchNetwork 是异步的）
  bool _netRefreshing = false;

  /// GENA 事件订阅：key = 事件路径（/event/AVTransport 等）
  final Map<String, _EventSubscription> _subs = {};
  static const _subLifetime = Duration(seconds: 300);

  /// 播放中定时把进度/状态推给订阅者（发送端可实时显示播放进度）
  Timer? _positionEventTimer;
  String? _lastPushedState;
  int _lastPushedPosSec = -1;

  /// 起播确认监视：SetAVTransportURI/Play 后短时间内高频检查状态，
  /// 一旦对外状态变成 PLAYING 立即推送事件。
  /// 抖音极速版等发送端在 SetURI 后只等约 2~3 秒，收不到 PLAYING
  /// 就判定“投屏失败”（即使稍后实际已播放），并禁用清晰度切换等功能。
  Timer? _readyWatchTimer;
  String? _readyWatchLastState;

  /// 最近一次命令期望的对外状态（Macast 同款：命令驱动而非播放器驱动）。
  /// SetURI→PAUSED_PLAYBACK，Play→PLAYING，Pause→PAUSED_PLAYBACK。
  /// 抖音(乐播SDK)在 Play 后几百毫秒内就轮询 GetTransportInfo，
  /// 若等播放器真正 init 完（约1秒）才报 PLAYING 会超出其等待窗口，
  /// 触发 Stop+SetURI 无限重试（即"放停放停"闪联）。
  String? _cmdState;

  bool get isRunning => _http != null && _ssdp != null;

  /// 本机（接收端 UI）主动断开投屏：清媒体 + 推 STOPPED 事件 +
  /// 终止所有 GENA 订阅 + SSDP byebye 一轮（微信视频号不解析事件、
  /// 不续订订阅，只有设备从 SSDP 消失才会清投屏 UI；byebye 只发一次，
  /// 设备仍在线，正常 alive 周期广播不受影响）
  void kickCastClients(
      {bool keepAlive = true, bool pushStopped = true, bool forceByebye = false}) {
    final wasActive = _currentUri != null && _currentUri!.isNotEmpty;
    _currentUri = null;
    _currentTitle = '';
    _currentMetaData = '';
    _cmdState = null;
    _lastPushedPosSec = -1;
    // 推 STOPPED + 终止订阅：微信轮询失败后也不会再续上事件通道
    final avt = _subs['/event/AVTransport'];
    if (wasActive && avt != null && pushStopped) {
      _lastPushedState = 'STOPPED';
      unawaited(_notify(avt, _avtStoppedEventBody()));
    }
    for (final sub in _subs.values.toList()) {
      sub.expireTimer.cancel();
    }
    _subs.clear();
    _lastPushedState = null;
    if (wasActive || forceByebye) _notifyByebye(keepAlive: keepAlive);
    CastLog.write('DLNA kickCastClients wasActive=$wasActive '
        'keepAlive=$keepAlive');
  }

  /// 退出程序 / 关机 / 关服务前的最后一次断开通知（v2.3.67）。
  ///
  /// 与 [kickCastClients] 的区别：
  /// 1. **不补 alive**——设备马上要消失，补 alive 会让发送端刚清掉 UI
  ///    又看到「设备在线」；
  /// 2. **STOPPED 事件限时等它发完**——进程随后就退，不能像普通断开那样
  ///    只 fire-and-forget；
  /// 3. **无媒体也要 byebye**——「等待投屏」态里 `_currentUri` 已经是空的，
  ///    但设备本身要离开网络，发送端的设备列表也得清掉；
  /// 4. **等 150ms 再关 socket**——UDP 无连接，send() 只是入队，
  ///    紧接着 close() 会把 byebye 包直接丢掉，发送端永远收不到。
  Future<void> shutdownCastLink() async {
    final wasActive = _currentUri != null && _currentUri!.isNotEmpty;
    final avt = _subs['/event/AVTransport'];
    if (wasActive && avt != null) {
      try {
        await _notify(avt, _avtStoppedEventBody())
            .timeout(const Duration(milliseconds: 400));
      } catch (_) {}
    }
    kickCastClients(keepAlive: false, pushStopped: false);
    if (!wasActive) _notifyByebye(keepAlive: false);
    // 两个分支都刚发过 byebye（有媒体时由 kick 发），都要给网卡时间
    await Future<void>.delayed(const Duration(milliseconds: 150));
    stop();
    CastLog.write('DLNA shutdownCastLink done wasActive=$wasActive');
  }

  /// SSDP byebye：设备「消失」一次，强制微信等轮询型 DMC 清掉投屏态
  void _notifyByebye({bool keepAlive = true}) {
    if (_ssdp == null) return;
    final usnBase = 'uuid:$_uuid';
    final entries = <List<String>>[
      ['upnp:rootdevice', '$usnBase::upnp:rootdevice'],
      [usnBase, usnBase],
      [
        'urn:schemas-upnp-org:device:MediaRenderer:1',
        '$usnBase::urn:schemas-upnp-org:device:MediaRenderer:1'
      ],
      [
        'urn:schemas-upnp-org:service:AVTransport:1',
        '$usnBase::urn:schemas-upnp-org:service:AVTransport:1'
      ],
      [
        'urn:schemas-upnp-org:service:RenderingControl:1',
        '$usnBase::urn:schemas-upnp-org:service:RenderingControl:1'
      ],
      [
        'urn:schemas-upnp-org:service:ConnectionManager:1',
        '$usnBase::urn:schemas-upnp-org:service:ConnectionManager:1'
      ],
    ];
    for (final e in entries) {
      final pkt = 'NOTIFY * HTTP/1.1\r\n'
          'HOST: 239.255.255.250:1900\r\n'
          'NT: ${e[0]}\r\n'
          'NTS: ssdp:byebye\r\n'
          'SERVER: Omi/1.0 UPnP/1.0\r\n'
          'BOOTID.UPNP.ORG: 1\r\n'
          'CONFIGID.UPNP.ORG: 1\r\n'
          'USN: ${e[1]}\r\n\r\n';
      _multicast(pkt);
    }
    // byebye 后补一组 alive，让设备「消失一下立刻回来」：
    // 微信已收到 byebye 会清投屏态，其它 App 几乎无感。只补一轮在热点/
    // 投屏中 CDN 大流量丢包时经常被吃掉，发送端重扫就要等下一个 5 秒周期
    // alive 才出现（用户实测「已经投上了，再投新的要等很久才刷出设备名」）。
    // 这里连发 3 轮（0/250/600ms），错开丢包窗口；USN 去重不会出现重复设备。
    // 退出/关机场景传 keepAlive=false：设备真的要没了，不能补。
    if (keepAlive) {
      _notifyAlive();
      Future.delayed(const Duration(milliseconds: 250), () {
        if (_ssdp != null) _notifyAlive();
      });
      Future.delayed(const Duration(milliseconds: 600), () {
        if (_ssdp != null) _notifyAlive();
      });
    }
  }

  /// 清空当前投屏媒体：投屏结束（Stop/自动恢复）后调用，
  /// 这样发送端轮询 GetMediaInfo/GetPositionInfo 时看到无媒体，
  /// 即使 GENA 通知因跨网段发不出去，发送端也能知道投屏已结束
  /// （否则发送端会一直显示"已连接"，点断开也无反应）。
  /// 同时立即向订阅者推一条 STOPPED 事件——这是接收端主动断开时
  /// 通知投送端的关键：不推的话它那边还显示"投屏中"。
  void clearCurrentMedia() {
    final wasActive = _currentUri != null && _currentUri!.isNotEmpty;
    _currentUri = null;
    _currentTitle = '';
    _currentMetaData = '';
    _cmdState = null;
    _lastPushedPosSec = -1;
    if (wasActive) {
      final sub = _subs['/event/AVTransport'];
      if (sub != null) {
        _lastPushedState = 'STOPPED';
        _notify(sub, _avtEventBody());
        return;
      }
    }
    _lastPushedState = null;
  }

  /// 设备名称（Omi + 机器标识）
  String get deviceName => _name;

  /// HTTP 服务地址（http://ip:port），用于排查连通性
  String get deviceEndpoint => 'http://$_ip:$_port';

  /// 启动服务；任何失败静默返回，不阻塞播放器
  Future<void> start({required String uuid, required DlnaHooks hooks}) async {
    if (_http != null || _ssdp != null) return;
    _uuid = uuid;
    _hooks = hooks;
    try {
      _name = _resolveName();
      final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      _http = server;
      _port = server.port;
      server.listen(_handleRequest, onError: (_) {});
    } catch (_) {
      _http = null;
      return;
    }
    try {
      _ifaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      _ip = await _localIp();
      await _startSsdp();
    } catch (_) {}

    // 播放中每 2 秒向订阅者推送一次播放状态/进度，
    // 发送端（手机）就能实时显示播放位置、播放/暂停状态。
    // 状态变化时立即推；位置整秒变化时推送，避免无意义风暴。
    _positionEventTimer =
        Timer.periodic(const Duration(seconds: 2), (_) => _pushTick());

    // 网络巡检：SSDP 的组播成员关系、按网卡绑定的发送 socket、对外
    // 通告的 LOCATION 地址，全部只在启动那一刻确定。连热点、WiFi 换网、
    // DHCP 换址、驱动重置之后这份状态就过期了；以前只能由用户手动
    // 「关开投屏服务」重建（见 [_watchNetwork]）
    _netWatchTimer?.cancel();
    _netWatchTimer =
        Timer.periodic(const Duration(seconds: 15), (_) => _watchNetwork());
  }

  void _pushTick() {
    final sub = _subs['/event/AVTransport'];
    if (sub == null || _hooks == null) return;
    final state = _exposedState;
    final posSec = _hooks!.position().inSeconds;
    if (state != _lastPushedState) {
      _lastPushedState = state;
      _lastPushedPosSec = posSec;
      _notify(sub, _avtEventBody());
    } else if (state == 'PLAYING' && posSec != _lastPushedPosSec) {
      _lastPushedPosSec = posSec;
      _notify(sub, _avtEventBody());
    }
  }

  /// 对外（投送端/控制点）暴露的传输状态。
  /// 无投屏媒体时一律 STOPPED：投屏断开后本地会恢复之前的频道，
  /// 但那是本机的事，不能把本地的 PLAYING 报给投送端，
  /// 否则它一直认为投屏还在进行、UI 停在"投屏中"。
  /// 播放器真实状态为 PLAYING/STOPPED 时以真实为准；loading/buffering
  /// 期间按最近命令上报（_cmdState，Macast 同款命令驱动），
  /// 抖音在 Play 后几百毫秒内轮询即可见到 PLAYING，不会触发重试。
  String get _exposedState {
    final uri = _currentUri;
    if (uri == null || uri.isEmpty) return 'STOPPED';
    final real = _hooks?.transportState() ?? 'STOPPED';
    if (real == 'PLAYING' || real == 'STOPPED') return real;
    return _cmdState ?? real;
  }

  void stop() {
    _aliveTimer?.cancel();
    _positionEventTimer?.cancel();
    _readyWatchTimer?.cancel();
    _netWatchTimer?.cancel();
    for (final s in _subs.values) {
      s.expireTimer.cancel();
    }
    _subs.clear();
    _ssdp?.close();
    for (final s in _ifaceSocks) {
      try {
        s.close();
      } catch (_) {}
    }
    _ifaceSocks.clear();
    _http?.close();
    _aliveTimer = null;
    _positionEventTimer = null;
    _readyWatchTimer = null;
    _netWatchTimer = null;
    _ifaceSig = '';
    _watchTick = 0;
    _ssdp = null;
    _http = null;
  }

  /// 启动起播确认监视：每 200ms 检查一次，状态变化即推送，
  /// 见到 PLAYING 后停止；最长 9 秒。
  void _startReadyWatch() {
    _readyWatchTimer?.cancel();
    _readyWatchLastState = _exposedState;
    var ticks = 0;
    _readyWatchTimer = Timer.periodic(const Duration(milliseconds: 200), (t) {
      ticks++;
      final sub = _subs['/event/AVTransport'];
      final state = _exposedState;
      if (sub != null && state != _readyWatchLastState) {
        _readyWatchLastState = state;
        _lastPushedState = state;
        _notify(sub, _avtEventBody());
      }
      if (state == 'PLAYING' || ticks >= 45) {
        t.cancel();
        _readyWatchTimer = null;
      }
    });
  }

  // ==================== 设备名称 ====================

  String _resolveName() {
    String host = '';
    try {
      host = Platform.localHostname;
    } catch (_) {}
    final lower = host.toLowerCase();
    if (host.isNotEmpty &&
        lower != 'localhost' &&
        !lower.startsWith('android-') &&
        RegExp(r'^[a-zA-Z0-9\-_]+$').hasMatch(host)) {
      return 'Omi-$host';
    }
    // hostname 不可靠（如安卓模拟器）时用 uuid 前缀
    final suffix = _uuid.length >= 6 ? _uuid.substring(0, 6) : _uuid;
    return 'Omi-${suffix.toUpperCase()}';
  }

  /// 选择最可能被手机访问到的本机 IP：
  /// 优先 192.168.* 真实网卡，其次 10.* / 172.16-31.*，
  /// 跳过链路本地地址并降低虚拟网卡（VMware/Hyper-V/WSL 等）优先级
  Future<String> _localIp() async {
    try {
      final ifs = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      String best = '';
      var bestScore = -1;
      for (final i in ifs) {
        final name = i.name.toLowerCase();
        final isVirtual = name.contains('virtual') ||
            name.contains('vmware') ||
            name.contains('hyper-v') ||
            name.contains('vethernet') ||
            name.contains('wsl') ||
            name.contains('docker') ||
            name.contains('vbox') ||
            name.contains('loopback');
        for (final a in i.addresses) {
          if (a.isLoopback) continue;
          final addr = a.address;
          int score;
          if (addr.startsWith('169.254.')) {
            continue; // 链路本地不可用
          } else if (addr.startsWith('192.168.')) {
            score = isVirtual ? 40 : 100;
          } else if (addr.startsWith('10.')) {
            score = isVirtual ? 30 : 80;
          } else if (addr.startsWith('172.')) {
            final second = int.tryParse(addr.split('.')[1]) ?? 0;
            if (second >= 16 && second <= 31) {
              score = isVirtual ? 20 : 60;
            } else {
              continue;
            }
          } else {
            score = 5; // 其它地址保底
          }
          if (score > bestScore) {
            bestScore = score;
            best = addr;
          }
        }
      }
      if (best.isNotEmpty) return best;
    } catch (_) {}
    return '127.0.0.1';
  }

  // ==================== SSDP 发现 ====================

  Future<void> _startSsdp() async {
    final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4, 1900,
        reuseAddress: true);
    // 在所有非回环网卡上加入组播组（虚拟网卡多的机器上，
    // 只加默认网卡会导致手机扫描不到）
    try {
      final ifs = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      for (final i in ifs) {
        try {
          socket.joinMulticast(InternetAddress('239.255.255.250'), i);
        } catch (_) {}
      }
    } catch (_) {
      try {
        socket.joinMulticast(InternetAddress('239.255.255.250'));
      } catch (_) {}
    }
    _ssdp = socket;
    // 每张网卡再绑一个发送 socket：主 socket 只能走默认路由那张卡
    await _bindIfaceSocks();
    // 记下启动时的网卡指纹，巡检据此判断网络是否变了
    _ifaceSig = _ifaceSigOf(_ifaces);
    _listenSsdp(socket);
    // 启动时主动通告存在，提高被投屏端发现的概率
    for (var i = 0; i < 3; i++) {
      _notifyAlive();
      await Future.delayed(const Duration(milliseconds: 400));
    }
    // 周期通告 5 秒一次：开热点的手机自己当发送端时，它发出的
    // M-SEARCH 组播在热点网卡上常被系统延迟/丢弃（tethering 对
    // 宿主机组播支持差），发现设备很大程度靠被动收 alive。
    // 投屏进行中 CDN 流量大，组播丢包率更高——10 秒一次时发送端
    // 想「再投一条」经常刷不出设备；5 秒一轮 6 个小包，开销可忽略
    _aliveTimer =
        Timer.periodic(const Duration(seconds: 5), (_) => _notifyAlive());
  }

  /// 给每张非回环 IPv4 网卡绑一个 UDP 发送 socket（任意端口）。
  /// 绑定本机 IP 后，发往 239.255.255.250:1900 的包会强制从这张网卡出去。
  Future<void> _bindIfaceSocks() async {
    final seen = <String>{};
    for (final i in _ifaces) {
      for (final a in i.addresses) {
        if (a.isLoopback || a.type != InternetAddressType.IPv4) continue;
        if (a.address.startsWith('169.254.')) continue;
        if (!seen.add(a.address)) continue;
        try {
          _ifaceSocks.add(await RawDatagramSocket.bind(a, 0));
        } catch (_) {}
      }
    }
  }

  /// 1900 端口收包循环：只处理 M-SEARCH（alive/byebye 是别人的事）
  void _listenSsdp(RawDatagramSocket socket) {
    socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      final dg = socket.receive();
      if (dg == null) return;
      final msg = String.fromCharCodes(dg.data);
      if (!msg.toUpperCase().contains('M-SEARCH')) return;
      final st = _headerValue(msg, 'ST');
      if (st == null || st.isEmpty) return;
      // 诊断：记录主动搜索是否真的到达本机（3 秒一条，防刷屏）
      final now = DateTime.now();
      final lastLog = _lastSearchLogAt;
      if (lastLog == null ||
          now.difference(lastLog) >= const Duration(seconds: 3)) {
        _lastSearchLogAt = now;
        CastLog.write('DLNA M-SEARCH from ${dg.address.address}:${dg.port} '
            'st=$st');
      }
      _respondSearch(dg.address, dg.port, st);
    });
  }

  /// 网卡指纹：网卡名 + IPv4 地址的有序集合。
  /// 连上手机热点、WiFi 换网、DHCP 重新分配地址、虚拟网卡插拔都会改变它
  String _ifaceSigOf(List<NetworkInterface> ifs) {
    final parts = <String>[];
    for (final i in ifs) {
      for (final a in i.addresses) {
        if (a.isLoopback || a.type != InternetAddressType.IPv4) continue;
        if (a.address.startsWith('169.254.')) continue; // 链路本地：不可用
        parts.add('${i.name}/${a.address}');
      }
    }
    parts.sort();
    return parts.join('|');
  }

  /// 在所有现有网卡上重新加入组播组。
  /// 只补「成员关系」，不动 socket：Windows 上 Wi-Fi 重新关联、网卡驱动
  /// 重置、休眠唤醒后成员关系会被静默丢掉，而 socket 本身仍然正常
  void _rejoinMulticast() {
    final socket = _ssdp;
    if (socket == null) return;
    for (final i in _ifaces) {
      try {
        socket.joinMulticast(InternetAddress('239.255.255.250'), i);
      } catch (_) {}
    }
  }

  /// 网络巡检（每 15 秒一拍）：
  /// - 网卡/地址变了：重算 LOCATION 用 IP、重绑每网卡发送 socket、
  ///   重新加入组播、重新通告三轮 alive；
  /// - 没变也要定期补 join，并定期重建 1900 接收 socket。
  ///
  /// 为什么必须做：上面这些状态原本只在 [start] 那一刻建立一次。
  /// 发送（NOTIFY alive）不依赖组播成员关系，所以微信/抖音（乐播 SDK，
  /// 靠 alive 与私有发现）在状态过期后照样能找到本机；而 NewBox 这类
  /// 只发 M-SEARCH 主动搜索的标准 DLNA 客户端收不到应答，表现就是
  /// 「搜不到设备，把 App 里的投屏服务关一下再打开就好了」。
  Future<void> _watchNetwork() async {
    if (_ssdp == null || _netRefreshing) return;
    _netRefreshing = true;
    try {
      List<NetworkInterface> ifs;
      try {
        ifs = await NetworkInterface.list(
            type: InternetAddressType.IPv4, includeLoopback: false);
      } catch (_) {
        return;
      }
      final sig = _ifaceSigOf(ifs);
      if (sig != _ifaceSig) {
        _ifaceSig = sig;
        _ifaces = ifs;
        final oldIp = _ip;
        _ip = await _localIp();
        for (final s in _ifaceSocks) {
          try {
            s.close();
          } catch (_) {}
        }
        _ifaceSocks.clear();
        await _bindIfaceSocks();
        _rejoinMulticast();
        CastLog.write('DLNA net_changed $oldIp->$_ip [$sig]');
        // 地址变了：旧 LOCATION 在发送端已经失效，重新通告三轮
        for (var i = 0; i < 3; i++) {
          _notifyAlive();
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
        return;
      }
      _watchTick++;
      // 每 4 拍（约 1 分钟）补一次组播 join
      if (_watchTick % 4 == 0) _rejoinMulticast();
      // 每 20 拍（约 5 分钟）重建一次 1900 接收 socket：
      // 有些故障从地址上看不出来（收包链路静默失效），只能整条重建，
      // 等价于用户手动「关开投屏服务」，但不动 HTTP 服务/订阅/投屏状态
      if (_watchTick % 20 == 0) await _recycleSsdp();
    } catch (e) {
      CastLog.write('DLNA net_watch_error: $e');
    } finally {
      _netRefreshing = false;
    }
  }

  /// 重建 SSDP 接收 socket（先绑新的、成功后再关旧的，失败则保持原状）
  Future<void> _recycleSsdp() async {
    RawDatagramSocket socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 1900,
          reuseAddress: true);
    } catch (e) {
      CastLog.write('DLNA ssdp_recycle_failed: $e');
      return;
    }
    final old = _ssdp;
    _ssdp = socket;
    _listenSsdp(socket);
    _rejoinMulticast();
    try {
      old?.close();
    } catch (_) {}
    CastLog.write('DLNA ssdp_recycled');
  }

  /// 从主 socket + 每张网卡的 socket 各发一遍组播包。
  /// 主 socket 覆盖默认路由；绑定各网卡 IP 的 socket 覆盖其余网卡。
  /// [pktFor] 可按本机 IP 重建包体（alive 的 LOCATION 必须写该网卡的 IP，
  /// 否则多网卡时发送端拿到的是另一张卡的地址，连不回来）。
  /// 重复包对 SSDP 无副作用（接收端按 USN 去重）。
  void _multicast(String pkt,
      {String Function(String localIp)? pktFor, bool skipDefault = false}) {
    if (!skipDefault) {
      try {
        _ssdp?.send(pkt.codeUnits, InternetAddress('239.255.255.250'), 1900);
      } catch (_) {}
    }
    for (final s in _ifaceSocks) {
      try {
        final localIp = s.address.address;
        final data = (pktFor == null ? pkt : pktFor(localIp)).codeUnits;
        s.send(data, InternetAddress('239.255.255.250'), 1900);
      } catch (_) {}
    }
  }

  String? _headerValue(String msg, String field) {
    for (final line in msg.split('\r\n')) {
      final idx = line.indexOf(':');
      if (idx <= 0) continue;
      if (line.substring(0, idx).trim().toUpperCase() ==
          field.toUpperCase()) {
        return line.substring(idx + 1).trim();
      }
    }
    return null;
  }

  void _respondSearch(InternetAddress addr, int port, String st) {
    final socket = _ssdp;
    if (socket == null) return;
    // 热点/多网卡环境：请求来自哪张网卡的子网，LOCATION 就用哪张网卡的本机 IP，
    // 否则手机拿到的地址可能选到另一张网卡（如同时连路由器和手机热点），
    // 导致设备描述/SOAP 请求不可达而投屏失败
    final location = 'http://${_ipForPeer(addr.address)}:$_port/device.xml';
    final usnBase = 'uuid:$_uuid';
    void send(String stVal, String usn) {
      final resp = 'HTTP/1.1 200 OK\r\n'
          'CACHE-CONTROL: max-age=1800\r\n'
          'EXT:\r\n'
          'LOCATION: $location\r\n'
          'SERVER: Omi/1.0 UPnP/1.0\r\n'
          'BOOTID.UPNP.ORG: 1\r\n'
          'CONFIGID.UPNP.ORG: 1\r\n'
          'ST: $stVal\r\n'
          'USN: $usn\r\n\r\n';
      socket.send(resp.codeUnits, addr, port);
    }

    // 略微延迟回复，避免同网络设备风暴；**连发两轮**（100ms / 600ms）。
    // 手机热点、多网卡环境下 SSDP 单播也会丢（tethering 的 UDP 队列很小，
    // 投屏中 CDN 大流量时更明显）。只答一轮时发送端偶发拿不到应答，
    // 表现为「已经投上了，再想投新的却扫不到设备名称」，而接收端一断开
    // （byebye + alive 突发一波）又立刻出现。两轮间隔 500ms 足够错开
    // 丢包窗口；发送端按 USN 去重，不会出现重复设备。
    // 必须对 ssdp:all 回复全部 6 个 USN（含 3 个 service 类型），
    // 乐播/抖音 SDK 依赖 AVTransport service USN 确认设备投屏能力
    for (final delayMs in const [100, 600]) {
      Future.delayed(Duration(milliseconds: delayMs), () {
        if (_ssdp == null) return;
        void sendAll() {
          send('upnp:rootdevice', '$usnBase::upnp:rootdevice');
          send(usnBase, usnBase);
          send('urn:schemas-upnp-org:device:MediaRenderer:1',
              '$usnBase::urn:schemas-upnp-org:device:MediaRenderer:1');
          send('urn:schemas-upnp-org:service:AVTransport:1',
              '$usnBase::urn:schemas-upnp-org:service:AVTransport:1');
          send('urn:schemas-upnp-org:service:RenderingControl:1',
              '$usnBase::urn:schemas-upnp-org:service:RenderingControl:1');
          send('urn:schemas-upnp-org:service:ConnectionManager:1',
              '$usnBase::urn:schemas-upnp-org:service:ConnectionManager:1');
        }

        if (st == 'ssdp:all') {
          sendAll();
        } else if (st == 'upnp:rootdevice') {
          send(st, '$usnBase::upnp:rootdevice');
        } else if (st == usnBase) {
          send(st, usnBase);
        } else if (st.contains('MediaRenderer') ||
            st.contains('MediaServer') ||
            st.contains('AVTransport') ||
            st.contains('RenderingControl') ||
            st.contains('ConnectionManager')) {
          send(st, '$usnBase::$st');
        }
      });
    }
  }

  void _notifyAlive() {
    if (_ssdp == null) return;
    // 启动时还没有网络（先开程序后连 WiFi/热点）：_ip 会是回环地址，
    // 这时主 socket 发出去的 alive 带的是 http://127.0.0.1/... ，
    // 微信/抖音只认设备名还能列出来，NewBox 这类会校验 LOCATION 的
    // 客户端直接丢弃。宁可这一轮只发按网卡构造的包，也不发错误地址
    final usableIp = !_ip.startsWith('127.') && !_ip.startsWith('169.254.');
    final usnBase = 'uuid:$_uuid';
    // 全部 6 个 USN（含 3 个 service 类型），与 ssdp:all 回复保持一致
    final entries = <List<String>>[
      ['upnp:rootdevice', '$usnBase::upnp:rootdevice'],
      [usnBase, usnBase],
      [
        'urn:schemas-upnp-org:device:MediaRenderer:1',
        '$usnBase::urn:schemas-upnp-org:device:MediaRenderer:1'
      ],
      [
        'urn:schemas-upnp-org:service:AVTransport:1',
        '$usnBase::urn:schemas-upnp-org:service:AVTransport:1'
      ],
      [
        'urn:schemas-upnp-org:service:RenderingControl:1',
        '$usnBase::urn:schemas-upnp-org:service:RenderingControl:1'
      ],
      [
        'urn:schemas-upnp-org:service:ConnectionManager:1',
        '$usnBase::urn:schemas-upnp-org:service:ConnectionManager:1'
      ],
    ];
    for (final e in entries) {
      String build(String location) => 'NOTIFY * HTTP/1.1\r\n'
          'HOST: 239.255.255.250:1900\r\n'
          'CACHE-CONTROL: max-age=1800\r\n'
          'LOCATION: $location\r\n'
          'NT: ${e[0]}\r\n'
          'NTS: ssdp:alive\r\n'
          'SERVER: Omi/1.0 UPnP/1.0\r\n'
          'BOOTID.UPNP.ORG: 1\r\n'
          'CONFIGID.UPNP.ORG: 1\r\n'
          'USN: ${e[1]}\r\n\r\n';
      _multicast(
        build(_location),
        skipDefault: !usableIp,
        // 每张网卡通告自己的 IP，发送端（手机）才能真的连回本机
        pktFor: (ip) => build('http://$ip:$_port/device.xml'),
      );
    }
    // 热点兜底：手机开热点时，安卓/iOS 的网络共享常常把 SSDP 组播过滤
    // 掉——NewBox / SonicePlus 这类「只发 M-SEARCH 主动搜索」的客户端
    // 因此永远搜不到本机，而微信/抖音（乐播 SDK，听 alive + 私有单播）
    // 照样能投。子网广播通常还会转发（DHCP 依赖它），所以每 30 秒
    // 额外往「<子网>.255」和网关「<子网>.1」各发一轮 alive，监听 1900
    // 的客户端有机会被动收到。
    _aliveTick++;
    if (_aliveTick % 6 == 0) _broadcastAlive(entries);
  }

  /// 子网广播 / 网关单播一轮 alive（热点下组播被过滤时的兜底）。
  ///
  /// 只按本机 IP 推 /24 广播地址（家用路由与手机热点都是 /24），
  /// 网关取同段 .1（安卓热点 192.168.43.1、iPhone 172.20.10.1 都符合）。
  /// 客户端不认这些包也没有副作用，最多多几个几十字节的 UDP。
  void _broadcastAlive(List<List<String>> entries) {
    for (final s in _ifaceSocks) {
      final ip = s.address.address;
      final parts = ip.split('.');
      if (parts.length != 4) continue;
      final subnet = '${parts[0]}.${parts[1]}.${parts[2]}';
      try {
        s.broadcastEnabled = true;
      } catch (_) {}
      for (final host in ['$subnet.255', '$subnet.1']) {
        final InternetAddress target;
        try {
          target = InternetAddress(host);
        } catch (_) {
          continue;
        }
        for (final e in entries) {
          final pkt = 'NOTIFY * HTTP/1.1\r\n'
              'HOST: 239.255.255.250:1900\r\n'
              'CACHE-CONTROL: max-age=1800\r\n'
              'LOCATION: http://$ip:$_port/device.xml\r\n'
              'NT: ${e[0]}\r\n'
              'NTS: ssdp:alive\r\n'
              'SERVER: Omi/1.0 UPnP/1.0\r\n'
              'BOOTID.UPNP.ORG: 1\r\n'
              'CONFIGID.UPNP.ORG: 1\r\n'
              'USN: ${e[1]}\r\n\r\n';
          try {
            s.send(pkt.codeUnits, target, 1900);
          } catch (_) {}
        }
      }
    }
    CastLog.write('DLNA alive bcast/gw tick=$_aliveTick');
  }

  String get _location => 'http://$_ip:$_port/device.xml';

  /// 选择与对端 [peer] 同网段的本机 IPv4（同 /24 优先，其次同 /16），
  /// 找不到再退回全局最优 IP（_ip）。网卡列表用启动时缓存的 _ifaces
  String _ipForPeer(String peer) {
    final pp = peer.split('.');
    if (pp.length != 4) return _ip;
    String same16 = '';
    for (final i in _ifaces) {
      for (final a in i.addresses) {
        if (a.isLoopback) continue;
        final ap = a.address.split('.');
        if (ap.length != 4) continue;
        if (ap[0] == pp[0] && ap[1] == pp[1] && ap[2] == pp[2]) {
          return a.address; // 同 /24：最优
        }
        if (ap[0] == pp[0] && ap[1] == pp[1] && same16.isEmpty) {
          same16 = a.address;
        }
      }
    }
    if (same16.isNotEmpty) return same16;
    return _ip;
  }

  // ==================== HTTP 服务 ====================

  Future<void> _handleRequest(HttpRequest req) async {
    try {
      final path = req.uri.path;
      if (req.method == 'GET' || req.method == 'HEAD') {
        if (path == '/device.xml') {
          await _respondXml(req, _deviceXml());
        } else if (path == '/icon.png') {
          await _respondBytes(req, _iconPng, 'image/png');
        } else if (path == '/scpd/AVTransport.xml') {
          await _respondXml(req, _scpdAvTransport);
        } else if (path == '/scpd/RenderingControl.xml') {
          await _respondXml(req, _scpdRenderingControl);
        } else if (path == '/scpd/ConnectionManager.xml') {
          await _respondXml(req, _scpdConnectionManager);
        } else {
          req.response.statusCode = 404;
          await req.response.close();
        }
        return;
      }
      if (req.method == 'SUBSCRIBE' || req.method == 'UNSUBSCRIBE') {
        await _handleGenSub(req, path);
        return;
      }
      if (req.method == 'POST') {
        final body = await utf8.decoder.bind(req).join();
        await _handleSoap(req, body);
        return;
      }
      req.response.statusCode = 405;
      await req.response.close();
    } catch (_) {
      try {
        req.response.statusCode = 500;
        await req.response.close();
      } catch (_) {}
    }
  }

  // ==================== GENA 事件订阅 ====================

  String _sidFor(String path) {
    if (path.contains('AVTransport')) return 'uuid:$_uuid-avt';
    if (path.contains('RenderingControl')) return 'uuid:$_uuid-rc';
    return 'uuid:$_uuid-cm';
  }

  Future<void> _handleGenSub(HttpRequest req, String path) async {
    final h = req.headers;
    final sidHdr = h.value('SID');
    if (req.method == 'UNSUBSCRIBE') {
      final sub = _findSubBySid(sidHdr ?? '');
      if (sub != null) {
        sub.expireTimer.cancel();
        _subs.removeWhere((_, s) => s.sid == sub.sid);
      }
      req.response.statusCode = 200;
      req.response.contentLength = 0;
      await req.response.close();
      return;
    }

    // 续订：带 SID，无 CALLBACK
    if (sidHdr != null && sidHdr.isNotEmpty) {
      final sub = _findSubBySid(sidHdr);
      if (sub == null) {
        req.response.statusCode = 412;
        await req.response.close();
        return;
      }
      _armExpiry(sub, path);
      req.response.headers.set('SID', sub.sid);
      req.response.headers.set('TIMEOUT', 'Second-${_subLifetime.inSeconds}');
      req.response.statusCode = 200;
      req.response.contentLength = 0;
      await req.response.close();
      return;
    }

    // 新订阅：CALLBACK: <url>；NT: upnp:event
    final cbRaw = h.value('CALLBACK') ?? '';
    final m = RegExp(r'<([^>]+)>').firstMatch(cbRaw);
    if (m == null) {
      req.response.statusCode = 412;
      await req.response.close();
      return;
    }
    final callback = m.group(1)!;
    final sid = _sidFor(path);
    final peerHost =
        h.value('X-Forwarded-For') ?? req.connectionInfo?.remoteAddress.address ?? '';
    // 新订阅顶替同路径旧订阅 = 另一台设备接管投屏：
    // 按规范先给原发送端推一条「无媒体 STOPPED」断联信号再丢弃它，
    // 否则原发送端一直显示"投屏中"，点断开也没反应
    final old = _subs[path];
    if (old != null) {
      old.expireTimer.cancel();
      if (path.contains('AVTransport')) {
        unawaited(_notify(old, _avtStoppedEventBody()));
      }
    }
    final sub = _EventSubscription(
        sid: sid, callback: callback, peerHost: peerHost);
    _subs[path] = sub;
    _armExpiry(sub, path);

    req.response.headers.set('SID', sid);
    req.response.headers.set('TIMEOUT', 'Second-${_subLifetime.inSeconds}');
    req.response.headers.set('SERVER', 'Omi/1.0 UPnP/1.0');
    req.response.statusCode = 200;
    req.response.contentLength = 0;
    await req.response.close();

    // UPnP 要求订阅成功后立即推送一次「全量事件」。
    // 抖音等 App 等待该通知确认连接，收不到会在约 10 秒后提示重试。
    Timer(const Duration(milliseconds: 200), () {
      _sendInitialEvent(path);
    });
  }

  void _armExpiry(_EventSubscription sub, String path) {
    sub.expireTimer.cancel();
    sub.expireTimer = Timer(_subLifetime, () {
      if (_subs[path]?.sid == sub.sid) _subs.remove(path);
    });
  }

  _EventSubscription? _findSubBySid(String sid) {
    for (final s in _subs.values) {
      if (s.sid == sid) return s;
    }
    return null;
  }

  /// 订阅后首条全量事件
  void _sendInitialEvent(String path) {
    final sub = _subs[path];
    if (sub == null) return;
    if (path.contains('AVTransport')) {
      _notify(sub, _avtEventBody());
    } else if (path.contains('RenderingControl')) {
      _notify(sub, _rcEventBody());
    } else {
      const sink = 'http-get:*:video/mp4:*,http-get:*:video/x-matroska:*,'
          'http-get:*:video/x-mkv:*,http-get:*:video/avi:*,'
          'http-get:*:video/x-msvideo:*,http-get:*:video/mpeg:*,'
          'http-get:*:video/mp2t:*,http-get:*:video/x-ms-wmv:*,'
          'http-get:*:video/x-flv:*,http-get:*:video/flv:*,'
          'http-get:*:video/webm:*,http-get:*:video/3gpp:*,'
          'http-get:*:video/3gpp2:*,http-get:*:video/quicktime:*,'
          'http-get:*:video/x-m4v:*,http-get:*:application/vnd.apple.mpegurl:*,'
          'http-get:*:application/x-mpegURL:*,http-get:*:video/m3u8:*,'
          'http-get:*:video/hlv:*,http-get:*:video/x-rmvb:*,'
          'http-get:*:video/x-rm:*,http-get:*:video/rmvb:*,'
          'http-get:*:video/rm:*,http-get:*:video/x-ms-asf:*,'
          'http-get:*:video/*:*,http-get:*:audio/*:*,http-get:*:image/*:*';
      _notify(
          sub,
          '<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">'
          '<e:property><SourceProtocolInfo></SourceProtocolInfo></e:property>'
          '<e:property><SinkProtocolInfo>$sink</SinkProtocolInfo></e:property>'
          '<e:property><CurrentConnectionIDs></CurrentConnectionIDs>'
          '</e:property></e:propertyset>');
    }
  }

  /// AVTransport 状态变化事件（播放/暂停/停止/切地址后调用）
  void _fireAvtChange() {
    _lastPushedState = null;
    final sub = _subs['/event/AVTransport'];
    if (sub != null) _notify(sub, _avtEventBody());
  }

  /// 无媒体的 STOPPED LastChange 事件体（Track 0、URI/时长/位置全空）。
  /// 按 UPnP 规范这是「会话结束」的明确信号，发送端收到后应退出投屏 UI：
  /// - 本机投屏被新设备接管时，用它通知原发送端断开
  /// - SetAVTransportURI 换地址时，先给旧会话补一条 STOPPED 再上新片
  String _avtStoppedEventBody() {
    const inner = '<InstanceID val="0">'
        '<TransportState val="STOPPED"/>'
        '<TransportStatus val="OK"/>'
        '<CurrentTrack val="0"/>'
        '<AVTransportURI val=""/>'
        '<AVTransportURIMetaData val=""/>'
        '<CurrentTrackURI val=""/>'
        '<CurrentTrackMetaData val=""/>'
        '<CurrentTrackDuration val=""/>'
        '<RelativeTimePosition val=""/>'
        '<AbsoluteTimePosition val=""/>'
        '</InstanceID>';
    final lastChange = _xmlEscape(
        '<Event xmlns="urn:schemas-upnp-org:metadata-1-0/AVT/">$inner</Event>');
    return '<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">'
        '<e:property><LastChange>$lastChange</LastChange></e:property>'
        '</e:propertyset>';
  }

  /// RenderingControl 状态变化事件（音量/静音改变后调用）
  void _fireRcChange() {
    final sub = _subs['/event/RenderingControl'];
    if (sub != null) _notify(sub, _rcEventBody());
  }

  String _avtEventBody() {
    final hooks = _hooks;
    final hasMedia = _currentUri != null && _currentUri!.isNotEmpty;
    final state = _exposedState;
    final pos = hooks == null ? '0:00:00' : _fmtTime(hooks.position());
    final dur = hooks != null && _isUsableDuration(hooks.duration())
        ? _fmtTime(hooks.duration())
        : '';
    final uri = _xmlEscape(_currentUri ?? '');
    final meta = _xmlEscape(_currentMetaData);
    // 无媒体时 CurrentTrack=0（DLNA 规范：Track 0 表示无加载的媒体）
    final track = hasMedia ? '1' : '0';
    final inner = '<InstanceID val="0">'
        '<TransportState val="$state"/>'
        '<TransportStatus val="OK"/>'
        '<CurrentTrack val="$track"/>'
        '<AVTransportURI val="$uri"/>'
        '<AVTransportURIMetaData val="$meta"/>'
        '<CurrentTrackURI val="$uri"/>'
        '<CurrentTrackMetaData val="$meta"/>'
        '<CurrentTrackDuration val="$dur"/>'
        '<RelativeTimePosition val="$pos"/>'
        '<AbsoluteTimePosition val="$pos"/>'
        '</InstanceID>';
    final lastChange = _xmlEscape(
        '<Event xmlns="urn:schemas-upnp-org:metadata-1-0/AVT/">$inner</Event>');
    return '<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">'
        '<e:property><LastChange>$lastChange</LastChange></e:property>'
        '</e:propertyset>';
  }

  String _rcEventBody() {
    final hooks = _hooks;
    final vol = ((hooks?.volume() ?? 0.8) * 100).round().clamp(0, 100);
    final mute = (hooks?.muted() ?? false) ? '1' : '0';
    final inner = '<InstanceID val="0">'
        '<Volume channel="Master" val="$vol"/>'
        '<Mute channel="Master" val="$mute"/>'
        '</InstanceID>';
    final lastChange = _xmlEscape(
        '<Event xmlns="urn:schemas-upnp-org:metadata-1-0/RCS/">$inner</Event>');
    // 两种标准形式都带上：
    // - LastChange（BubbleUPnP 等通用控制点使用）
    // - 直接 Volume/Mute 属性（部分发送端只解析独立属性）
    return '<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">'
        '<e:property><LastChange>$lastChange</LastChange></e:property>'
        '<e:property><Volume channel="Master">$vol</Volume></e:property>'
        '<e:property><Mute channel="Master">$mute</Mute></e:property>'
        '</e:propertyset>';
  }

  /// 向控制点回调地址发送 GENA NOTIFY（失败静默，不影响播放）。
  /// 每个订阅串行排队，保证 SEQ 严格递增、不被网络延迟乱序，
  /// 否则严格的发送端收到 SEQ 回退会丢弃事件并提示重试。
  Future<void> _notify(_EventSubscription sub, String body) async {
    final seq = sub.seq++;
    final data = utf8.encode(body);
    final prev = sub.sending;
    final completer = Completer<void>();
    sub.sending = completer.future;
    // 等上一条发完（或失败）再发本条
    prev.whenComplete(() => completer.complete());
    await prev;
    // 回调地址不可达（如多网卡/企业 WiFi 隔离）退避期间丢弃事件
    final cd = sub.cooldownUntil;
    if (cd != null && DateTime.now().isBefore(cd)) return;

    Future<int> sendTo(Uri uri) async {
      HttpClient? client;
      try {
        client = HttpClient();
        // openUrl 内部建连，黑洞地址会挂 21 秒才抛 errno 121，强制 3 秒超时
        final request = await client
            .openUrl('NOTIFY', uri)
            .timeout(const Duration(seconds: 3));
        request.headers
            .set(HttpHeaders.contentTypeHeader, 'text/xml; charset="utf-8"');
        request.headers.set('NT', 'upnp:event');
        request.headers.set('NTS', 'upnp:propchange');
        request.headers.set('SID', sub.sid);
        request.headers.set('SEQ', '$seq');
        request.contentLength = data.length;
        request.add(data);
        final resp = await request.close().timeout(const Duration(seconds: 3));
        final sc = resp.statusCode;
        resp.drain<void>();
        return sc;
      } finally {
        client?.close(force: true);
      }
    }

    try {
      final uri = Uri.parse(sub.callback);
      int sc;
      try {
        sc = await sendTo(uri);
      } catch (e) {
        // CALLBACK 地址不可达（多网卡时手机给的地址可能不在可达网段）：
        // 用订阅来源 IP 替换 host 兜底一次
        if (sub.peerHost.isNotEmpty && sub.peerHost != uri.host) {
          final alt = uri.replace(host: sub.peerHost);
          sc = await sendTo(alt);
          // 记住可达地址，后续事件直接用
          sub.callback = alt.toString();
        } else {
          rethrow;
        }
      }
      // 发送成功：清除退避
      sub.failStreak = 0;
      sub.cooldownUntil = null;
      // 412 Precondition Failed：SID 无效，控制点要求重新订阅
      if (sc == 412) {
        _subs.removeWhere((_, s) => s.sid == sub.sid);
      }
    } catch (e) {
      // 指数退避：4s、8s、16s、30s、30s…
      const waits = [4, 8, 16, 30];
      sub.failStreak++;
      final waitSec = waits[(sub.failStreak - 1).clamp(0, waits.length - 1)];
      sub.cooldownUntil =
          DateTime.now().add(Duration(seconds: waitSec));
    }
  }

  // ==================== SOAP 控制 ====================

  Future<void> _handleSoap(HttpRequest req, String body) async {
    final hooks = _hooks;
    if (hooks == null) {
      req.response.statusCode = 503;
      await req.response.close();
      return;
    }
    final soapAction = (req.headers.value('SOAPACTION') ?? '')
        .replaceAll('"', '')
        .trim();
    final hashIdx = soapAction.indexOf('#');
    final service = hashIdx >= 0 ? soapAction.substring(0, hashIdx) : '';
    final action =
        hashIdx >= 0 ? soapAction.substring(hashIdx + 1).trim() : '';

    if (service.contains('AVTransport')) {
      switch (action) {
        case 'SetAVTransportURI':
          final newUri = _extract(body, 'CurrentURI');
          // 换片/被新投屏顶替：旧地址仍在播放时，先给订阅者推一条
          // 「无媒体 STOPPED」表示旧会话结束，再上新规——按 UPnP
          // 规范交互，发送端能清楚看到旧片断开而不是凭空换内容
          if (_currentUri != null &&
              _currentUri!.isNotEmpty &&
              newUri != _currentUri) {
            final sub = _subs['/event/AVTransport'];
            if (sub != null) {
              _lastPushedState = 'STOPPED';
              unawaited(_notify(sub, _avtStoppedEventBody()));
              // 异机接管（新手机顶掉旧手机）：旧订阅随旧会话一并终止，
              // 否则旧手机会继续收到新会话的 PLAYING 事件，以为还在投屏
              final peer = req.connectionInfo?.remoteAddress.address ?? '';
              if (peer.isNotEmpty &&
                  sub.peerHost.isNotEmpty &&
                  peer != sub.peerHost) {
                sub.expireTimer.cancel();
                _subs.removeWhere((_, s) => s.sid == sub.sid);
              }
            }
          }
          _currentUri = newUri;
          _currentTitle = _extractCastTitle(body);
          _currentMetaData = _extract(body, 'CurrentURIMetaData');
          CastLog.write('DLNA SetURI title="$_currentTitle" '
              'uri=${_currentUri?.length ?? 0}ch '
              'ua=${req.headers.value(HttpHeaders.userAgentHeader) ?? ''}');
          // 命令驱动状态：Macast 同款，SetURI 后先报 PAUSED 等 Play
          _cmdState = 'PAUSED_PLAYBACK';
          // 新地址：重置进度推送缓存
          _lastPushedState = null;
          _lastPushedPosSec = -1;
          if (_currentUri != null && _currentUri!.isNotEmpty) {
            hooks.onPlay(_currentUri!, _currentTitle);
          }
          await _soapResponse(req, service, action, '');
          // 立即推送一次状态事件：抖音等发送端等待首条事件确认连接
          _fireAvtChange();
          // 高频监视起播：状态一变成 PLAYING 立即推送（初始化通常需
          // 2~3 秒），让发送端在超时窗口内确认投屏成功、启用清晰度选择
          _startReadyWatch();
          return;
        case 'Play':
          // 无媒体（已 Stop/未投屏）：返回 UPnP 701 且不触发本地播放。
          // 微信视频号等轮询型 DMC 不解析 GENA 事件，靠控制指令的
          // 错误返回值感知会话已结束；顺带修正无媒体时 Play 误触发
          // 本地恢复播放的问题
          if (_currentUri == null || _currentUri!.isEmpty) {
            await _soapFault(req, service, 701, 'Transition not available');
            return;
          }
          _cmdState = 'PLAYING'; // 立即上报，不等播放器 init（Macast 同款）
          hooks.onResume();
          await _soapResponse(req, service, action, '');
          _startReadyWatch();
          return;
        case 'Pause':
          if (_currentUri == null || _currentUri!.isEmpty) {
            await _soapFault(req, service, 701, 'Transition not available');
            return;
          }
          _cmdState = 'PAUSED_PLAYBACK';
          hooks.onPause();
          await _soapResponse(req, service, action, '');
          _fireAvtChange();
          return;
        case 'Stop':
          // 发送端主动停止：立即清空当前媒体，让 GetMediaInfo 返回空，
          // 发送端轮询即可知道投屏已结束（不依赖 GENA 通知）
          _currentUri = null;
          _currentTitle = '';
          _cmdState = null;
          hooks.onStop();
          await _soapResponse(req, service, action, '');
          _fireAvtChange();
          return;
        case 'Seek':
          if (_currentUri == null || _currentUri!.isEmpty) {
            await _soapFault(req, service, 701, 'Transition not available');
            return;
          }
          final target = _extract(body, 'Target');
          final d = _parseTime(target);
          CastLog.write('DLNA Seek target="$target" parsed=$d');
          if (d != null) hooks.onSeek(d);
          await _soapResponse(req, service, action, '');
          _fireAvtChange();
          return;
        case 'GetTransportInfo':
          await _soapResponse(req, service, action,
              '<CurrentTransportState>$_exposedState</CurrentTransportState>'
              '<CurrentTransportStatus>OK</CurrentTransportStatus>'
              '<CurrentSpeed>1</CurrentSpeed>');
          return;
        case 'GetPositionInfo':
          final hasMedia =
              _currentUri != null && _currentUri!.isNotEmpty;
          final uri = _xmlEscape(_currentUri ?? '');
          if (!hasMedia) {
            // 无媒体：Track=0、URI/时长/元数据空，位置归零（比空串更好
            // 解析），轮询型投送端据此结束投屏 UI
            await _soapResponse(req, service, action,
                '<Track>0</Track>'
                '<TrackDuration></TrackDuration>'
                '<TrackMetaData></TrackMetaData>'
                '<TrackURI></TrackURI>'
                '<RelTime>0:00:00</RelTime>'
                '<AbsTime>0:00:00</AbsTime>'
                '<RelCount>2147483647</RelCount>'
                '<AbsCount>2147483647</AbsCount>');
            return;
          }
          final pos = _fmtTime(hooks.position());
          // 直播流/时长未知时按规范返回空串，不能返回 0:00:00，
          // 否则部分发送端会把进度算成 100% 或判定异常
          final dur = _isUsableDuration(hooks.duration())
              ? _fmtTime(hooks.duration())
              : '';
          // 返回 metadata：乐播/抖音等 SDK 用它确认投屏内容、
          // 显示标题，缺失会被判为投屏异常
          final meta = _xmlEscape(_currentMetaData);
          await _soapResponse(req, service, action,
              '<Track>1</Track>'
              '<TrackDuration>$dur</TrackDuration>'
              '<TrackMetaData>$meta</TrackMetaData>'
              '<TrackURI>$uri</TrackURI>'
              '<RelTime>$pos</RelTime>'
              '<AbsTime>$pos</AbsTime>'
              '<RelCount>2147483647</RelCount>'
              '<AbsCount>2147483647</AbsCount>');
          return;
        case 'GetMediaInfo':
          final uri = _xmlEscape(_currentUri ?? '');
          final hasMedia =
              _currentUri != null && _currentUri!.isNotEmpty;
          if (!hasMedia) {
            await _soapResponse(req, service, action,
                '<NrTracks>0</NrTracks>'
                '<MediaDuration></MediaDuration>'
                '<CurrentURI></CurrentURI>'
                '<CurrentURIMetaData></CurrentURIMetaData>'
                '<NextURI></NextURI>'
                '<NextURIMetaData></NextURIMetaData>'
                '<PlayMedium>NONE</PlayMedium>'
                '<RecordMedium>NOT_IMPLEMENTED</RecordMedium>'
                '<WriteStatus>NOT_IMPLEMENTED</WriteStatus>');
            return;
          }
          final dur = _isUsableDuration(hooks.duration())
              ? _fmtTime(hooks.duration())
              : '';
          final meta = _xmlEscape(_currentMetaData);
          await _soapResponse(req, service, action,
              '<NrTracks>1</NrTracks>'
              '<MediaDuration>$dur</MediaDuration>'
              '<CurrentURI>$uri</CurrentURI>'
              '<CurrentURIMetaData>$meta</CurrentURIMetaData>'
              '<NextURI></NextURI>'
              '<NextURIMetaData></NextURIMetaData>'
              '<PlayMedium>NETWORK</PlayMedium>'
              '<RecordMedium>NOT_IMPLEMENTED</RecordMedium>'
              '<WriteStatus>NOT_IMPLEMENTED</WriteStatus>');
          return;
        case 'GetCurrentTransportActions':
          // 无媒体时只报 Play；有媒体时直播流不可 Seek；点播支持完整操作
          if (_currentUri == null || _currentUri!.isEmpty) {
            await _soapResponse(req, service, action,
                '<Actions>Play</Actions>');
            return;
          }
          final canSeek = _isUsableDuration(hooks.duration());
          final actions = canSeek
              ? 'Play,Pause,Stop,Seek,X_DLNA_SeekTime'
              : 'Play,Pause,Stop';
          await _soapResponse(req, service, action,
              '<Actions>$actions</Actions>');
          return;
        case 'Next':
        case 'Previous':
        case 'SetPlayMode':
        case 'SetNextAVTransportURI':
          // 单轨渲染器：接受请求但不做实际动作
          await _soapResponse(req, service, action, '');
          return;
        case 'GetDeviceCapabilities':
          // 乐播/抖音等 SDK 用它确认设备支持的媒体类型
          await _soapResponse(req, service, action,
              '<PlayMedia>NETWORK,NONE</PlayMedia>'
              '<RecMedia>NOT_IMPLEMENTED</RecMedia>'
              '<RecQualityModes>NOT_IMPLEMENTED</RecQualityModes>');
          return;
        case 'GetTransportSettings':
          await _soapResponse(req, service, action,
              '<PlayMode>NORMAL</PlayMode>'
              '<RecQualityMode>NOT_IMPLEMENTED</RecQualityMode>');
          return;
        default:
          await _soapResponse(req, service, action, '');
          return;
      }
    }

    if (service.contains('RenderingControl')) {
      switch (action) {
        case 'SetVolume': {
          final v = int.tryParse(_extract(body, 'DesiredVolume')) ?? -1;
          if (v >= 0 && v <= 100) {
            hooks.onSetVolume(v / 100.0);
            // 音量从 0 调起时自动解除静音（标准渲染器行为）
            if (v > 0 && hooks.muted()) hooks.onSetMute(false);
            _fireRcChange();
          }
          await _soapResponse(req, service, action, '');
          return;
        }
        case 'GetVolume': {
          // 主通道或全通道（部分发送端传空串）都返回当前音量
          final vol = (hooks.volume().clamp(0.0, 1.0) * 100).round();
          await _soapResponse(req, service, action,
              '<CurrentVolume>$vol</CurrentVolume>');
          return;
        }
        case 'SetMute': {
          final raw = _extract(body, 'DesiredMute').toLowerCase();
          final mute = raw == '1' || raw == 'true';
          hooks.onSetMute(mute);
          _fireRcChange();
          await _soapResponse(req, service, action, '');
          return;
        }
        case 'GetMute': {
          final m = hooks.muted() ? '1' : '0';
          await _soapResponse(req, service, action, '<CurrentMute>$m</CurrentMute>');
          return;
        }
        default:
          await _soapResponse(req, service, action, '');
          return;
      }
    }

    if (service.contains('ConnectionManager')) {
      switch (action) {
        case 'GetProtocolInfo':
          // 我们是接收端（Sink），Source 留空；Sink 声明支持的协议。
          // 乐播/抖音据此判断能否投屏。对齐 Macast 的列表：覆盖面广，
          // 包含 HLS/FLV/RMVB/WMV 等常见格式，让发送端不再因格式疑虑判失败
          await _soapResponse(req, service, action,
              '<Source></Source>'
              '<Sink>http-get:*:video/mp4:*,http-get:*:video/x-matroska:*,http-get:*:video/x-mkv:*,http-get:*:video/avi:*,http-get:*:video/x-msvideo:*,http-get:*:video/mpeg:*,http-get:*:video/mp2t:*,http-get:*:video/x-ms-wmv:*,http-get:*:video/x-flv:*,http-get:*:video/flv:*,http-get:*:video/webm:*,http-get:*:video/3gpp:*,http-get:*:video/3gpp2:*,http-get:*:video/quicktime:*,http-get:*:video/x-m4v:*,http-get:*:application/vnd.apple.mpegurl:*,http-get:*:application/x-mpegURL:*,http-get:*:video/m3u8:*,http-get:*:video/hlv:*,http-get:*:video/x-rmvb:*,http-get:*:video/x-rm:*,http-get:*:video/rmvb:*,http-get:*:video/rm:*,http-get:*:video/x-ms-asf:*,http-get:*:video/*:*,http-get:*:audio/*:*,http-get:*:image/*:*</Sink>');
          return;
        case 'GetCurrentConnectionIDs':
          await _soapResponse(req, service, action,
              '<ConnectionIDs>0</ConnectionIDs>');
          return;
        case 'GetCurrentConnectionInfo':
          // 部分发送端（微信等）建链时会查询连接信息，缺失会导致其放弃投屏。
          // 返回一个处于 Input/OK 状态的连接（RcsID/AVTransportID=0）。
          await _soapResponse(req, service, action,
              '<RcsID>0</RcsID>'
              '<AVTransportID>0</AVTransportID>'
              '<ProtocolInfo></ProtocolInfo>'
              '<PeerConnectionManager></PeerConnectionManager>'
              '<PeerConnectionID>-1</PeerConnectionID>'
              '<Direction>Input</Direction>'
              '<Status>OK</Status>');
          return;
        default:
          await _soapResponse(req, service, action, '');
          return;
      }
    }

    req.response.statusCode = 404;
    await req.response.close();
  }

  // ==================== XML/SOAP 工具 ====================

  String _extract(String body, String tag) {
    final m = RegExp('<$tag(?:\\s[^>]*)?>([\\s\\S]*?)</$tag>',
            caseSensitive: false)
        .firstMatch(body);
    return m == null ? '' : _xmlUnescape(m.group(1)!.trim());
  }

  String _extractCastTitle(String body) {
    final meta = _extract(body, 'CurrentURIMetaData');
    if (meta.isEmpty) return '';
    final m =
        RegExp('<dc:title>([\\s\\S]*?)</dc:title>', caseSensitive: false)
            .firstMatch(meta);
    if (m == null) return '';
    final t = _xmlUnescape(m.group(1)!.trim());
    // dc:title 内容本身可能仍带 CDATA/转义，去掉 CDATA 包裹
    return t.replaceAll(RegExp(r'<!\[CDATA\[|\]\]>'), '').trim();
  }

  Duration? _parseTime(String s) {
    final str = s.trim();
    final m = RegExp(r'^(?:(\d+):)?(\d{1,2}):(\d{1,2})$').firstMatch(str);
    if (m != null) {
      final h = int.tryParse(m.group(1) ?? '0') ?? 0;
      final min = int.tryParse(m.group(2) ?? '') ?? 0;
      final sec = int.tryParse(m.group(3) ?? '') ?? 0;
      return Duration(hours: h, minutes: min, seconds: sec);
    }
    final sec = int.tryParse(str);
    if (sec != null) return Duration(seconds: sec);
    return null;
  }

  /// 时长是否可用：video_player/fvp 对直播流返回 2^63-1 微秒的哨兵值
  /// （约 9223372036854 秒）。不识别的话 DLNA 会输出 "2562047:47:16"
  /// 这类非法时长，抖音等发送端解析失败后会反复 Stop+SetURI 重试（闪联）。
  bool _isUsableDuration(Duration d) => d > Duration.zero && d.inDays < 365;

  String _fmtTime(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  String _xmlUnescape(String s) {
    return s
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .replaceAll('&amp;', '&');
  }

  String _xmlEscape(String s) {
    return s
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;');
  }

  Future<void> _soapResponse(
      HttpRequest req, String service, String action, String argsXml) async {
    // UPnP SOAP 响应元素名必须是 ActionNameResponse，
    // 漏掉 Response 后缀会导致抖音等发送端解析失败、判定连接错误。
    final respAction = '${action}Response';
    final body = '<?xml version="1.0" encoding="utf-8"?>'
        '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
        '<s:Body><u:$respAction xmlns:u="$service">$argsXml</u:$respAction></s:Body>'
        '</s:Envelope>';
    await _respondXml(req, body);
  }

  /// UPnP SOAP Fault（HTTP 500 + s:Fault）：无媒体时的 Play/Pause/Seek
  /// 等控制指令返回它，轮询型发送端（微信视频号不靠 GENA 事件）据此
  /// 感知投屏会话已结束
  Future<void> _soapFault(
      HttpRequest req, String service, int code, String desc) async {
    final body = '<?xml version="1.0" encoding="utf-8"?>'
        '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
        '<s:Body><s:Fault>'
        '<faultcode>s:Client</faultcode>'
        '<faultstring>UPnPError</faultstring>'
        '<detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0">'
        '<errorCode>$code</errorCode>'
        '<errorDescription>$desc</errorDescription>'
        '</UPnPError></detail>'
        '</s:Fault></s:Body></s:Envelope>';
    req.response.statusCode = HttpStatus.internalServerError;
    await _respondXml(req, body);
  }

  Future<void> _respondXml(HttpRequest req, String xml) async {
    final data = utf8.encode(xml);
    req.response.headers
        .set(HttpHeaders.contentTypeHeader, 'text/xml; charset="utf-8"');
    // UPnP 设备惯例：所有 HTTP 响应带 SERVER 头
    req.response.headers.set('SERVER', 'Omi/1.0 UPnP/1.0');
    req.response.contentLength = data.length;
    req.response.add(data);
    await req.response.close();
  }

  Future<void> _respondBytes(
      HttpRequest req, List<int> data, String mime) async {
    req.response.headers.set(HttpHeaders.contentTypeHeader, mime);
    req.response.headers.set('SERVER', 'Omi/1.0 UPnP/1.0');
    req.response.contentLength = data.length;
    req.response.add(data);
    await req.response.close();
  }

  // ==================== 描述文件 ====================

  /// device.xml 中 iconList 引用的 48x48 图标
  static final List<int> _iconPng = base64Decode(_iconPngB64);
  static const String _iconPngB64 =
      'iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAAXNSR0IArs4c6QAAAARnQU1BAACxjwv8YQUAAAAJcEhZcwAADsMAAA7DAcdvqGQAAAQNSURBVGhD7ZjfS1RBFMf7OyzNMrUfumlpbRlaEbURJGGBUIktvYhZYigG/YCCkOjB6sGHihDBQiTqRSmQIHwRoQgfCoIFH3oqgnwSejjt93pnPc6eO3fu3ZVLcAc+sHvvzJn5zpw5c+ZuKClJ0P9MLCBqYgFREwuImlhA1BRVwKbyJqpuHqDa0yPUcGmG9nfN52i8POs833HsHm2uTontw1CwAAx6V+oBHbj2jQ7fJWua+n/Q7rNjBYsJLQADT5x5Ts03l8QBBmHP+TehhYQSUJnsokODP8XBYCUgrKqplyoa0muAC8GVpHYtd5Zp+5FbYn8mAgvA4PTOMWh0jlWR2khAIPaGbmtvxzRtLG0U20gEEgCf5Z3BfbAaUl1bttZdoIN9mTV2sUpSXQlrAVh+3knyyhcq23ZUrBsUrBz2AbeP/1JdHSsBmCVl+ONX8i1TUzM0N/fJ/UdUV5cvdHz8tft29b3ungi5ejsdXwHwRx4iP3z+7XbrXSCgp+eG+4+c37pdVSCUP+crARf1W2VfAYjxyiAiBTeYSrW7wyDnN55V1ayEQ8yqKpht1UZvp4vDhPE94edKvgK4MYjh7yQBJ9Mj1PUkQ8kTvc5KqFJZmcy1Gxp67D6V3QshV/WJSTNFN6MA7vtYTj28eQkYnCCHR5Pf3bdEbW3pXLtMZtF5prsPB0FC9W06H4wC+KaSltJPwO3VfUrPXkw677lrSXtDwV3XFFaNApCQKSM4ePT3fgLAfMatkC2t3WPUN3Df/bfWrXTKd7bm+kbeJNUBRgE8+sCd9Pc2AkZn3QrZ8nCaaGHxr/P75au3efY4cFfVN5DqAKMAnu9IyZaNAO5G7xbcH9ny9P0fqmk8l2eT49c/MArgEQhLqr+3EQC4G6myr+Vinj0d1Tfwyo+MAnjmKOU8tgK4G6Ho54IEzhvVN1ZCqgOMAurbJ3JGkAvp720FDIz+cmutlM7Oq3m2dHCzU30jpEp1gFEAIo8yYooEHC7g+ugSHe8YptIy+/RYwSOgNHkKowD4Hb9x2aTOENA/vuyEzPIK+/sBB+6DE1j1a7qtGQUAfgfApvbaTIr65nQuHwoLn32T+wBfAZgNvgo4naV6xYL7PpDOH46vAIC8nBu1ydPDgCSOuw6CiFSPYyUA6JfxYovATPOVRtCwuWNbC4Ax/dsPErwgF3kv9JsYBm/7mcVaAMB+gHHeGQ4ZhLmgQhAMkHHq9rAKW2rNKQYnkACAgfJrHwefSWpODXvOHiYArocoI31XgpuijtTWi8ACFDgT9NmTQBjkG1MCYsLuqdACFF4fqGzABGDgfmeLiYIFKLD0uPrhy5q+2fmA4SbwfSm7DUPRBHiB2F7IDPux7gLWm1hA1MQCoiYWEC0J+gfTHkI1puDBvgAAAABJRU5ErkJggg==';

  static const String _scpdAvTransport =
      '''<?xml version="1.0" encoding="utf-8"?>
<scpd xmlns="urn:schemas-upnp-org:service-1-0">
<specVersion><major>1</major><minor>0</minor></specVersion>
<actionList>
<action>
<name>SetAVTransportURI</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
<argument><name>CurrentURI</name><direction>in</direction><relatedStateVariable>AVTransportURI</relatedStateVariable></argument>
<argument><name>CurrentURIMetaData</name><direction>in</direction><relatedStateVariable>AVTransportURIMetaData</relatedStateVariable></argument>
</argumentList>
</action>
<action>
<name>Play</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
<argument><name>Speed</name><direction>in</direction><relatedStateVariable>TransportPlaySpeed</relatedStateVariable></argument>
</argumentList>
</action>
<action>
<name>Pause</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
</argumentList>
</action>
<action>
<name>Stop</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
</argumentList>
</action>
<action>
<name>Seek</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
<argument><name>Unit</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_SeekMode</relatedStateVariable></argument>
<argument><name>Target</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_SeekTarget</relatedStateVariable></argument>
</argumentList>
</action>
<action>
<name>GetTransportInfo</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
<argument><name>CurrentTransportState</name><direction>out</direction><relatedStateVariable>TransportState</relatedStateVariable></argument>
<argument><name>CurrentTransportStatus</name><direction>out</direction><relatedStateVariable>TransportStatus</relatedStateVariable></argument>
<argument><name>CurrentSpeed</name><direction>out</direction><relatedStateVariable>TransportPlaySpeed</relatedStateVariable></argument>
</argumentList>
</action>
<action>
<name>GetPositionInfo</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
<argument><name>Track</name><direction>out</direction><relatedStateVariable>CurrentTrack</relatedStateVariable></argument>
<argument><name>TrackDuration</name><direction>out</direction><relatedStateVariable>CurrentTrackDuration</relatedStateVariable></argument>
<argument><name>TrackMetaData</name><direction>out</direction><relatedStateVariable>CurrentTrackMetaData</relatedStateVariable></argument>
<argument><name>TrackURI</name><direction>out</direction><relatedStateVariable>CurrentTrackURI</relatedStateVariable></argument>
<argument><name>RelTime</name><direction>out</direction><relatedStateVariable>RelativeTimePosition</relatedStateVariable></argument>
<argument><name>AbsTime</name><direction>out</direction><relatedStateVariable>AbsoluteTimePosition</relatedStateVariable></argument>
<argument><name>RelCount</name><direction>out</direction><relatedStateVariable>RelativeCounterPosition</relatedStateVariable></argument>
<argument><name>AbsCount</name><direction>out</direction><relatedStateVariable>AbsoluteCounterPosition</relatedStateVariable></argument>
</argumentList>
</action>
<action>
<name>GetMediaInfo</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
<argument><name>NrTracks</name><direction>out</direction><relatedStateVariable>NumberOfTracks</relatedStateVariable></argument>
<argument><name>MediaDuration</name><direction>out</direction><relatedStateVariable>CurrentMediaDuration</relatedStateVariable></argument>
<argument><name>CurrentURI</name><direction>out</direction><relatedStateVariable>AVTransportURI</relatedStateVariable></argument>
<argument><name>CurrentURIMetaData</name><direction>out</direction><relatedStateVariable>AVTransportURIMetaData</relatedStateVariable></argument>
<argument><name>NextURI</name><direction>out</direction><relatedStateVariable>NextAVTransportURI</relatedStateVariable></argument>
<argument><name>NextURIMetaData</name><direction>out</direction><relatedStateVariable>NextAVTransportURIMetaData</relatedStateVariable></argument>
<argument><name>PlayMedium</name><direction>out</direction><relatedStateVariable>PlaybackStorageMedium</relatedStateVariable></argument>
<argument><name>RecordMedium</name><direction>out</direction><relatedStateVariable>RecordStorageMedium</relatedStateVariable></argument>
<argument><name>WriteStatus</name><direction>out</direction><relatedStateVariable>RecordMediumWriteStatus</relatedStateVariable></argument>
</argumentList>
</action>
<action>
<name>GetCurrentTransportActions</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
<argument><name>Actions</name><direction>out</direction><relatedStateVariable>CurrentTransportActions</relatedStateVariable></argument>
</argumentList>
</action>
<action>
<name>GetDeviceCapabilities</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
<argument><name>PlayMedia</name><direction>out</direction><relatedStateVariable>PossiblePlaybackStorageMedia</relatedStateVariable></argument>
<argument><name>RecMedia</name><direction>out</direction><relatedStateVariable>PossibleRecordStorageMedia</relatedStateVariable></argument>
<argument><name>RecQualityModes</name><direction>out</direction><relatedStateVariable>PossibleRecordQualityModes</relatedStateVariable></argument>
</argumentList>
</action>
<action>
<name>GetTransportSettings</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
<argument><name>PlayMode</name><direction>out</direction><relatedStateVariable>CurrentPlayMode</relatedStateVariable></argument>
<argument><name>RecQualityMode</name><direction>out</direction><relatedStateVariable>CurrentRecordQualityMode</relatedStateVariable></argument>
</argumentList>
</action>
<action>
<name>Next</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
</argumentList>
</action>
<action>
<name>Previous</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
</argumentList>
</action>
</actionList>
<serviceStateTable>
<stateVariable sendEvents="no"><name>TransportState</name><dataType>string</dataType><allowedValueList><allowedValue>STOPPED</allowedValue><allowedValue>PLAYING</allowedValue><allowedValue>PAUSED_PLAYBACK</allowedValue><allowedValue>TRANSITIONING</allowedValue><allowedValue>NO_MEDIA_PRESENT</allowedValue></allowedValueList></stateVariable>
<stateVariable sendEvents="no"><name>TransportStatus</name><dataType>string</dataType><allowedValueList><allowedValue>OK</allowedValue><allowedValue>ERROR_OCCURRED</allowedValue></allowedValueList></stateVariable>
<stateVariable sendEvents="no"><name>TransportPlaySpeed</name><dataType>string</dataType><allowedValueList><allowedValue>1</allowedValue></allowedValueList></stateVariable>
<stateVariable sendEvents="no"><name>PlaybackStorageMedium</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>RecordStorageMedium</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>RecordMediumWriteStatus</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>CurrentTrack</name><dataType>ui4</dataType></stateVariable>
<stateVariable sendEvents="no"><name>NumberOfTracks</name><dataType>ui4</dataType></stateVariable>
<stateVariable sendEvents="no"><name>CurrentTrackDuration</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>CurrentMediaDuration</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>CurrentTrackMetaData</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>CurrentTrackURI</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>AVTransportURI</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>AVTransportURIMetaData</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>NextAVTransportURI</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>NextAVTransportURIMetaData</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>RelativeTimePosition</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>AbsoluteTimePosition</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>RelativeCounterPosition</name><dataType>i4</dataType></stateVariable>
<stateVariable sendEvents="no"><name>AbsoluteCounterPosition</name><dataType>i4</dataType></stateVariable>
<stateVariable sendEvents="no"><name>CurrentTransportActions</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="yes"><name>LastChange</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>CurrentPlayMode</name><dataType>string</dataType><allowedValueList><allowedValue>NORMAL</allowedValue></allowedValueList><defaultValue>NORMAL</defaultValue></stateVariable>
<stateVariable sendEvents="no"><name>CurrentRecordQualityMode</name><dataType>string</dataType><allowedValueList><allowedValue>NOT_IMPLEMENTED</allowedValue></allowedValueList><defaultValue>NOT_IMPLEMENTED</defaultValue></stateVariable>
<stateVariable sendEvents="no"><name>PossiblePlaybackStorageMedia</name><dataType>string</dataType><allowedValueList><allowedValue>NETWORK</allowedValue><allowedValue>NONE</allowedValue></allowedValueList><defaultValue>NETWORK</defaultValue></stateVariable>
<stateVariable sendEvents="no"><name>PossibleRecordStorageMedia</name><dataType>string</dataType><allowedValueList><allowedValue>NOT_IMPLEMENTED</allowedValue></allowedValueList><defaultValue>NOT_IMPLEMENTED</defaultValue></stateVariable>
<stateVariable sendEvents="no"><name>PossibleRecordQualityModes</name><dataType>string</dataType><allowedValueList><allowedValue>NOT_IMPLEMENTED</allowedValue></allowedValueList><defaultValue>NOT_IMPLEMENTED</defaultValue></stateVariable>
<stateVariable sendEvents="no"><name>A_ARG_TYPE_SeekMode</name><dataType>string</dataType><allowedValueList><allowedValue>REL_TIME</allowedValue><allowedValue>TRACK_NR</allowedValue></allowedValueList></stateVariable>
<stateVariable sendEvents="no"><name>A_ARG_TYPE_SeekTarget</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>A_ARG_TYPE_InstanceID</name><dataType>ui4</dataType></stateVariable>
</serviceStateTable>
</scpd>''';

  static const String _scpdRenderingControl =
      '''<?xml version="1.0" encoding="utf-8"?>
<scpd xmlns="urn:schemas-upnp-org:service-1-0">
<specVersion><major>1</major><minor>0</minor></specVersion>
<actionList>
<action>
<name>SetVolume</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
<argument><name>Channel</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_Channel</relatedStateVariable></argument>
<argument><name>DesiredVolume</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_Volume</relatedStateVariable></argument>
</argumentList>
</action>
<action>
<name>GetVolume</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
<argument><name>Channel</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_Channel</relatedStateVariable></argument>
<argument><name>CurrentVolume</name><direction>out</direction><relatedStateVariable>Volume</relatedStateVariable></argument>
</argumentList>
</action>
<action>
<name>GetMute</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
<argument><name>Channel</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_Channel</relatedStateVariable></argument>
<argument><name>CurrentMute</name><direction>out</direction><relatedStateVariable>Mute</relatedStateVariable></argument>
</argumentList>
</action>
<action>
<name>SetMute</name>
<argumentList>
<argument><name>InstanceID</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_InstanceID</relatedStateVariable></argument>
<argument><name>Channel</name><direction>in</direction><relatedStateVariable>A_ARG_TYPE_Channel</relatedStateVariable></argument>
<argument><name>DesiredMute</name><direction>in</direction><relatedStateVariable>Mute</relatedStateVariable></argument>
</argumentList>
</action>
</actionList>
<serviceStateTable>
<stateVariable sendEvents="yes"><name>Volume</name><dataType>ui2</dataType><allowedValueRange><minimum>0</minimum><maximum>100</maximum><step>1</step></allowedValueRange></stateVariable>
<stateVariable sendEvents="yes"><name>Mute</name><dataType>boolean</dataType></stateVariable>
<stateVariable sendEvents="no"><name>A_ARG_TYPE_Channel</name><dataType>string</dataType><allowedValueList><allowedValue>Master</allowedValue></allowedValueList></stateVariable>
<stateVariable sendEvents="no"><name>A_ARG_TYPE_InstanceID</name><dataType>ui4</dataType></stateVariable>
<stateVariable sendEvents="no"><name>A_ARG_TYPE_Volume</name><dataType>ui2</dataType><allowedValueRange><minimum>0</minimum><maximum>100</maximum><step>1</step></allowedValueRange></stateVariable>
</serviceStateTable>
</scpd>''';

  static const String _scpdConnectionManager =
      '''<?xml version="1.0" encoding="utf-8"?>
<scpd xmlns="urn:schemas-upnp-org:service-1-0">
<specVersion><major>1</major><minor>0</minor></specVersion>
<actionList>
<action>
<name>GetProtocolInfo</name>
<argumentList>
<argument><name>Source</name><direction>out</direction><relatedStateVariable>SourceProtocolInfo</relatedStateVariable></argument>
<argument><name>Sink</name><direction>out</direction><relatedStateVariable>SinkProtocolInfo</relatedStateVariable></argument>
</argumentList>
</action>
<action>
<name>GetCurrentConnectionIDs</name>
<argumentList>
<argument><name>ConnectionIDs</name><direction>out</direction><relatedStateVariable>CurrentConnectionIDs</relatedStateVariable></argument>
</argumentList>
</action>
</actionList>
<serviceStateTable>
<stateVariable sendEvents="yes"><name>SourceProtocolInfo</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="yes"><name>SinkProtocolInfo</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="yes"><name>CurrentConnectionIDs</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>A_ARG_TYPE_ConnectionID</name><dataType>i4</dataType></stateVariable>
<stateVariable sendEvents="no"><name>A_ARG_TYPE_ConnectionManager</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>A_ARG_TYPE_Direction</name><dataType>string</dataType><allowedValueList><allowedValue>Input</allowedValue><allowedValue>Output</allowedValue></allowedValueList></stateVariable>
<stateVariable sendEvents="no"><name>A_ARG_TYPE_ProtocolInfo</name><dataType>string</dataType></stateVariable>
<stateVariable sendEvents="no"><name>A_ARG_TYPE_ConnectionStatus</name><dataType>string</dataType><allowedValueList><allowedValue>OK</allowedValue><allowedValue>ContentFormatMismatch</allowedValue><allowedValue>InsufficientBandwidth</allowedValue><allowedValue>UnreliableChannel</allowedValue><allowedValue>Unknown</allowedValue></allowedValueList></stateVariable>
</serviceStateTable>
</scpd>''';

  String _deviceXml() => '<?xml version="1.0" encoding="utf-8"?>'
      '<root xmlns="urn:schemas-upnp-org:device-1-0" '
      'xmlns:dlna="urn:schemas-dlna-org:device-1-0">'
      '<specVersion><major>1</major><minor>0</minor></specVersion>'
      '<device>'
      '<deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>'
      '<friendlyName>${_xmlEscape(_name)}</friendlyName>'
      '<manufacturer>Omi</manufacturer>'
      '<modelDescription>Omi DLNA Renderer</modelDescription>'
      '<modelName>Omi</modelName>'
      '<modelNumber>1.0</modelNumber>'
      '<UDN>uuid:$_uuid</UDN>'
      // DLNA 互操作声明：标识为完整的 DMR-1.50 数字媒体渲染器。
      // 抖音/乐播等国产投屏 SDK 据此启用清晰度选择等完整控制能力，
      // 缺失时仅按基础 UPnP 设备降级投屏
      '<dlna:X_DLNADOC>DMR-1.50</dlna:X_DLNADOC>'
      '<dlna:X_DLNACAP/>'
      '<iconList>'
      '<icon><mimetype>image/png</mimetype><width>48</width><height>48</height>'
      '<depth>32</depth><url>/icon.png</url></icon>'
      '</iconList>'
      '<serviceList>'
      '<service>'
      '<serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>'
      '<serviceId>urn:upnp-org:serviceId:AVTransport</serviceId>'
      '<SCPDURL>/scpd/AVTransport.xml</SCPDURL>'
      '<controlURL>/control/AVTransport</controlURL>'
      '<eventSubURL>/event/AVTransport</eventSubURL>'
      '</service>'
      '<service>'
      '<serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType>'
      '<serviceId>urn:upnp-org:serviceId:RenderingControl</serviceId>'
      '<SCPDURL>/scpd/RenderingControl.xml</SCPDURL>'
      '<controlURL>/control/RenderingControl</controlURL>'
      '<eventSubURL>/event/RenderingControl</eventSubURL>'
      '</service>'
      '<service>'
      '<serviceType>urn:schemas-upnp-org:service:ConnectionManager:1</serviceType>'
      '<serviceId>urn:upnp-org:serviceId:ConnectionManager</serviceId>'
      '<SCPDURL>/scpd/ConnectionManager.xml</SCPDURL>'
      '<controlURL>/control/ConnectionManager</controlURL>'
      '<eventSubURL>/event/ConnectionManager</eventSubURL>'
      '</service>'
      '</serviceList>'
      '</device>'
      '</root>';
}

/// 一个 GENA 事件订阅（控制点回调）
class _EventSubscription {
  final String sid;
  String callback;
  int seq = 0;
  Timer expireTimer;

  /// 订阅请求的来源 IP（多网卡时 CALLBACK 里的地址可能不可达，
  /// 用它作为兜底 host）
  String peerHost;

  /// 串行发送队列：保证事件按入队顺序送达
  Future<void> sending = Future.value();

  /// 回调地址连续失败退避（企业 WiFi 隔离时地址不可达）
  int failStreak = 0;
  DateTime? cooldownUntil;

  _EventSubscription({
    required this.sid,
    required this.callback,
    required this.peerHost,
  }) : expireTimer = Timer(Duration.zero, () {});
}
