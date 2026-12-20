import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart' show SystemNavigator;
import 'package:screen_brightness/screen_brightness.dart';
import 'package:volume_controller/volume_controller.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:window_manager/window_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;

import '../models/channel.dart';
import '../models/epg_program.dart';
import '../models/epg_source.dart';
import '../models/player_settings.dart';
import '../models/playlist_source.dart';
import '../models/radio_station.dart';
import '../models/reservation.dart';
import 'auto_launch.dart';
import 'cast_stream_proxy.dart';
import 'cast_stream_recorder.dart';
import 'dlna_service.dart';
import 'win_hotkeys.dart';
import 'cast_log.dart';
import 'radio_lyrics.dart';
import 'web_diag.dart';
import 'format_hint.dart';
import 'net_warm.dart';
import 'media/omi_video_backend.dart';
import 'media/omi_video_engine.dart';
import 'icy_metadata_reader.dart';
import 'media_capture_service.dart';
import 'radio_library.dart';
import 'radio_hls_proxy.dart';
import 'channel_blacklist.dart';
import 'channel_alias.dart';
import 'scene_favorites.dart';
import 'radio_recorder.dart';
import 'tray_service.dart';
import 'builtin_epg.dart';
import 'radio_catalog.dart';
import 'radio_directory.dart';
import 'radio_logo.dart';
import 'remote_admin_service.dart';
import 'reservation_manager.dart';
import 'source_manager.dart';
import 'stream_probe.dart';
import 'web_env.dart';
import 'web_launch.dart';
import 'network_monitor.dart';
import 'exit_guard.dart';
import 'osd_bus.dart';
import 'pip.dart';
import 'system_power.dart';

/// 播放器状态
enum PlayerState {
  idle,
  loading,
  playing,
  paused,
  error,
  ended,
  waitingForNetwork
}

/// 定时关闭到点后做什么。三者是不同概念，别混：
/// - [pause]：停止播放、保留当前画面（电台听着睡着，第二天接着听）
/// - [exit]：退出应用（看电视睡着，没必要让程序挂一整夜）
/// - [shutdown]：退出应用并关闭电脑（桌面端睡前看片的常规操作）
enum SleepAction { pause, exit, shutdown }

/// 播放器控制器 - 使用 ChangeNotifier 进行状态管理
class PlayerController extends ChangeNotifier {
  OmiVideoBackend? _videoController;

  /// 是否已截图/录制失败过、该网页频道不再提供这两个按钮。
  /// 跨域 iframe / DRM 页面在安卓上拿不到画面，点了也只会失败，
  /// 干脆把按钮藏起来（用户要求），换台/刷新网页时复位。
  bool _webCaptureUnsupported = false;
  bool get webCaptureUnsupported => _webCaptureUnsupported;

  /// 最近一次截图/录制是否已进系统相册（安卓 MediaStore）。
  /// 界面提示据此从「保存至: 路径」改成「已保存到相册」。
  bool _lastCaptureInGallery = false;
  bool get lastCaptureInGallery => _lastCaptureInGallery;

  PlayerSettings _settings = const PlayerSettings();

  /// 时钟显隐的独立通知器：切换它只重建时钟本身，不触发整棵播放
  /// Stack 的 notifyListeners（避免反复重建导致灰屏）
  final ValueNotifier<bool> clockVisible = ValueNotifier<bool>(false);

  /// 设置变更的独立通知器（**不**走 notifyListeners）。
  ///
  /// 设置面板、根部的字号缩放各自监听它。以前切一个开关会调用
  /// notifyListeners，而根部 `Consumer<PlayerController>` 包着整个
  /// MaterialApp、播放页也包着整个 Stack——一次开关等于把主题、
  /// 播放层、视频纹理全重建一遍，用户看到的就是"卡一下/闪一下"。
  /// 设置只影响界面参数，不该惊动播放树，所以拆成独立通道。
  final ValueNotifier<PlayerSettings> settingsNotifier =
      ValueNotifier<PlayerSettings>(const PlayerSettings());

  /// 设备档位（电视/手机）的独立通知器：启动检测完成时置位，
  /// 根部据此切换密度 token，不用为它重建 MaterialApp
  final ValueNotifier<bool> tvModeNotifier = ValueNotifier<bool>(false);

  /// 视频画面旋转（顺时针 90° 的倍数）：0=0°, 1=90°, 2=180°, 3=270°。
  /// 仅影响显示，不改变解码器或流本身。投屏竖屏直播时可旋转画面填满屏幕。
  final ValueNotifier<int> videoRotation = ValueNotifier<int>(0);

  /// 旋转：每点一次顺时针转 90°（0°→90°→180°→270°→0°），
  /// 与 OMTV 一致，四个方向都能转
  void cycleVideoRotation() {
    videoRotation.value = (videoRotation.value + 1) % 4;
  }

  PlayerState _state = PlayerState.idle;
  Channel? _currentChannel;
  double _volume = 0.8;
  /// App 内上次调过的音量（启动恢复用，见 [_kLastVolume]）
  double? _lastVolume;
  double _brightness = 0.8;
  /// App 内上次调过的亮度（启动恢复用，见 [_kLastBrightness]）
  double? _lastBrightness;
  List<ChannelCategory> _categories = [];

  // 新增服务
  final SourceManager sourceManager = SourceManager();
  final ReservationManager reservationManager = ReservationManager();
  final MediaCaptureService captureService = MediaCaptureService();

  // DLNA 投屏接收服务（接收其它设备推送的视频）
  final DlnaService dlnaService = DlnaService();
  bool _isCasting = false;

  /// 本次投屏的 HLS 是否为点播（清单带 #EXT-X-ENDLIST，或多码率主清单）。
  /// 点播分片是已生成的完整文件，可以把缓冲上限放宽到 30 秒；
  /// 直播仍保持 10 秒（滑动窗口填不满，设大了发送端会判定没就绪而断开）
  bool _castHlsVod = false;
  /// 投屏互斥冷却：本机主动/被动结束投屏、回到直播或网页后的一小段时间内，
  /// 发送端的重连/残留投屏命令一律拒绝。否则「已回到本地播放，手机后台
  /// 又自动重连推一次」会把投屏重新盖上来，形成直播声 + 投屏声两路并存。
  DateTime? _castSuppressUntil;
  static const Duration _castSuppressWindow = Duration(seconds: 12);
  /// 冷却期内用于识别「同一段投屏内容的残留重连」：只有同 URL 或同标题
  /// 才拒绝，真正的新片/下一集（URL、标题都变了）照常接收，避免误伤连播。
  String? _lastCastUrl;
  String? _lastCastTitle;
  /// 最近一次**真实播放**的频道（直播/电台/网页），投屏结束后的恢复目标。
  ///
  /// 语义必须是"最后一次真实播放的台"，而不是"上一次投屏前那一刻的台"：
  /// 用户可能连投好几次（换集、换片、断开后再投），每次投屏都会把当前
  /// 频道换成 `__dlna_cast__` 占位频道——旧逻辑在停止时把这个值取走并
  /// 置 null，第二次投屏时当前频道已经是占位频道，`??=` 再也记不回来，
  /// 于是等待超时后"没有可恢复的台"，直接落到「请选择频道」。
  /// 投屏归投屏、直播归直播：这个字段只由真实播放写入，投屏读它。
  Channel? _preCastChannel;

  /// 投屏代际号：每次新投屏 +1。用于作废 800ms 恢复延迟里的旧回调
  /// （发送端连播是 Stop →(几十毫秒)→ SetURI，旧回调不能把新投屏当停止）。
  int _castGen = 0;

  // 局域网 Web 管理服务（手机扫码后增删改直播源/EPG）
  final RemoteAdminService remoteAdminService = RemoteAdminService();
  String _remoteAdminUrl = '';
  String get remoteAdminUrl => _remoteAdminUrl;
  bool get remoteAdminRunning => remoteAdminService.isRunning;

  // NumLock 守护已移至 Windows runner（见文件末说明）

  // 投屏卡顿看门狗：状态仍为"播放中"但播放位置长时间不推进时，
  // 说明网络流被静默掐断（常见于 HTTP-FLV/视频号直播），需要自愈
  int _watchPosMs = -1;
  DateTime? _watchAdvanceAt;

  /// 直播流被内核判「播完」（上游关连接）后的自动重拉计数。
  /// 3 分钟窗口内最多 5 次；超过就按播放失败处理，避免无限重连。
  int _liveEofReloads = 0;
  DateTime? _lastLiveEofReloadAt;
  bool _liveReloadScheduled = false;

  /// 直播诊断日志节流：每推进 10 秒记一条（位置/缓冲/结束/错误）
  int _lastLiveLogSec = -1;

  /// 最近一次网页形态探测是否看到「302 跳到媒体文件」。  ///
  /// 这种地址在安卓内核上直连常报 invalid or unsupported media（内核的
  /// HTTP 层不跟跳转 / TLS 差异），改经本机中转（由我们跟完跳转）再喂给
  /// 内核，等价于 Windows 上已经能播的那条路径。
  bool _webProbeRedirectMedia = false;

  /// HLS 起播超时后是否已改直连重试过（每个频道只兜底一次）。
  /// 2G 盒子上本地预取代理偶尔起播超时（45s 黑屏），直连往往能起来
  bool _forceDirectHls = false;

  /// 网页形态探测最后一次拿到的 HTTP 状态码（0 = 未探测/异常）。
  /// 429/403 说明是源站限流，这时不能退进网页播放——WebView 只会白屏
  int _webProbeStatus = 0;
  bool _stallNudged = false;
  // seek 后给看门狗 30 秒宽限期：长视频 seek 到远处缓冲慢，期间 position
  // 暂时停在目标点不动，若按正常 12 秒计时会被误判为卡顿而触发重建
  DateTime? _seekGraceUntil;
  // 整场投屏是否已重建过（所有自愈路径统一守门，只重建一次）
  bool _castReinitDone = false;

  /// 投屏端在 SetURI 之后立刻下发的「续播 Seek」。
  ///
  /// 第三方投屏端（TVBox / 乐播等）的信令是 SetURI → Play → Seek(断点)，
  /// Seek 通常在 SetURI 后 1 秒内到达，此时播放器刚初始化、时长还未知。
  /// 旧逻辑对「时长未知」的投屏 Seek 一律丢弃（防微信视频号的进度同步
  /// 把直播内核 seek 挂死），于是发送端轮询 GetPositionInfo 永远看到
  /// 0:00:00 + 空时长 → 停在「等待投屏状态」，重新投还是同一循环。
  ///
  /// 现在先存下来，等时长可用时补做一次（[_applyPendingCastSeek]）；
  /// 20 秒内始终不可用（真直播/起播失败）则丢弃。
  Duration? _castPendingSeek;
  DateTime? _castPendingSeekAt;

  // buffering 持续超时自愈
  DateTime? _bufferingSince;
  // 上次观察到的已缓冲末尾（ms）：缓冲中若该值仍在增长，说明下载在
  // 推进（只是慢），不应判定卡死；-1 表示尚无观测
  int _lastBufferedEndMs = -1;

  // 最后确认可播的位置（ms）：看门狗在「非缓冲、非宽限、位置推进」时更新。
  // seek 后下载完全停滞时软回退到这里（重建=重发同一 Range 请求照样挂死）
  int _lastGoodPosMs = -1;
  // 本次停滞是否已用过软回退（防止在死位置之间来回弹跳）
  bool _seekFallbackUsed = false;

  // 有声无画面看门狗：音频在播但视频尺寸长时间为 0（解码链视频轨没起来）
  DateTime? _noVideoSince;
  // 投屏 initialize 15s 超时后，用同一 URL 原地重拉一次（偶发首拉视频轨不起）
  bool _castInitRetried = false;

  // 播放代际令牌：每次发起播放 +1；initialize 是异步的，Stop→换片等场景会
  // 并发触发多个 _playCurrentSource，迟到的 initialize 完成时若代际已过期，
  // 必须静默丢弃，不能覆盖当前播放器（否则会出现直播流覆盖点播、进度条消失、
  // 假 error 覆盖层 + 旧音频仍在响等问题）
  int _playGeneration = 0;

  /// 播放会话代数（对外只读）：每次起播/换源/换台 +1。
  /// UI 侧据此在「会话刚刚重建」的那一帧清掉按键按下-抬起配对状态、
  /// 把键盘焦点收回根节点——切源瞬间原生控件/WebView2 会抢一次窗口
  /// 焦点，按键序列常在这一刻断掉，表现为「切完线路第一下 OK 没反应」。
  int get playGeneration => _playGeneration;
  // 绑定到当前 controller 的事件监听闭包（dispose 时精确移除）
  VoidCallback? _videoListenerClosure;

  // 投屏 Stop 延迟恢复：发送端换片的标准信令是 Stop→SetURI→Play（间隔仅
  // 几十毫秒），立即恢复上次频道会与马上到达的新投屏并发拉流。延迟 800ms，
  // 期间收到新投屏则取消恢复
  Timer? _castRestoreTimer;
  // 投屏点播播完（ended）兜底：上报 STOPPED 后等待「投屏播完后」设置
  // 的时长，发送端若没主动 Stop/换片，就自动切回投屏前频道
  Timer? _castEndedTimer;

  // 播放失败自动重试定时器：起播/播放失败进入 error 后，按设置次数
  // 自动重载当前频道；换台/手动重试时取消
  Timer? _autoRetryTimer;

  // 静音状态
  bool _isMuted = false;
  double _volumeBeforeMute = 0.8;

  bool _isLoadingPlaylist = false;
  bool _isLoadingEpg = false;
  String? _lastError;
  bool _isFullscreen = false;

  /// 启动初始化是否完成（配置、节目列表、EPG 全部读入后才置 true）。
  /// 播放页据此显示启动画面，避免先闪一下空白/空频道列表
  bool _bootReady = false;

  /// 启动画面开始时刻与最少停留计时（见 _init 末尾）
  final DateTime _bootStartAt = DateTime.now();
  Timer? _bootMinTimer;

  /// 启动画面上的状态文案（"正在读取节目列表…"等）
  String _bootStatus = '正在启动…';

  bool get bootReady => _bootReady;
  String get bootStatus => _bootStatus;

  /// 更新启动状态文案（启动画面正在显示，通知即可刷新）
  void _boot(String status) {
    if (_bootStatus == status) return;
    _bootStatus = status;
    notifyListeners();
  }

  // 录制状态（内核录制 / 网页 MediaRecorder / 投屏流级录制）
  bool _isRecording = false;
  String? _recordPath;
  // 本轮录制是否走投屏流级录制（CastStreamRecorder）。
  // 它与播放内核解耦，停止路径必须单独分流，不能调内核的 stopRecord。
  bool _usingCastRecorder = false;

  // 网页录制：MediaRecorder 分块（base64）经 JS bridge 追加写入 .webm
  int _webRecBytes = 0;
  Completer<void>? _webRecDone;
  // 起录阶段 JS 分片可能先于文件路径就绪到达：先缓存，路径好了再补写
  bool _webRecStarting = false;
  final List<String> _pendingWebChunks = <String>[];

  // 播放进度定时刷新（进度条/倒计时）
  Timer? _tickTimer;
  Timer? _epgDayTimer;

  /// 已经检查过跨天的日期（yyyyMMdd），避免同一天反复拉节目单
  String _epgDayChecked = '';

  /// 进度秒级去重 + 直播节目跨段去重（见 tick 里的说明）
  int? _lastTickSecond;
  String? _lastProgramTitle;

  /// 本次收听已经播过的曲目（新的在前，最多 20 条）。
  /// 电台没有 XMLTV 时的第二级降级：节目单面板至少能显示"刚播了什么"。
  final List<String> _radioTracks = <String>[];
  List<String> get radioTracks => List.unmodifiable(_radioTracks);

  /// 电台当前曲目（ICY 实时歌名，无则空串）。
  /// 与内核无关：MDK 不提供 StreamTitle，由 [IcyMetadataReader] 写入。
  /// UI（播放页大字幕、底部面板）统一读这里，不要再读
  /// `videoController.value.mediaTitle`（MDK 恒为空）。
  String get nowPlayingTrack => _displayTrack;

  /// 电台 ICY 歌名读取器（MDK 内核不提供 StreamTitle）
  IcyMetadataReader? _icyReader;

  /// ICY 标题延迟落库（比听到的声音提前几秒，见 [_queueIcyTitle]）
  Timer? _icyTitleTimer;

  /// 标题比声音早到一个缓冲垫的时间：延迟太小就会出现「上一首还在唱、
  /// 标题已经跳了」。缓冲垫回到用户设置（默认 5 秒），这里同步回 3 秒。
  static const _icyTitleDelay = Duration(seconds: 3);

  /// 读取器代际：换台时旧连接迟到的标题直接丢弃
  int _icyGen = 0;
  String _lastMediaTitle = '';

  /// 界面上显示的曲目（由 RadioLyrics 正式上台时同步过来，见
  /// [_onRadioLyricsChanged]）。电台提前推曲名时，屏上先留上一首，
  /// 到点再换，歌名和歌词同步出现。
  String _displayTrack = '';

  /// 很多电台的 ICY 元数据就是流文件名（index.m3u8 / 64k.mp3），
  /// 拿它当"曲目"显示非常难看。带协议头或以媒体扩展名结尾的一律视为
  /// 非曲目，界面不显示、记录也不收。
  /// 另：含 U+FFFD（替换符）的视为乱码——不少中文台（AsiaFM 等）的
  /// ICY 标题是 GBK 编码，mpv 按 UTF-8 解出来就是一串替换符，
  /// 显示出来就是乱码，宁可当无曲目处理
  static final RegExp _junkTrackRe = RegExp(
    r'(://|\.(m3u8?|mp3|aac|flv|ts|mp4|ogg|opus)(\?.*)?$)',
    caseSensitive: false,
  );

  static bool isJunkTrack(String t) =>
      t.isEmpty || t.contains('\uFFFD') || _junkTrackRe.hasMatch(t);

  // ---------- 待机态：投屏等待 / 待选台（方案 3.7、第九节） ----------

  bool _castWaiting = false;

  /// 投屏刚结束、正在等待新投屏（全屏「正在等待投屏」画面）
  bool get castWaiting => _castWaiting;

  /// 剩余秒数；-1 表示「一直等待」
  int _castWaitRemain = 0;
  int get castWaitRemain => _castWaitRemain;

  /// 投屏点播**已播完**且设置为「一直等待下一条投屏」（wait<0）。
  /// 此时接收画面不该定格在视频最后一帧（难看、还像卡死），
  /// 界面层用它切换到待机壳（与 castWaiting 同款覆盖层）。
  /// 注意「等 N 秒连播」的场景不在此列：停在最后一帧是刻意的，
  /// 下一集几秒内就接上，跳走再跳回反而闪。
  bool get castEndedWaiting =>
      _isCasting && _state == PlayerState.ended && _settings.castEndWaitSeconds < 0;

  Timer? _castWaitTimer;

  /// 等待期间要先记住"该回到哪个台"，超时/双击返回时用它
  Channel? _pendingRestoreChannel;

  bool _awaitingChannelPick = false;

  /// 启动时未自动播放（设置里关了「恢复上次频道」），
  /// 界面显示「请选择频道」待选台画面
  bool get awaitingChannelPick => _awaitingChannelPick;

  /// 用户按 OK/方向键/点屏幕：收起待选台（随后由界面打开频道列表）
  void dismissAwaitingChannelPick() {
    if (!_awaitingChannelPick) return;
    _awaitingChannelPick = false;
    notifyListeners();
  }

  PlayerState get state => _state;
  Channel? get currentChannel => _currentChannel;
  double get volume => _volume;
  double get brightness => _brightness;
  PlayerSettings get settings => _settings;
  OmiVideoBackend? get videoController => _videoController;

  /// 电视域分类：整组都是电台的分组不进来（内置电台源已整体标 radio，
  /// 这里再兜一层，防其它源里"广播"分组漏进电视标签）
  List<ChannelCategory> get categories => [
        for (final c in _categories)
          if (!c.channels.every((ch) => ch.isRadio)) c,
      ];
  bool get isLoadingPlaylist => _isLoadingPlaylist;
  bool get isLoadingEpg => _isLoadingEpg;
  String? get lastError => _lastError;
  bool get isRecording => _isRecording;

  /// 网页录制已落盘字节数（录制指示器显示）
  int get webRecordingBytes => _webRecBytes;
  bool get isDesktop => !kIsWeb && MediaCaptureService.isDesktop;

  /// 能否截图/录制：桌面端 + 安卓（安卓内核同样提供截帧与录制）
  bool get canCapture =>
      !kIsWeb &&
      (MediaCaptureService.isDesktop || MediaCaptureService.isAndroid);

  /// 当前是否显示截图/录制按钮。
  /// 网页频道一旦探测到拿不到画面（跨域 iframe / DRM），就把这两个
  /// 入口隐藏掉——留着只会点了失败（用户要求）。换台/刷新网页时复位。
  bool get canCaptureCurrent =>
      canCapture && !(_webPageActive && _webCaptureUnsupported);
  bool get isFullscreen => _isFullscreen;
  bool get isCasting => _isCasting;
  bool get isMuted => _isMuted;

  bool get isPlaying =>
      _webPageActive ? _webPlaying : _state == PlayerState.playing;

  /// UI 播放/暂停按钮的显示态：loading = 起播意向明确，按「播放中」
  /// 显示（⏸），避免进台时先亮「播放」键、起播成功再闪成「暂停」
  bool get uiShowsPlaying =>
      _webPageActive ? _webPlaying : _state == PlayerState.playing ||
          _state == PlayerState.loading;
  bool get isInitialized =>
      _videoController != null && _videoController!.value.isInitialized;

  // 场景制收藏（方案 12.3）：收藏落在「当前场景」，数据在 SceneFavorites
  List<String> get favoriteChannelIds => SceneFavorites.allIds;
  bool isFavoriteChannel(String id) => SceneFavorites.contains(id);

  /// 全部场景名（列表抽屉按场景分组展示）
  List<String> get sceneNames => SceneFavorites.sceneNames;

  /// 当前场景名（收藏动作的落点）
  String get activeSceneName => SceneFavorites.activeScene;

  void setActiveScene(String name) => SceneFavorites.setActive(name);

  /// 场景内的频道：按频道在各分类中的原始顺序输出。
  /// 电视频道在 _categories，电台频道（内置精选/我的电台）在
  /// _radioCategories（跨源目录）——两边都扫，id 去重
  List<Channel> buildSceneChannels(String scene) {
    final ids = SceneFavorites.idsIn(scene);
    if (ids.isEmpty) return const [];
    final result = <Channel>[];
    final seen = <String>{};
    for (final cat in [..._categories, ..._radioCategories]) {
      for (final ch in cat.channels) {
        if (seen.contains(ch.id)) continue;
        seen.add(ch.id);
        if (ids.contains(ch.id)) result.add(ch);
      }
    }
    return result;
  }

  /// 聚合收藏频道（全部场景并集，老口径兼容）：按场景顺序去重输出
  List<Channel> buildFavoriteChannels() {
    final seen = <String>{};
    final out = <Channel>[];
    for (final n in SceneFavorites.sceneNames) {
      for (final ch in buildSceneChannels(n)) {
        if (seen.add(ch.id)) out.add(ch);
      }
    }
    return out;
  }

  /// 显示名：有别名用别名（列表/播放页/面板/通知栏统一口径）
  String displayTitle(Channel ch) => ChannelAlias.displayName(ch);

  /// 已同步给原生的「切后台自动画中画」开关状态（去重，避免每次刷新都走通道）
  bool _autoPipSynced = false;

  /// 是否 Android TV / 电视盒子（启动时检测一次）。
  /// 电视端按 Home 进小窗会打断看电视的主流程，不做自动画中画
  bool _isTv = false;

  /// 是否电视/盒子设备（TV 检测结果，供设备档位/画中画策略使用）
  bool get isTv => _isTv;

  /// 同步屏幕常亮状态（Android 上就是给窗口加 FLAG_KEEP_SCREEN_ON）。
  ///
  /// 以前只在「真正起播」时才 enable、待机/等投屏时 disable：
  /// 电视盒子上不选台放着不动，系统屏保会把画面慢慢变暗直至黑屏，
  /// 得按一下遥控器才亮——而其它 TV App 待机界面都是常亮的。
  /// 电视端（[isTv]）在前台一律常亮；手机/桌面仍按播放状态走，
  /// 避免手机听电台时白耗电。
  void _syncWakelock({bool playing = false}) {
    // 网页直播也算常亮：网页黑屏/未起播时状态一直不是 playing，
    // 而定制固件（无 Leanback 特性）又常常识别不成 TV，两条都不满足
    // 就会关掉常亮，屏幕被系统屏保慢慢压暗，诊断提示也一起看不见。
    if (playing || _isTv || _webPageActive) {
      unawaited(WakelockPlus.enable().catchError((_) {}));
    } else {
      unawaited(WakelockPlus.disable().catchError((_) {}));
    }
  }

  /// 音频路由变化防抖：连蓝牙时系统会连着报好几次设备增减
  Timer? _audioRouteTimer;

  /// 音频设备增减（蓝牙音箱/耳机连上或断开）。
  ///
  /// MDK 的音频输出绑定在「创建时」的设备上，系统把默认路由切到蓝牙后
  /// 它既收不到通知、也不会重开输出——表现就是「状态在播、就是没声音」，
  /// 只能重新选台（mpv 会自己重开 AO，所以老内核没这问题）。
  /// 这里在设备变化后静默重建一次内核（复用起播路径，重新申请音频输出）。
  /// 只在「电台 + 正在播放」时做：视频重建会把画面拉回直播头。
  void _onAudioRouteChanged(int added) {
    if (!_androidNative) return;
    _audioRouteTimer?.cancel();
    _audioRouteTimer = Timer(const Duration(milliseconds: 800), () {
      final ch = _currentChannel;
      if (ch == null || !ch.isRadio) return;
      if (_webPageActive || _isCasting) return;
      if (_state != PlayerState.playing) return;
      _audioRebuildNeeded = false;
      CastLog.write('audio_route added=$added rebuild ${ch.name}');
      OsdBus.show('正在切换音频输出', icon: Icons.headphones);
      unawaited(_autoReloadCurrent());
    });
  }

  /// 自动重建内核（音频路由变化 / 蓝牙恢复 / 续播失败兜底共用）。
  ///
  /// 单飞 + 最小间隔：这几条自愈路径可能在同一时刻先后触发，以前各自
  /// 重载，用户看到的就是「左一次右一次地重试」。这里 6 秒内只允许
  /// 一次自动重建；失败后的重试交给原有的自动重试计数。
  bool _autoReloadInFlight = false;
  DateTime _lastAutoReloadAt = DateTime.fromMillisecondsSinceEpoch(0);

  Future<void> _autoReloadCurrent({bool force = false}) async {
    if (_autoReloadInFlight) return;
    final now = DateTime.now();
    if (!force &&
        now.difference(_lastAutoReloadAt) < const Duration(seconds: 6)) {
      return;
    }
    final ch = _currentChannel;
    if (ch == null) return;
    _lastAutoReloadAt = now;
    _autoReloadInFlight = true;
    try {
      await playChannel(ch);
    } finally {
      _autoReloadInFlight = false;
    }
  }

  /// 播放状态可能从多处改变（内核回调/网页 JS/切台/投屏），统一在
  /// notifyListeners 出口处同步：播放中（非投屏/非电视端）时，
  /// 安卓按 Home 或切到别的应用会自动进入画中画小窗
  @override
  void notifyListeners() {
    super.notifyListeners();
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    // 通知栏/锁屏音频卡片（此前是死代码：函数在、没人调，卡片永远
    // 不出现）。签名去重在函数内部，频率高也不会跨通道刷
    _syncAudioNotification();
    // 电台没有画面，进画中画只会得到一个小黑窗：电台应该在通知栏
    // 用音频卡片（上一台/暂停/下一台）控制，而不是切小窗
    final audioOnly = _currentChannel?.isRadio ?? false;
    final armed = isPlaying && !_isCasting && !_isTv && !audioOnly;
    if (armed == _autoPipSynced) return;
    _autoPipSynced = armed;
    setAutoPip(armed);
  }

  PlayerController() {
    _init();
  }

  Future<void> _init() async {
    // 前后台监听：安卓后台切台时新播放器拿不到 Surface，视频轨先关掉
    // （见 _onAppHidden / _playCurrentSource）
    _lifecycleListener = AppLifecycleListener(
      onHide: _onAppHidden,
      onShow: _onAppShown,
      // 兜底：安卓从最近任务划掉 / 系统回收时不走退出卡片，
      // 这里最后再试一次 byebye（包已入队，发不出去也不影响别的）
      onDetach: () => unawaited(dlnaService.shutdownCastLink()),
    );
    // 启动计时：初始化耗时不足最短展示时长时，撤屏前补足等待。
    // 首次启动（无列表/无 EPG/无历史频道）全程只有毫秒级 prefs 读取，
    // 若不兜底，启动画面一闪而过甚至完全看不到，品牌动画形同虚设
    final bootClock = Stopwatch()..start();
    _boot('正在读取设置…');
    await _loadSettings();
    // 歌词时间偏移按台记忆：切台后把本台生效的偏移同步回设置，
    // 保证面板上显示/调节的秒数就是当前台实际用的那个。必须在下面
    // 的 setEnabled/setOffset 之前挂好——读盘的异步回调可能先到
    RadioLyrics.instance.onOffsetChanged = (ms) {
      if (_settings.lyricsOffsetMs != ms) {
        updateSettings(_settings.copyWith(lyricsOffsetMs: ms));
      }
    };
    // 歌名/歌词/通知用同一时刻切换：新歌正式上台时同步界面标题
    RadioLyrics.instance.addListener(_onRadioLyricsChanged);
    // 歌词开关：状态机自己持有 enabled（UI 直接监听，不重建播放树）
    RadioLyrics.instance.setEnabled(_settings.lyricsEnabled);
    RadioLyrics.instance.setOffset(_settings.lyricsOffsetMs);
    // 简繁档位也要同步：RadioLyrics 是独立单例，不经过这里它就
    // 永远停在默认「原文」，重启后用户设的「简体/繁体」会静默丢失
    RadioLyrics.instance.setVariant(_settings.lyricsVariant);
    // Android TV / 电视盒子检测：决定是否启用切后台自动画中画
    _isTv = await isTvDevice();
    tvModeNotifier.value = _isTv;
    // 电视端一进前台就常亮（待机/未选台也不该被系统屏保压暗）
    _syncWakelock();
    // 直播流可用性探测：先读上次结果（列表过滤要用），再同步设置开关，
    // 并挂上「结果落库 → 重建列表」回调。探测本身延迟到启动稳定后跑
    await StreamProbe.ensureLoaded();
    StreamProbe.hideUnavailable = _settings.hideUnavailableChannels;
    StreamProbe.onChanged = _onStreamProbeChanged;
    // Windows 托盘：后台播放/摸鱼模式的容器（不阻塞启动）
    unawaited(bindTrayHandlers());
    _boot('正在加载节目源…');
    await sourceManager.loadFromPrefs();
    // 内置央视频道清单：到期（默认 7 天）后台拉一次远程 m3u。
    // 延迟 20 秒避开启动最忙的时段，失败静默用本地清单
    Timer(const Duration(seconds: 20), () {
      unawaited(sourceManager.maybeAutoUpdateBuiltinCctv().then((_) {
        if (sourceManager.currentPlaylistId == PlaylistSource.builtinCctvId) {
          unawaited(refreshChannels());
        }
      }));
      // 内置电台清单：同一套到期机制，互不影响。
      // 电台目录读的就是这份清单缓存：更新后直接重建电台目录，
      // 绝不能去 refreshChannels（那是电视域，会把正在看的电视列表换掉）
      unawaited(sourceManager.maybeAutoUpdateBuiltinRadio().then((_) async {
        RadioCatalog.invalidate();
        await reloadRadioCatalog();
      }));
      // 清单更新完再探一轮（新台没探过、老台结果可能过期）。
      // 延迟 50 秒：避开两个更新请求，也让界面先起来
      Timer(const Duration(seconds: 30), () {
        unawaited(probeBuiltinStreams());
      });
      // 内置节目单：每天从央视网 / 央视频官方接口抓，只有真更新过才重解析
      unawaited(BuiltinEpg.maybeAutoRefresh().then((updated) async {
        if (!updated) return;
        if (sourceManager.currentEpg?.url != BuiltinEpg.localUrl) return;
        await sourceManager.invalidateEpgCache(BuiltinEpg.sourceId);
        await refreshEpg();
      }));
    });
    // 跨天刷新：央视接口只给「今天 / 明天」，App 常驻过夜后缓存里就只剩
    // 昨天和今天，今天那半截也过期了。每半小时看一眼缓存是哪天抓的，
    // 日期变了就重抓一次（只在真跨天时触发，白天不会反复请求）
    _epgDayTimer = Timer.periodic(
        const Duration(minutes: 30), (_) => unawaited(_refreshEpgIfNewDay()));
    // 电台台标索引：读本地缓存 → 过期才后台拉一次 Radio Browser。
    // 不 await：台标只是锦上添花，绝不能拖慢启动
    unawaited(RadioLogo.ensure());
    // 黑名单只影响换台跳过，几毫秒的事，但不阻塞启动
    unawaited(ChannelBlacklist.ensure());
    // 别名/场景收藏同样只影响显示与列表，不阻塞启动
    unawaited(ChannelAlias.ensure());
    unawaited(SceneFavorites.ensure());
    // 电台目录（内置 + 我的电台）也给左侧「电台」标签备好，
    // 同样不 await：它只影响抽屉里那一列，不影响起播
    unawaited(ensureRadioCatalog());
    await reservationManager.init(_onReservationTriggered);

    // 启动网络监控：开机启动时可能网络未就绪，需要检测并重试
    NetworkMonitor.instance.start();
    NetworkMonitor.instance.onNetworkChanged.listen(_onNetworkChanged);
    // 播放中每 500ms 刷新一次（进度条、倒计时等）
    _tickTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      // 通知栏卡片状态跟播放/曲目走（内部有签名去重，几乎零成本）
      _syncAudioNotification();
      _applyPendingCastSeek();
      _checkCastStall();
      final vc = _videoController;
      if (vc == null || !vc.value.isInitialized) return;
      final v = vc.value;
      // 直播源（HLS 直播时长 0 或超长）没有进度可看：以前这里无条件
      // notifyListeners，等于每 500ms 把整个播放树（视频纹理、底部面板、
      // 开着的时候还有设置面板）重建一遍——开设置点开关时"卡一下"就是
      // 撞上了这个周期重建。直播只在节目跨段时通知。
      if (v.duration <= Duration.zero || _isLiveDuration(v.duration)) {
        final title = currentProgram?.title;
        if (title != _lastProgramTitle) {
          _lastProgramTitle = title;
          notifyListeners();
        }
        // 直播诊断：每推进 10 秒记一条真实进度。卡住时能区分
        // 「位置根本没走（内核卡死）」和「上游断流（ended/err）」。
        final liveSec = v.position.inSeconds;
        // 稳定播过 30 秒：把「上游断流自动重拉」的计数清零。上游常见每
        // 1~2 分钟掐一次连接，按次数硬顶会在看十几分钟后误判「链接失效」
        if (_liveEofReloads > 0 && liveSec >= 30) {
          _liveEofReloads = 0;
        }
        if (liveSec - _lastLiveLogSec >= 10 || liveSec < _lastLiveLogSec) {
          _lastLiveLogSec = liveSec;
          CastLog.write('live tick ch=${_currentChannel?.name ?? '-'} '
              'pos=${liveSec}s buf=${v.isBuffering} '
              'ended=${v.isCompleted} err=${v.hasError}');
        }
        return;
      }
      // 点播/投屏有时长：按秒推进通知（进度条、剩余时间要动）
      final sec = v.position.inSeconds;
      if (sec == _lastTickSecond) return;
      _lastTickSecond = sec;
      notifyListeners();
    });

    // 一个源都没有时（新装/刚删光）：落到内置央视频道。
    // 以前这里塞的是内置电台——电台是独立目录（RadioCatalog），当「当前
    // 电视源」用会把电视那栏占住，用户看着像空的还选不回来
    if (sourceManager.currentPlaylist == null) {
      final hasCctv = sourceManager.playlists
          .any((p) => p.id == PlaylistSource.builtinCctvId);
      if (hasCctv) {
        await sourceManager.selectPlaylist(PlaylistSource.builtinCctvId);
      }
    }

    // 如果有选中的播放列表，加载频道；否则保持空列表，等用户添加
    if (sourceManager.currentPlaylist != null) {
      _boot('正在读取节目列表…');
      await refreshChannels();
    }

    // 如果有选中的 EPG，加载节目单
    if (sourceManager.currentEpg != null) {
      _boot('正在读取节目单…');
      await refreshEpg();
    }

    // 安卓：通知栏音频卡片的按钮（上一台/暂停/下一台/关闭）
    if (_androidNative) {
      listenAudioCommands(_onAudioCommand);
      // 蓝牙音箱/耳机连上或断开：MDK 不会自己把音频输出切到新设备
      // （mpv 会重开 AO，MDK 不会），表现为「状态在播却没声音」。
      listenAudioRoute(_onAudioRouteChanged);
    }
    // 先启动 DLNA 投屏接收服务（不等系统值初始化，避免被阻塞）；
    // 用户可在设置中关闭
    if (_settings.dlnaEnabled) {
      _startDlna();
    }
    // 启动局域网 Web 管理服务（手机扫码管理直播源/EPG）
    if (_settings.remoteAdminEnabled) {
      _startRemoteAdmin();
    }
    await _initSystemValues();

    // 频道加载完毕后，恢复上次退出时播放的频道。
    // 设置里关掉「启动时恢复上次频道」→ 停在待选台画面，
    // 不发任何网络请求（待选台壳由播放页渲染）
    //
    // 顺序很关键：这里**只解析、不起播**。以前在撤屏前 await 起播，
    // 机器快的时候声音比画面先到——启动动画还盖着，台已经响了。
    Channel? resumeTarget;
    if (_settings.resumeLastChannel) {
      _boot('正在恢复上次播放的频道…');
      resumeTarget = await _resolveLastChannel();
      if (resumeTarget != null) {
        // 台名/台标先给播放页：撤屏时不至于闪一下待选台再跳到播放页
        _currentChannel = resumeTarget;
        _state = PlayerState.loading;
        notifyListeners();
      }
    } else {
      _awaitingChannelPick = true;
      _state = PlayerState.idle;
    }

    // 启动初始化完成：撤掉启动画面。
    // 最短展示 2.6 秒：既有初始化耗时则如实展示（不额外拖慢），
    // 秒完成则补足，保证启动动画至少完整出现一轮
    const minBootShow = Duration(milliseconds: 2600);
    final remain = minBootShow - bootClock.elapsed;
    if (remain > Duration.zero) {
      await Future.delayed(remain);
    }
    // 闪屏最少停留 3 秒：启动动画是产品门面，机器太快一闪而过等于白做
    final bootElapsed = DateTime.now().difference(_bootStartAt);
    const bootMin = Duration(milliseconds: 3000);
    if (bootElapsed < bootMin) {
      _bootMinTimer = Timer(bootMin - bootElapsed, notifyListeners);
    }
    _bootReady = true;
    notifyListeners();

    // 启动画面退场之后再拉流：先把这一帧画出来（界面已切到播放页、
    // 台标台名就位），再让内核起播。多给 200ms 是给首帧合成留余量，
    // 否则刚撤屏就出声，仍然像"动画没走完就播了"
    if (resumeTarget != null) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      unawaited(_startResumePlayback(resumeTarget));
    }
  }

  // ==================== 网络状态处理 ====================

  /// 网络状态变化回调
  void _onNetworkChanged(bool online) {
    if (online) {
      _onNetworkRestored();
    } else {
      // 网络断开：暂停播放
      if (_webPageActive) {
        _webEval?.call('window.__omPause && window.__omPause()');
      } else if (_videoController != null) {
        _videoController?.pause();
      }
      _state = PlayerState.paused;
      notifyListeners();
    }
  }

  /// 网络恢复：补加载启动时因无网未载入的频道列表/EPG（已载入的不管），
  /// 并恢复播放
  Future<void> _onNetworkRestored() async {
    // 频道列表为空且已选播放列表：启动时无网加载失败，补加载
    if (_categories.isEmpty &&
        sourceManager.currentPlaylist != null &&
        !_isLoadingPlaylist) {
      await refreshChannels();
    }
    // EPG 无数据且已选 EPG 源：补加载
    if (sourceManager.cachedEpg.isEmpty &&
        sourceManager.currentEpg != null &&
        !_isLoadingEpg) {
      await refreshEpg();
    }
    if (_state == PlayerState.waitingForNetwork) {
      if (_currentChannel != null) {
        // 之前在等待网络：重新播放当前频道
        _state = PlayerState.loading;
        notifyListeners();
        await playChannel(_currentChannel!);
      } else {
        // 启动时无网，playChannel 在等网阶段返回、频道从未赋值：
        // 重新恢复上次播放的频道（无记录时回到空闲态）
        _state = PlayerState.idle;
        await restoreLastChannel();
      }
    } else if (_state == PlayerState.paused && _webPageActive) {
      // 网页频道：网络恢复后尝试继续播放
      _webEval?.call('window.__omResume && window.__omResume()');
    } else if (_state == PlayerState.paused && _videoController != null) {
      // 普通频道：网络恢复后继续播放
      _videoController?.play();
    }
  }

  /// 等待网络可用（最多等 30 秒），返回是否有网
  Future<bool> _waitForNetwork() async {
    if (NetworkMonitor.instance.hasNetwork) return true;
    // 已有播放器实例（正在播/刚暂停）= 网络是通的，直接放行。
    //
    // 安卓息屏或后台时 DNS 探测常被系统限流，缓存值会被误判成"断网"；
    // 照它去等 30 秒，用户看到的就是「通知栏按下一台没反应，
    // 回到 App 才突然跳台」。播放本身能连上就说明网没问题。
    if (_videoController != null || isPlaying) return true;
    // 缓存说没网：实时补检一次（刚连 Wi-Fi / 后台转前台时缓存滞后）
    if (await NetworkMonitor.instance.checkNow()) return true;
    _state = PlayerState.waitingForNetwork;
    notifyListeners();
    return NetworkMonitor.instance.waitForNetwork(
      timeout: const Duration(seconds: 30),
    );
  }

  // ==================== 上次播放记忆 ====================

  static const _kLastChannel = 'last_channel_v1';

  /// 电台域单独记忆（方案 12.6 双域独立记忆）：
  /// 电视、电台各存各的，另存"上次所在域"；启动恢复的是
  /// 上次所在域 + 该域上次频道，不是永远回电视
  static const _kLastRadioChannel = 'last_radio_channel_v1';
  static const _kLastDomain = 'last_domain_v1';

  /// 播放成功后记录当前频道，供下次启动恢复
  Future<void> _saveLastChannel({Channel? channel}) async {
    // 投屏会话不记录：投屏链接是临时的（如手机推来的抖音直播），
    // 记录后下次启动会尝试恢复一个已失效的投屏地址
    if (_isCasting) return;
    final ch = channel ?? _currentChannel;
    if (ch == null) return;
    try {
      final p = await SharedPreferences.getInstance();
      final data = {
        'id': ch.id,
        'name': ch.name,
        'logoUrl': ch.logoUrl,
        'tvgId': ch.tvgId,
        'tvgName': ch.tvgName,
        'groupTitle': ch.groupTitle,
        'categoryId': ch.categoryId,
        'streamUrls': ch.streamUrls,
        'sourceIndex': _sourceIndex,
        'userAgent': ch.userAgent,
      };
      await p.setString(
        ch.isRadio ? _kLastRadioChannel : _kLastChannel,
        jsonEncode(data),
      );
      await p.setString(_kLastDomain, ch.isRadio ? 'radio' : 'tv');
    } catch (_) {}
  }

  /// 在电台目录（内置精选 + 我的电台）里按 id 找频道
  Channel? _findInRadioCatalog(String id) {
    for (final cat in _radioCategories) {
      for (final ch in cat.channels) {
        if (ch.id == id) return ch;
      }
    }
    return null;
  }

  /// 解析「上次播放的频道」：只读 prefs + 在已加载列表里找，**不发起播放**。
  ///
  /// 拆两段是为了启动时序——先把台名/台标给播放页，等启动动画退场之后
  /// 再拉流。否则机器快的时候声音会比画面先到（用户实测「启动界面还没
  /// 过去，台就响起来了」）。
  Future<Channel?> _resolveLastChannel() async {
    try {
      final p = await SharedPreferences.getInstance();
      // 上次在哪个域就在哪个域恢复；该域没记录时回落到另一个域
      final lastDomain = p.getString(_kLastDomain) ?? 'tv';
      final isRadio = lastDomain == 'radio';
      var str = p.getString(isRadio ? _kLastRadioChannel : _kLastChannel);
      if (str == null || str.isEmpty) {
        str = p.getString(isRadio ? _kLastChannel : _kLastRadioChannel);
      }
      if (str == null || str.isEmpty) return null;
      final Map<String, dynamic> data = jsonDecode(str) as Map<String, dynamic>;
      final urls = (data['streamUrls'] as List<dynamic>?)
              ?.map((e) => e.toString())
              .where((e) => e.isNotEmpty)
              .toList() ??
          const <String>[];
      if (urls.isEmpty) return null;
      final id = data['id'] as String? ?? '';
      final name = data['name'] as String? ?? '';
      final srcIdx = (data['sourceIndex'] as int?) ?? 0;

      // 1) 在已加载分类中按频道 ID 精确查找。
      //    电台要先确保跨源目录已建好（启动时它是后台异步加载的）
      Channel? target;
      if (id.isNotEmpty) {
        if (isRadio && !_radioCatalogLoaded) {
          await ensureRadioCatalog();
        }
        target = isRadio ? _findInRadioCatalog(id) : _findChannelById(id);
        // 域判断失效（比如源被删/改名）：两个域都找一遍
        target ??= _findChannelById(id) ?? _findInRadioCatalog(id);
      }
      // 2) 没找到则用记录的地址列表 + 元数据构造临时频道
      target ??= Channel(
        id: id.isNotEmpty ? id : '__last_played__',
        name: name,
        logoUrl: data['logoUrl'] as String? ?? '',
        streamUrls: urls,
        categoryId: data['categoryId'] as String? ?? '',
        tvgId: data['tvgId'] as String? ?? '',
        tvgName: data['tvgName'] as String? ?? '',
        groupTitle: data['groupTitle'] as String? ?? '',
        userAgent: data['userAgent'] as String? ?? '',
      );
      _sourceIndex = srcIdx < target.streamUrls.length ? srcIdx : 0;
      return target;
    } catch (_) {
      return null;
    }
  }

  /// 启动时恢复上次播放的频道：优先在当前播放列表中精确匹配，
  /// 匹配不到则用记录的播放地址构造临时频道播放
  Future<void> restoreLastChannel() async {
    final target = await _resolveLastChannel();
    if (target == null) return;
    await _startResumePlayback(target);
  }

  /// 恢复播放：起播 + 开机偶发超时的兜底重试（系统网络/DNS 尚未就绪）
  Future<void> _startResumePlayback(Channel target) async {
    await playChannel(target);
    if (_state == PlayerState.error &&
        !_isCasting &&
        identical(_currentChannel, target)) {
      await Future.delayed(const Duration(seconds: 3));
      if (_state == PlayerState.error &&
          !_isCasting &&
          identical(_currentChannel, target)) {
        await playChannel(target);
      }
    }
  }

  /// DLNA 服务状态（设置面板展示，方便确认是否开启）
  String _dlnaName = '';
  bool _dlnaRunning = false;
  String _dlnaEndpoint = '';
  String get dlnaName => _dlnaName;
  bool get dlnaRunning => _dlnaRunning;
  String get dlnaEndpoint => _dlnaEndpoint;

  /// 启动 DLNA 接收服务：设备名 = Omi + 机器唯一标识
  Future<void> _startDlna() async {
    if (dlnaService.isRunning) {
      // 已运行（用户刚重新打开开关）：只刷新状态展示
      _dlnaName = dlnaService.deviceName;
      _dlnaRunning = true;
      _dlnaEndpoint = dlnaService.deviceEndpoint;
      notifyListeners();
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      var uuid = prefs.getString('dlna_uuid') ?? '';
      if (uuid.isEmpty) {
        final rnd = Random();
        uuid =
            List.generate(8, (_) => '0123456789abcdef'[rnd.nextInt(16)]).join();
        await prefs.setString('dlna_uuid', uuid);
      }
      await dlnaService.start(
        uuid: uuid,
        hooks: DlnaHooks(
          onPlay: (url, title) => playCastUrl(url, title),
          onPause: () async {
            if (_videoController != null && _videoController!.value.isPlaying) {
              await _videoController!.pause();
              _state = PlayerState.paused;
              notifyListeners();
            }
          },
          onResume: () async {
            if (_videoController == null ||
                !_videoController!.value.isInitialized) {
              return;
            }
            if (!_videoController!.value.isPlaying) {
              await _videoController!.play();
              _state = PlayerState.playing;
              notifyListeners();
            }
          },
          // 发送端（手机/B站）主动点了停止/断开：明确意图是结束投屏，
          // 直接恢复直播，不进入「等待连播」态。等待只留给「本地自然播完」
          // （ended）那条路径——那是在等下一集，不是对方要走。
          // 800ms 防抖仍保留：连播是 Stop→(几十ms)→SetURI，gen 会变，
          // 这次停止会被作废，新投屏正常接管。
          onStop: () => stopCastAndRestore(peerStop: true),
          onSeek: (p) => seekTo(p),
          onSetVolume: (v) => setVolume(v),
          onSetMute: (m) => setMuted(m),
          transportState: () {
            switch (_state) {
              case PlayerState.playing:
                return 'PLAYING';
              case PlayerState.paused:
                return 'PAUSED_PLAYBACK';
              case PlayerState.loading:
                // Macast 对 SetURI 返回 PAUSED_PLAYBACK，发送端以此确认
                // 设置成功；TRANSITIONING 部分 SDK 不识别会判失败
                return 'PAUSED_PLAYBACK';
              default:
                return 'STOPPED';
            }
          },
          position: () => position,
          duration: () => duration,
          volume: () => _volume,
          muted: () => _isMuted,
        ),
      );
      _dlnaName = dlnaService.deviceName;
      _dlnaRunning = dlnaService.isRunning;
      _dlnaEndpoint = dlnaService.deviceEndpoint;
    } catch (e) {
      // 把失败原因亮到设置面板：端口被占/无网卡等，用户扫不到时能自查
      _dlnaRunning = false;
      _dlnaName = '接收服务启动失败：$e';
      CastLog.write('DLNA start failed: $e');
    }
    notifyListeners();
  }

  /// 停止 DLNA 投屏接收服务（设置面板开关）
  void _stopDlna() {
    // 关服务等于设备从网络消失：正在投屏时先断开并回直播，
    // 否则对方一直显示「已连接」，本地也卡在投屏态没有出口
    if (_isCasting) unawaited(stopCastAndRestore(userInitiated: true));
    // shutdownCastLink 内部会等包发出再关
    unawaited(dlnaService.shutdownCastLink());
    _dlnaRunning = false;
    _dlnaEndpoint = '';
    notifyListeners();
  }

  /// 启动局域网 Web 管理服务
  Future<void> _startRemoteAdmin() async {
    if (remoteAdminService.isRunning) {
      _remoteAdminUrl = remoteAdminService.endpoint;
      notifyListeners();
      return;
    }
    try {
      await remoteAdminService.start(
        hooks: RemoteAdminHooks(
          getSnapshot: _remoteAdminSnapshot,
          applySnapshot: _remoteAdminApply,
          refresh: (kind) async {
            if (kind == 'epgs') {
              await refreshEpg();
            } else if (kind == 'radio') {
              await _afterRadioLibraryChanged();
            } else {
              await refreshChannels();
            }
          },
          // 电台：搜索在电脑侧发请求，手机不必能直连外网目录
          searchRadio: (q, tag) async {
            final list = await RadioDirectory.search(query: q, tag: tag);
            return list.map((e) => e.toJson()).toList();
          },
          addRadio: (m) async {
            final st = RadioStation.fromJson(m);
            if (st.id.isEmpty || st.url.isEmpty) return;
            await addRadioStation(st);
          },
          removeRadio: (id) => removeRadioStation(id),
          playRadio: (id) async {
            for (final st in RadioLibrary.items) {
              if (st.id == id) {
                await playChannel(RadioLibrary.toChannel(st));
                return;
              }
            }
          },
          selectPlaylist: (id) async {
            // 走控制器同一个入口：电台源在这里只刷电台目录，
            // 不把电视当前源顶掉（网页端和本机是同一套规则）
            await selectPlaylist(id);
          },
          restoreBuiltinRadio: () => restoreBuiltinRadio(),
          // 内置节目单：网页上「立即更新」直接让电脑端去央视网抓
          updateBuiltinEpg: () async {
            final (ok, msg) = await BuiltinEpg.refresh(force: true);
            if (ok) {
              await sourceManager.invalidateEpgCache(BuiltinEpg.sourceId);
              if (sourceManager.currentEpg?.url == BuiltinEpg.localUrl) {
                await refreshEpg();
              }
            }
            notifyListeners();
            return msg;
          },
          builtinEpgInfo: () async {
            final at = await BuiltinEpg.fetchedAt();
            return {
              'count': await BuiltinEpg.programCount(),
              'at': at?.toIso8601String(),
            };
          },
          // 内置清单（央视频道 / 电台精选）：网页上与 App 设置面板
          // 同款的更新时间 / 自动检查间隔 / 立即检查更新
          builtinInfo: () async {
            final sm = sourceManager;
            // 内置电台流的探测统计（网页显示「可用 N 路 / 不可用 M 路」）
            final rawCats = await RadioCatalog.builtinRawCategories();
            final rawChs = <Channel>[
              for (final c in rawCats) ...c.channels,
            ];
            final (alive, dead, unknown) = StreamProbe.summarize(rawChs);
            return {
              'probe': {
                'at': StreamProbe.lastProbedAt()?.toIso8601String(),
                'alive': alive,
                'dead': dead,
                'unknown': unknown,
              },
              'cctv': {
                'count': await sm.builtinCctvChannelCount(),
                'at': (await sm.getBuiltinCctvFetchedAt())?.toIso8601String(),
                'days': await sm.getBuiltinCctvIntervalDays(),
              },
              'radio': {
                'count': await sm.builtinRadioStationCount(),
                'at': (await sm.getBuiltinRadioFetchedAt())?.toIso8601String(),
                'days': await sm.getBuiltinRadioIntervalDays(),
              },
            };
          },
          updateBuiltin: (kind) async {
            final (ok, msg) = kind == 'radio'
                ? await sourceManager.updateBuiltinRadio(force: true)
                : await sourceManager.updateBuiltinCctv(force: true);
            notifyListeners();
            // 清单变了就重探一轮（后台跑，不阻塞网页的「检查更新」）
            if (ok && kind == 'radio') {
              RadioCatalog.invalidate();
              unawaited(reloadRadioCatalog());
              unawaited(probeBuiltinStreamsAfterUpdate());
            }
            return {'ok': ok, 'message': msg};
          },
          // 手动检测（扫码网页「检测可用性」按钮）：等待完成再回报
          probeBuiltin: () async {
            final (n, alive, bad) = await probeBuiltinStreams(force: true);
            final (_, dead, _) = StreamProbe.summarize(
                [for (final c in await RadioCatalog.builtinRawCategories()) ...c.channels]);
            return {
              'probed': n,
              'alive': alive,
              'dead': dead,
              'message': n == 0
                  ? '暂无需要检测的频道'
                  : '检测 $n 路：$alive 路可用，$dead 路不可用（已隐藏）',
            };
          },
          setBuiltinInterval: (kind, days) async {
            if (kind == 'radio') {
              await sourceManager.setBuiltinRadioIntervalDays(days);
            } else {
              await sourceManager.setBuiltinCctvIntervalDays(days);
            }
          },
        ),
      );
      _remoteAdminUrl = remoteAdminService.endpoint;
    } catch (_) {
      _remoteAdminUrl = '';
    }
    notifyListeners();
  }

  /// 探测结果落库后：按新的可用性重建电台目录；
  /// 若电视域的当前源正好是内置源，也一并重建电视列表。
  /// 只重建列表，不反过来触发新探测（否则会自激）
  void _onStreamProbeChanged() {
    RadioCatalog.invalidate();
    unawaited(reloadRadioCatalog());
    if (sourceManager.currentPlaylist?.type == PlaylistSourceType.builtin) {
      unawaited(refreshChannels());
    }
  }

  void _stopRemoteAdmin() {
    remoteAdminService.stop();
    _remoteAdminUrl = '';
    notifyListeners();
  }

  static bool _isRadioPlaylistId(String id) =>
      id == PlaylistSource.builtinRadioId ||
      id == PlaylistSource.radioLibraryId;

  Future<Map<String, dynamic>> _remoteAdminSnapshot() async {
    final s = settings;
    return {
      'playlists': sourceManager.playlists
          .map((e) => {
                ...e.toJson(),
                // 网页「直播源」页要滤掉电台源，靠这个标记
                'radio': _isRadioPlaylistId(e.id),
              })
          .toList(),
      'currentPlaylistId': sourceManager.currentPlaylistId,
      'epgs': sourceManager.epgs.map((e) => e.toJson()).toList(),
      'currentEpgId': sourceManager.currentEpgId,
      // 电台页：我的电台 + 内置源状态
      'radios': RadioLibrary.items.map((e) => e.toJson()).toList(),
      'radioBuiltin': {
        'id': PlaylistSource.builtinRadioId,
        'exists': sourceManager.playlists
            .any((p) => p.id == PlaylistSource.builtinRadioId),
        'current':
            sourceManager.currentPlaylistId == PlaylistSource.builtinRadioId,
      },
      // 换台跳过关键词：与设备设置面板里同一份清单（网页端可增删）
      'blacklist': ChannelBlacklist.keywords,
      // 手机端设置：与设备「设置」面板一一对应（网页里改不动的
      // 只在设备上做，这里不出现）
      'settings': {
        'showClock': s.showClock,
        'dlnaEnabled': s.dlnaEnabled,
        'dlnaRunning': _dlnaRunning,
        'dlnaName': _dlnaName,
        'alwaysOnTop': s.alwaysOnTop,
        'autoPlayNext': s.autoPlayNext,
        'autoReloadStall': s.autoReloadStall,
        'retryTimes': s.retryTimes,
        'castEndWaitSeconds': s.castEndWaitSeconds,
        'webEnabled': s.webEnabled,
        'webLegacyRender': s.webLegacyRender,
        'webHardwareAcceleration': s.webHardwareAcceleration,
        'startFullscreen': s.startFullscreen,
        'launchAtStartup': s.launchAtStartup,
        'uiScale': s.uiScale,
        'uiScaleAuto': s.uiScaleAuto,
        // 播放器页
        'preferredQuality': s.preferredQuality.name,
        'showWebNativeToggle': s.showWebNativeToggle,
        'hideUnavailableChannels': s.hideUnavailableChannels,
        // 录制相关：与设备设置面板保持一致（录制目录仅桌面端可改路径，
        // 手机浏览器不适合填路径，仍只在设备上设置）
        'reservationRecord': s.reservationRecord,
        'castRecordFullSpeed': s.castRecordFullSpeed,
        'lyricsEnabled': s.lyricsEnabled,
        // 歌词时间微调（毫秒，正 = 往后等 / 负 = 往前赶）
        'lyricsOffsetMs': s.lyricsOffsetMs,
        // 歌词简繁转换（0 = 原文，1 = 转简体，2 = 转繁体）
        'lyricsVariant': s.lyricsVariant,
        // 网页端没有引擎可用性上下文，不再暴露
        'gestureSensitivity': s.gestureSensitivity,
        'autoHideDelay': s.autoHideDelay,
        'tuneDwellMs': s.tuneDwellMs,
        'sourceTimeoutSeconds': s.sourceTimeoutSeconds,
        'bufferSeconds': s.bufferSeconds,
        'resumeLastChannel': s.resumeLastChannel,
        'closeToTray': s.closeToTray,
        'fishHotkey': s.fishHotkey,
        // 定时关闭（手机端可远程设定；到点动作 shutdown 仅桌面生效）
        'sleepActionKey': s.sleepActionKey,
        'sleepAtMs': s.sleepAtMs,
        'isDesktop': isDesktop,
        'isWindows': kIsWindowsDesktop,
      },
    };
  }

  Future<void> _remoteAdminApply(Map<String, dynamic> data) async {
    final rawPl = (data['playlists'] as List?) ?? const [];
    // 网页 persist() 发回的是整份 state，里面带着快照原样下发过的电台源；
    // 这些项只在「电台」页管理，这里必须先剥掉再回填，否则直播源槽位
    // 会吃到电台项、剩下的又被追加，一次保存就多出一批重复电台源
    final posted = rawPl
        .whereType<Map>()
        .map((m) => _normalizeRemoteItem(m.cast<String, dynamic>()))
        .where((m) =>
            m['radio'] != true &&
            !_isRadioPlaylistId((m['id'] ?? '').toString()))
        .map((m) => PlaylistSource.fromJson(m))
        .toList();
    // 双保险：同 id 只留一条（旧版本网页保存过一次的设备本地可能已攒了重复）
    final seen = <String>{};
    posted.retainWhere((p) => seen.add(p.id));
    // 网页「直播源」页只列电视源（电台在「电台」页）：保存时按原位置回填
    // 现有的电台源，否则手机点一次保存就把内置电台/我的电台删了
    final playlists = <PlaylistSource>[];
    var pi = 0;
    for (final old in sourceManager.playlists) {
      if (_isRadioPlaylistId(old.id)) {
        playlists.add(old);
      } else if (pi < posted.length) {
        playlists.add(posted[pi++]);
      }
    }
    while (pi < posted.length) {
      playlists.add(posted[pi++]);
    }
    final newPlId = data['currentPlaylistId']?.toString();
    final oldPlId = sourceManager.currentPlaylistId;
    final oldPlUrl = sourceManager.currentPlaylist?.url;
    final plExists = await sourceManager.replacePlaylists(playlists, newPlId);
    if (plExists) {
      final cur = sourceManager.currentPlaylist!;
      if (cur.id != oldPlId || cur.url != oldPlUrl) {
        await refreshChannels();
      }
    } else if (oldPlId != null) {
      // 当前源被删除：清空频道
      _categories = [];
      _currentChannel = null;
      notifyListeners();
    }

    final rawEpg = (data['epgs'] as List?) ?? const [];
    final epgs = rawEpg
        .whereType<Map>()
        .map((m) =>
            EpgSource.fromJson(_normalizeRemoteItem(m.cast<String, dynamic>())))
        .toList();
    final newEpgId = data['currentEpgId']?.toString();
    final oldEpgId = sourceManager.currentEpgId;
    await sourceManager.replaceEpgs(epgs, newEpgId);
    if (sourceManager.currentEpg != null &&
        sourceManager.currentEpgId != oldEpgId) {
      await refreshEpg();
    }

    // 设置项（settings 段缺省时跳过，兼容旧版页面的请求）
    final rawSettings = data['settings'];
    if (rawSettings is Map) {
      bool? rb(String key) =>
          rawSettings[key] is bool ? rawSettings[key] as bool : null;
      int? ri(String key) {
        final v = rawSettings[key];
        if (v is num) return v.toInt();
        if (v is String) return int.tryParse(v);
        return null;
      }

      double? rd(String key) {
        final v = rawSettings[key];
        if (v is num) return v.toDouble();
        if (v is String) return double.tryParse(v);
        return null;
      }

      String? rs(String key) =>
          rawSettings[key] is String ? rawSettings[key] as String : null;

      final cur = _settings;

      // 时钟走独立通道，避免整棵播放树重建（见 setShowClock 注释）
      final clock = rb('showClock');
      if (clock != null && clock != cur.showClock) {
        setShowClock(clock);
      }
      // 旧版播放内核字段：已废弃（视频/电台统一 MDK），忽略远端传来的值
      VideoQuality? quality;
      final qName = rs('preferredQuality');
      for (final v in VideoQuality.values) {
        if (v.name == qName) quality = v;
      }

      final dlna = rb('dlnaEnabled') ?? cur.dlnaEnabled;
      final autoPlayNext = rb('autoPlayNext') ?? cur.autoPlayNext;
      final autoReloadStall = rb('autoReloadStall') ?? cur.autoReloadStall;
      final webEnabled = rb('webEnabled') ?? cur.webEnabled;
      final webLegacyRender =
          rb('webLegacyRender') ?? cur.webLegacyRender;
      final webHardwareAcceleration =
          rb('webHardwareAcceleration') ?? cur.webHardwareAcceleration;
      final webNative =
          rb('showWebNativeToggle') ?? cur.showWebNativeToggle;
      final hideUnavailable =
          rb('hideUnavailableChannels') ?? cur.hideUnavailableChannels;
      final reservationRecord =
          rb('reservationRecord') ?? cur.reservationRecord;
      final castRecordFullSpeed =
          rb('castRecordFullSpeed') ?? cur.castRecordFullSpeed;
      final lyricsEnabled = rb('lyricsEnabled') ?? cur.lyricsEnabled;
      int lyricsOffset = cur.lyricsOffsetMs;
      final loRaw = ri('lyricsOffsetMs');
      if (loRaw != null) lyricsOffset = loRaw.clamp(-120000, 120000);
      int lyricsVariant = cur.lyricsVariant;
      final lvRaw = ri('lyricsVariant');
      if (lvRaw != null) lyricsVariant = lvRaw.clamp(0, 2);
      final uiScaleAuto = rb('uiScaleAuto') ?? cur.uiScaleAuto;
      final resumeLast = rb('resumeLastChannel') ?? cur.resumeLastChannel;
      final closeToTray = kIsWindowsDesktop
          ? (rb('closeToTray') ?? cur.closeToTray)
          : cur.closeToTray;
      final fishHotkey = kIsWindowsDesktop
          ? (rb('fishHotkey') ?? cur.fishHotkey)
          : cur.fishHotkey;
      double uiScale = cur.uiScale;
      final uiRaw = rd('uiScale');
      if (uiRaw != null) uiScale = uiRaw.clamp(0.8, 3.0);
      double gesture = cur.gestureSensitivity;
      final gRaw = rd('gestureSensitivity');
      if (gRaw != null) gesture = gRaw.clamp(0.5, 2.0);
      int autoHide = cur.autoHideDelay;
      final ahRaw = ri('autoHideDelay');
      if (ahRaw != null) autoHide = ahRaw.clamp(1000, 10000);
      int tuneDwell = cur.tuneDwellMs;
      final tdRaw = ri('tuneDwellMs');
      if (tdRaw != null &&
          const {500, 800, 1200, 2000, 2500, 3000}.contains(tdRaw)) {
        tuneDwell = tdRaw;
      }
      int sourceTimeout = cur.sourceTimeoutSeconds;
      final soRaw = ri('sourceTimeoutSeconds');
      if (soRaw != null && soRaw >= 5 && soRaw <= 30) {
        sourceTimeout = soRaw;
      }
      int buffer = cur.bufferSeconds;
      final bufRaw = ri('bufferSeconds');
      if (bufRaw != null && const {5, 10, 20, 30}.contains(bufRaw)) {
        buffer = bufRaw;
      }
      // 数值型选项：只接受界面提供的档位，防止旧/异常页面写入非法值
      int retryTimes = cur.retryTimes;
      final rt = ri('retryTimes');
      if (rt != null && const {3, 5, 10}.contains(rt)) {
        retryTimes = rt;
      }
      int castEndWait = cur.castEndWaitSeconds;
      final ce = ri('castEndWaitSeconds');
      if (ce != null && const {-1, 0, 60, 300, 600}.contains(ce)) {
        castEndWait = ce;
      }
      final startFullscreen = rb('startFullscreen') ?? cur.startFullscreen;
      final alwaysOnTop =
          isDesktop ? (rb('alwaysOnTop') ?? cur.alwaysOnTop) : cur.alwaysOnTop;
      final launchAtStartup = isDesktop
          ? (rb('launchAtStartup') ?? cur.launchAtStartup)
          : cur.launchAtStartup;
      // 定时关闭：手机端也能设定/取消。动作先落，再按目标时刻重装定时器
      final sleepKeyRaw = rawSettings['sleepActionKey'];
      if (sleepKeyRaw is String &&
          const {'pause', 'exit', 'shutdown'}.contains(sleepKeyRaw) &&
          sleepKeyRaw != cur.sleepActionKey) {
        final act = sleepKeyRaw == 'exit'
            ? SleepAction.exit
            : sleepKeyRaw == 'shutdown'
                ? SleepAction.shutdown
                : SleepAction.pause;
        setSleepAction(act);
      }
      final sleepAtRaw = rawSettings['sleepAtMs'];
      if (sleepAtRaw is num) {
        final ms = sleepAtRaw.toInt();
        if (ms != _settings.sleepAtMs) {
          await setSleepAt(
            ms <= 0 ? null : DateTime.fromMillisecondsSinceEpoch(ms),
          );
        }
      }
      if (dlna != _settings.dlnaEnabled ||
          autoPlayNext != _settings.autoPlayNext ||
          autoReloadStall != _settings.autoReloadStall ||
          webEnabled != _settings.webEnabled ||
          webLegacyRender != _settings.webLegacyRender ||
          webHardwareAcceleration != _settings.webHardwareAcceleration ||
          webNative != _settings.showWebNativeToggle ||
          hideUnavailable != _settings.hideUnavailableChannels ||
          reservationRecord != _settings.reservationRecord ||
          castRecordFullSpeed != _settings.castRecordFullSpeed ||
          lyricsEnabled != _settings.lyricsEnabled ||
          lyricsOffset != _settings.lyricsOffsetMs ||
          lyricsVariant != _settings.lyricsVariant ||
          retryTimes != _settings.retryTimes ||
          castEndWait != _settings.castEndWaitSeconds ||
          uiScaleAuto != _settings.uiScaleAuto ||
          uiScale != _settings.uiScale ||
          startFullscreen != _settings.startFullscreen ||
          alwaysOnTop != _settings.alwaysOnTop ||
          launchAtStartup != _settings.launchAtStartup ||
          resumeLast != _settings.resumeLastChannel ||
          closeToTray != _settings.closeToTray ||
          fishHotkey != _settings.fishHotkey ||
          gesture != _settings.gestureSensitivity ||
          autoHide != _settings.autoHideDelay ||
          sourceTimeout != _settings.sourceTimeoutSeconds ||
          buffer != _settings.bufferSeconds ||
          (quality != null && quality != _settings.preferredQuality)) {
        // 用 _settings 而非 cur：上面的定时关闭/内核切换可能已经改过设置
        // 对象，拿旧快照 copyWith 会把刚写入的 sleep* 覆盖回去
        updateSettings(_settings.copyWith(
          dlnaEnabled: dlna,
          autoPlayNext: autoPlayNext,
          autoReloadStall: autoReloadStall,
          webEnabled: webEnabled,
          webLegacyRender: webLegacyRender,
          webHardwareAcceleration: webHardwareAcceleration,
          showWebNativeToggle: webNative,
          hideUnavailableChannels: hideUnavailable,
          reservationRecord: reservationRecord,
          castRecordFullSpeed: castRecordFullSpeed,
          lyricsEnabled: lyricsEnabled,
          lyricsOffsetMs: lyricsOffset,
          lyricsVariant: lyricsVariant,
          retryTimes: retryTimes,
          castEndWaitSeconds: castEndWait,
          uiScaleAuto: uiScaleAuto,
          uiScale: uiScale,
          startFullscreen: startFullscreen,
          alwaysOnTop: alwaysOnTop,
          launchAtStartup: launchAtStartup,
          resumeLastChannel: resumeLast,
          closeToTray: closeToTray,
          fishHotkey: fishHotkey,
          gestureSensitivity: gesture,
          autoHideDelay: autoHide,
          tuneDwellMs: tuneDwell,
          sourceTimeoutSeconds: sourceTimeout,
          bufferSeconds: buffer,
          preferredQuality: quality,
        ));
      }
    }
    // 换台跳过关键词：网页端发回整份清单（已小写、有序），有变化才落库
    final rawBlacklist = data['blacklist'];
    if (rawBlacklist is List) {
      await ChannelBlacklist.ensure();
      final next = <String>[];
      for (final e in rawBlacklist) {
        if (e is! String) continue;
        final k = e.trim().toLowerCase();
        if (k.isNotEmpty && !next.contains(k)) next.add(k);
      }
      final curKeys = ChannelBlacklist.keywords;
      if (next.length != curKeys.length ||
          !next.every((k) => curKeys.contains(k))) {
        await ChannelBlacklist.clear();
        for (final k in next) {
          await ChannelBlacklist.add(k);
        }
      }
    }
    notifyListeners();
  }

  /// 手机端新建项可能缺少 addedAt 等字段，补默认值
  Map<String, dynamic> _normalizeRemoteItem(Map<String, dynamic> j) {
    if (j['id'] is! String || (j['id'] as String).isEmpty) {
      j['id'] = DateTime.now().millisecondsSinceEpoch.toString();
    }
    if (j['name'] is! String) j['name'] = '未命名';
    if (j['url'] is! String) j['url'] = '';
    if (j['type'] is! String) j['type'] = 'url';
    if (j['format'] is! String) j['format'] = 'unknown';
    if (j['addedAt'] is! String) {
      j['addedAt'] = DateTime.now().toIso8601String();
    }
    return j;
  }

  /// 播放投屏推送的 URL（记录投屏前频道用于断开恢复）
  Future<void> playCastUrl(String url, String title) async {
    // NewBox/TVBox 的 JS 源常把「播放必须带的请求头」拼在 URL 尾部：
    //   http://host/a.m3u8;{User-Agent@okhttp/3.14||Referer@https://...}
    // DLNA 协议只传一个裸地址，手机端自己播放时用的 UA/Referer 不会跟过来；
    // 不剥掉这段后缀，地址本身就非法，剥了但不设头又会被源站防盗链拦下
    // （表现就是手机能放、投到本机黑屏不出画面）。
    var castUa = '';
    var castReferer = '';
    final hdrIdx = url.indexOf(';{');
    if (hdrIdx > 0 && url.trimRight().endsWith('}')) {
      final raw = url.substring(hdrIdx + 2).trimRight();
      for (final kv in raw.substring(0, raw.length - 1).split('||')) {
        final at = kv.indexOf('@');
        if (at <= 0) continue;
        final k = kv.substring(0, at).trim().toLowerCase();
        final v = kv.substring(at + 1).trim();
        if (k == 'user-agent') castUa = v;
        if (k == 'referer') castReferer = v;
      }
      url = url.substring(0, hdrIdx);
      CastLog.write('cast hdr suffix ua=${castUa.isNotEmpty ? 1 : 0} '
          'referer=${castReferer.isNotEmpty ? 1 : 0}');
    }
    // 互斥：刚结束投屏回到本地播放时，发送端若重连/重推，直接拒掉，
    // 绝不允许投屏再次盖在直播/网页上（否则两路声音并存）。
    final suppressUntil = _castSuppressUntil;
    if (suppressUntil != null && DateTime.now().isBefore(suppressUntil)) {
      final sameUrl = _lastCastUrl != null && url == _lastCastUrl;
      final sameTitle = _lastCastTitle != null && title == _lastCastTitle;
      if (sameUrl || sameTitle) {
        CastLog.write('cast play REJECTED (cooldown, same cast): $title');
        dlnaService.clearCurrentMedia();
        dlnaService.kickCastClients(forceByebye: true);
        return;
      }
    }
    _castSuppressUntil = null;
    _lastCastUrl = url;
    _lastCastTitle = title;
    // 正在等待画面里来了新投屏：直接接上，链路保持，不能断开
    _clearCastWait(notifyPeer: false);
    // 紧接 Stop 到达的新投屏：取消挂起的"恢复上次频道"和"播完兜底"
    _castRestoreTimer?.cancel();
    _castRestoreTimer = null;
    _castEndedTimer?.cancel();
    _castEndedTimer = null;
    // 幂等：投屏进行中且 URL 与当前源完全相同（抖音等乐播 SDK 在等待
    // 确认窗口内会 Stop+SetURI+Play 反复推送同一地址），不重建播放器。
    // 单 controller 模型下重复 dispose+initialize：① dispose 遇到内核
    // 繁忙超时放弃 → 孤儿内核继续播放出声（双声音）；② 正在进行的
    // initialize 被打断（投屏自动退出）。Macast 的 mpv 单实例换源无此代价，
    // 我们以"同 URL 忽略重载"对齐其行为。
    if (_isCasting &&
        _currentChannel != null &&
        _currentChannel!.streamUrls.isNotEmpty &&
        _sourceIndex >= 0 &&
        _sourceIndex < _currentChannel!.streamUrls.length &&
        _currentChannel!.streamUrls[_sourceIndex] == url) {
      CastLog.write('cast play SAME URL ignored: $title');
      return;
    }
    // 新投屏：上一次挂起的续播 Seek 已无意义
    _castPendingSeek = null;
    _castPendingSeekAt = null;
    // 换投屏内容：上一段录制收尾保存，新内容由用户重新点录制
    await _stopRecordingIfAny('切换投屏');
    // 投屏意味着离开电台：电台录音是独立连接，也要收尾
    if (RadioRecorder.isRecording) {
      _reservationRecActive = false;
      _reservationRecordTimer?.cancel();
      _reservationRecordTimer = null;
      final p = await RadioRecorder.stop();
      if (p != null) OsdBus.show('录音已保存（切换投屏）', icon: Icons.mic);
    }
    CastLog.write('cast play url: $title');
    // 诊断：记录 URL 类型与 host（不落完整 URL 里的鉴权参数）
    try {
      final u = Uri.parse(url);
      final lu = url.toLowerCase();
      CastLog.write('cast url host=${u.host} '
          'isHls=${lu.contains('.m3u8') || lu.contains('.m3u')} '
          'len=${url.length}');
    } catch (_) {}
    // 只记录「真实播放的台」。投屏占位频道不覆盖既有记忆——
    // 连投多次时恢复目标始终是投屏前那台直播/电台。
    final cur = _currentChannel;
    if (cur != null && !cur.id.startsWith('__dlna_cast__')) {
      _preCastChannel = cur;
    }
    _castGen++;
    CastLog.write('cast gen=$_castGen restore='
        '${_preCastChannel?.name ?? "(none)"}');
    _isCasting = true;
    // 重置卡顿看门狗
    _watchPosMs = -1;
    _watchAdvanceAt = null;
    _stallNudged = false;
    _castReinitDone = false;
    _bufferingSince = null;
    _lastBufferedEndMs = -1;
    _lastGoodPosMs = -1;
    _seekFallbackUsed = false;
    _noVideoSince = null;
    _castInitRetried = false;
    final cast = Channel(
      id: '__dlna_cast__',
      name: title.isEmpty ? 'DLNA 投屏' : title,
      streamUrls: [url],
      categoryId: 'dlna',
      userAgent: castUa,
      httpReferer: castReferer,
    );
    await playChannel(cast);
  }

  /// 投屏端停止：延迟 800ms 再恢复。
  /// 发送端换片信令通常是 Stop→(几十毫秒)→SetAVTransportURI→Play，
  /// 立即恢复会让"恢复直播"与"新投屏"两路 initialize 并发，迟到的直播流
  /// 初始化会覆盖点播（进度条消失、假重试、有声无画的根因）。
  /// [peerStop] 为 true 表示停止来自投屏发送端主动发的 Stop 指令
  /// （手机/B站点了停止/断开）：对方明确要结束，直接恢复直播，不进等待态。
  /// 与 [userInitiated] 的区别：不立刻 kickCastClients（对方已停），但保留
  /// 800ms 防抖（连播 Stop→SetURI 保护）；等待态 willWait 为 false。
  Future<void> stopCastAndRestore(
      {bool userInitiated = false, bool peerStop = false}) async {
    if (!_isCasting) return;
    // 互斥：停止投屏的指令一到，先把投屏音频掐掉，别让恢复前的空窗
    // （或发送端反复 Stop→SetURI 的间隙）一直出声。
    try {
      await _videoController?.pause();
    } catch (_) {}
    // 手动断开：立刻把断开信号发出去，不等 800ms 防抖。
    // 防抖窗口是留给「发送端 Stop→几十毫秒→SetURI→Play」连播的，
    // 用户主动点断开没有后续动作，等 800ms 只会让手机端慢半拍还显示
    // 投屏中；恢复直播仍走下面的延迟，避免和连播的新投屏抢内核。
    if (userInitiated) dlnaService.kickCastClients();
    // 恢复延迟已在途：保持原 timer，不取消/重置。
    // 看门狗或重复点击若不断重置这个 timer，会导致几十秒无法真正断开
    if (_castRestoreTimer != null) return;
    final gen = _castGen;
    _castEndedTimer?.cancel();
    _castEndedTimer = null;
    _castRestoreTimer = Timer(const Duration(milliseconds: 800), () {
      _castRestoreTimer = null;
      // 800ms 内又来了一次投屏（连播的 Stop→SetURI）：这次停止属于上一轮，
      // 不能把新投屏当成本地已停——否则会清掉投屏态、把新片打断
      if (gen != _castGen) {
        CastLog.write('cast stop superseded gen=$gen now=$_castGen');
        return;
      }
      _doStopCastAndRestore(
          userInitiated: userInitiated, peerStop: peerStop);
    });
  }

  /// 投屏端断开/停止后的实际恢复逻辑。
  ///
  /// [userInitiated] 为用户主动断开（返回键两次 / 点断开按钮）：
  /// 手动断开是明确意图，直接回直播，不再进入等待画面。
  ///
  /// [peerStop] 为发送端主动发的 Stop 指令（手机/B站点了停止）：
  /// 也是明确要结束，直接回直播，不进入等待态。等待只留给「本地自然
  /// 播完 ended」那条路径——那是在等下一集连播。
  Future<void> _doStopCastAndRestore(
      {bool userInitiated = false, bool peerStop = false}) async {
    if (!_isCasting) return;
    // 投屏结束先把流级录制收尾（最后分片/文件尾落盘）
    await _stopRecordingIfAny(userInitiated
        ? '手动断开投屏'
        : peerStop
            ? '投屏端主动断开'
            : '投屏结束');
    final wait = _settings.castEndWaitSeconds;
    // 只有「本地播完 ended 超时」才可能等待：userInitiated 和 peerStop
    // 都是明确的结束意图，一律不等待。
    final willWait = !userInitiated && !peerStop && (wait < 0 || wait > 0);
    // 关键：只有**真断开**才把 _isCasting 置 false。
    // 等待连播期间 socket 还连着（手机端显示投屏中），_isCasting 必须保持
    // true，这样底栏「断开投屏」按钮才会继续亮——用户说的"只要连接着钮就亮"
    // 就是指这个语义。willWait=false 时无论是用户主动断、投屏端主动断、
    // 还是倒计时走完，都要在这里置 false 并发断开信号（规范必须做到）。
    if (willWait) {
      // 等待连播期间**不能断开投屏链路**：手机那边还连着，下一集就是
      // 它接着推过来的。这里只清「当前媒体」（轮询会看到已停止），
      // 不发 SSDP byebye、不杀 GENA 订阅，设备一直在线等下一次投屏。
      // _isCasting 保持 true —— 底栏断开按钮继续亮着，用户随时能手动断
      dlnaService.clearCurrentMedia();
    } else {
      // 真断开：无论是用户主动点、投屏端主动断、还是倒计时走完。
      // 必须发 kickCastClients() 让投屏端收到断开信号（规范）
      _isCasting = false;
      dlnaService.kickCastClients();
      // 互斥锁：真断开后进入冷却期，期间拒绝发送端的重连/残留投屏。
      _castSuppressUntil = DateTime.now().add(_castSuppressWindow);
    }
    // 录制/播放器状态清理：真断开和等待都要做
    _watchPosMs = -1;
    _watchAdvanceAt = null;
    _castPendingSeek = null;
    _castPendingSeekAt = null;
    unawaited(CastStreamProxy.instance.stop());
    // 注意：**不在这里把 _preCastChannel 置 null**。
    // 它记的是「最后一次真实播放的台」，投屏可以连投很多次，每次都要能
    // 回到同一个直播；旧代码在这里取走即清，第二次投屏时当前频道已是
    // 占位频道、`??=` 记不回来，等待超时就"没有可恢复的台"→ 请选择频道。
    final restore = _preCastChannel;
    CastLog.write('cast stop gen=$_castGen restore='
        '${restore?.name ?? "(none)"} user=$userInitiated '
        'peer=$peerStop wait=$willWait');
    if (willWait) {
      _pendingRestoreChannel = restore;
      await _disposeVideoController();
      _syncWakelock();
      _state = PlayerState.idle;
      _enterCastWait(wait);
      return;
    }
    if (restore != null) {
      await playChannel(restore);
    } else {
      await _disposeVideoController();
      _syncWakelock();
      _state = PlayerState.idle;
      notifyListeners();
    }
  }

  /// 进入「正在等待投屏」。seconds<0 = 一直等待。
  void _enterCastWait(int seconds) {
    _castWaitTimer?.cancel();
    _sleepTimer?.cancel();
    _sleepTickTimer?.cancel();
    _castWaiting = true;
    _castWaitRemain = seconds;
    if (seconds > 0) {
      _castWaitTimer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (!_castWaiting) {
          t.cancel();
          return;
        }
        _castWaitRemain--;
        if (_castWaitRemain <= 0) {
          t.cancel();
          _castWaitTimer = null;
          _exitCastWait();
        } else {
          notifyListeners();
        }
      });
    }
    notifyListeners();
  }

  /// 退出等待并回到投屏前的频道（超时、双击返回都走这里）
  Future<void> _exitCastWait() async {
    _castWaitTimer?.cancel();
    _castWaitTimer = null;
    if (!_castWaiting) return;
    // 恢复目标双保险：等待期内记下的优先，其次用「最后一次真实播放的台」。
    // 等待期间任何一次 playChannel 都会调 _clearCastWait() 把 pending 清掉，
    // 只靠 pending 会出现"明明有台可回却说没有"。
    final restore = _pendingRestoreChannel ?? _preCastChannel;
    // 离开等待态 = 不再等连播：按用户口径，必须主动告诉发送端断开。
    // 等待期设备一直在广播、当前媒体为空，所以要强制 byebye。
    _clearCastWait();
    CastLog.write('cast wait exit restore=${restore?.name ?? "(none)"}');
    if (restore != null) {
      for (var attempt = 1; attempt <= 2; attempt++) {
        try {
          await playChannel(restore);
          CastLog.write('cast wait restore ok attempt=$attempt');
          return;
        } catch (e) {
          CastLog.write('cast wait restore fail attempt=$attempt err=$e');
          if (attempt == 1) {
            await Future<void>.delayed(const Duration(seconds: 1));
          }
        }
      }
      // 两次都没回去：明确告诉用户，不要留一块空白待选台让人猜
      OsdBus.show('原频道已失效，请重新选择', icon: Icons.live_tv);
    }
    _state = PlayerState.idle;
    notifyListeners();
  }

  /// 界面用：等待画面双击返回 → 立刻回直播
  Future<void> cancelCastWaitAndRestore() => _exitCastWait();

  /// 新投屏进来：清掉等待态（不恢复旧频道，由 playCastUrl 接管）。
  /// [notifyPeer] 为 false 表示链路马上要继续用（新投屏），不能断开；
  /// 这种情况下也不碰 _isCasting（本来就是 true，保持连接态）。
  void _clearCastWait({bool notifyPeer = true}) {
    if (!_castWaiting) return;
    if (notifyPeer) {
      // 离开等待（回直播/切台/断开）：等待期设备一直在广播、当前媒体为空，
      // 只有强制 byebye 才能让发送端清掉「投屏中」
      dlnaService.kickCastClients(forceByebye: true);
      // 真断开：底栏断开按钮必须消失
      _isCasting = false;
    }
    // notifyPeer=false 时不动 _isCasting——playCastUrl 马上会置回 true
    // （新投屏连上 = 继续连接态，按钮继续亮）
    _castWaitTimer?.cancel();
    _castWaitTimer = null;
    _castWaiting = false;
    _castWaitRemain = 0;
    _pendingRestoreChannel = null;
  }

  /// 预约触发回调 - 自动切换/录制
  Future<void> _onReservationTriggered(ProgramReservation r) async {
    Channel? channel;
    // 已存在的频道（用于拿到电台标记、UA/Referer：预约记录只存地址）
    final known = _resolveReservationChannel(r) ?? _findInRadioCatalog(r.channelId);
    if (r.autoSwitch ||
        ((r.autoRecord || _settings.reservationRecord) && canCapture)) {
      // 优先使用预约时记录的播放地址直接播放（不依赖当前播放列表）
      if (r.streamUrls.isNotEmpty) {
        channel = Channel(
          id: r.channelId,
          name: r.channelName.isNotEmpty ? r.channelName : r.programTitle,
          logoUrl: r.logoUrl,
          streamUrls: r.streamUrls,
          categoryId: '',
          tvgId: r.tvgId,
          tvgName: r.tvgName,
          userAgent: known?.userAgent ?? '',
          httpReferer: known?.httpReferer ?? '',
          channelType: known?.channelType ?? ChannelType.tv,
        );
      } else {
        // 兼容旧预约记录：按 ID/tvgId/名称从当前播放列表反查
        channel = known;
      }
    }
    if (r.autoSwitch && channel != null) {
      await playChannel(channel);
    }
    // 自动录制：单条预约勾了「自动录制」，或设置里开了「预约到点自动录音」
    if ((r.autoRecord || _settings.reservationRecord) &&
        canCapture &&
        channel != null) {
      // 保证录制针对的是预约频道
      if (_currentChannel?.id != channel.id) {
        await playChannel(channel);
      }
      await _startReservationRecording(channel, r);
    }
    notifyListeners();
  }

  /// 预约自动录制/录音是否由本次预约发起（用于到点收尾，
  /// 避免误停用户手动开始的录制）
  bool _reservationRecActive = false;
  Timer? _reservationRecordTimer;

  Future<void> _startReservationRecording(
      Channel channel, ProgramReservation r) async {
    // 上一条预约还没收尾：先收掉，避免两条预约共用一个文件
    if (_reservationRecActive) {
      await _stopReservationRecording(silent: true);
    }
    if (channel.isRadio) {
      if (RadioRecorder.isRecording) return;
      final err = await RadioRecorder.start(
        url: channel.streamUrl,
        name: ChannelAlias.displayName(channel),
        userAgent: channel.userAgent,
        referer: channel.httpReferer,
      );
      if (err != null) {
        OsdBus.show(
          err == 'hls' ? '预约录音失败：DASH/M3U 列表不支持' : '预约录音失败：流不可直连',
          icon: Icons.error_outline,
        );
        return;
      }
      _reservationRecActive = true;
    } else {
      if (_isRecording) return;
      final ok = await startRecording();
      if (!ok) {
        OsdBus.show(_lastError ?? '预约录制启动失败', icon: Icons.videocam_off);
        return;
      }
      _reservationRecActive = true;
    }
    OsdBus.show('预约${channel.isRadio ? '录音' : '录制'}已开始：${channel.name}',
        icon: Icons.fiber_manual_record);
    // 到节目结束自动收尾；节目已快结束（<1 分钟）也给 1 分钟
    final dur = r.endTime.difference(DateTime.now());
    _reservationRecordTimer?.cancel();
    _reservationRecordTimer = Timer(
      dur.isNegative ? const Duration(minutes: 1) : dur,
      () => unawaited(_stopReservationRecording()),
    );
  }

  /// 收尾预约录制（silent = 被下一条预约顶掉时不弹「已保存」）
  Future<void> _stopReservationRecording({bool silent = false}) async {
    _reservationRecordTimer?.cancel();
    _reservationRecordTimer = null;
    if (!_reservationRecActive) return;
    _reservationRecActive = false;
    if (RadioRecorder.isRecording) {
      final path = await RadioRecorder.stop();
      notifyListeners();
      if (path != null && !silent) {
        OsdBus.show('预约录音已保存：${path.split(RegExp(r'[\\/]')).last}',
            icon: Icons.check_circle_outline);
      }
    } else if (_isRecording) {
      final path = await stopRecording();
      if (path != null && !silent) {
        OsdBus.show('预约录制已保存', icon: Icons.videocam);
      }
    }
  }

  /// 解析预约对应的频道：先按播放列表频道 ID 精确查找，
  /// 失败则兼容旧数据（存的是 EPG 频道 ID）按 tvgId/名称匹配
  Channel? _resolveReservationChannel(ProgramReservation r) {
    final byId = _findChannelById(r.channelId);
    if (byId != null) return byId;
    // tvgId 精确匹配
    for (final cat in _categories) {
      for (final ch in cat.channels) {
        if (ch.tvgId.isNotEmpty && ch.tvgId == r.channelId) return ch;
      }
    }
    // 名称模糊匹配（EPG 频道 ID 或预约记录的频道名）
    for (final key in [r.channelId, r.channelName]) {
      final lower = key.toLowerCase();
      if (lower.isEmpty) continue;
      for (final cat in _categories) {
        for (final ch in cat.channels) {
          if (ch.tvgName.isNotEmpty && ch.tvgName.toLowerCase() == lower) {
            return ch;
          }
          final name = ch.name.toLowerCase();
          if (name.contains(lower) || lower.contains(name)) {
            return ch;
          }
        }
      }
    }
    return null;
  }

  Channel? _findChannelById(String channelId) {
    for (final cat in _categories) {
      for (final ch in cat.channels) {
        if (ch.id == channelId) return ch;
      }
    }
    return null;
  }

  /// 是否用 App 内遮罩调亮度（不调用原生接口）。
  ///
  /// 只有 Windows 需要：原生 gamma ramp 在台式机/外接显示器上普遍无效，
  /// 调了没反应，改由播放页黑色遮罩压暗画面。
  ///
  /// Android / iOS 仍走原生「窗口亮度」`setApplicationScreenBrightness`：
  /// 它只改本 App 窗口的显示亮度（0.0~1.0 对应屏幕硬件全亮度范围，能比
  /// 系统自动亮度更亮），窗口销毁/退出后自动恢复原来的系统亮度，不改系统
  /// 设置、也不影响其它应用——正是视频 App 的通行做法。
  bool get _useAppInternalBrightness =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  /// 初始化程序内音量和亮度。
  ///
  /// 亮度/音量都沿用上次 App 内调过的值（首次启动为 100%）：用户按自己的
  /// 习惯调好一次后，重启、换台都保持同一个档位，不必每次重新拨。
  /// 只读写 App 内亮度和增益，**不写系统音量**——系统音量是用户其它程序
  /// 共用的总闸，不该被本程序代改。
  Future<void> _initSystemValues() async {
    _brightness = (_lastBrightness ?? 1.0).clamp(0.0, 1.0);
    _volume = (_lastVolume ?? 1.0).clamp(0.0, 1.0);
    // Windows 用遮罩，不写原生亮度；Android/iOS 启动即应用记住的窗口亮度
    if (!_useAppInternalBrightness) {
      try {
        await ScreenBrightness.instance
            .setApplicationScreenBrightness(_brightness);
      } catch (_) {}
    }
    // 只读系统音量做提示，不做写入：系统被静音时 App 内增益调多大都
    // 没声，提示一句就够，改不改系统音量由用户自己决定
    try {
      final vol = await VolumeController.instance.getVolume();
      if (vol <= 0.01 && _volume > 0.01) {
        OsdBus.show('系统音量为 0，可能没有声音', icon: Icons.volume_off);
      }
    } catch (_) {}
    // 正常时序下播放器创建晚于这里；若控制器已经先建起，立即补上
    // 记住的程序内增益，避免沿用内核创建时的默认值。
    if (_videoController != null && !_webPageActive) {
      try {
        await _videoController?.setVolume(_volume);
      } catch (_) {}
    }
    notifyListeners();
  }

  // ==================== 频道加载 ====================

  /// 刷新当前播放列表的频道
  Future<void> refreshChannels() async {
    _isLoadingPlaylist = true;
    _lastError = null;
    notifyListeners();
    try {
      _categories = await sourceManager.loadChannels();
    } catch (e) {
      _lastError = '加载频道列表失败: $e';
    } finally {
      _isLoadingPlaylist = false;
      // 电视源换了：电台目录里的「电视伴音」要按新频道重匹配
      if (_radioCatalogLoaded) _refreshRadioCatalog();
      _rebindResumedChannel();
      notifyListeners();
    }
  }

  /// 播放列表加载完成后，把恢复播放用的临时频道对象重绑到列表真身。
  ///
  /// 开机恢复时列表多半还没加载完，`_resolveLastChannel` 会用记录的
  /// 地址构造一个临时 Channel 开播。这个对象不在任何分类里：
  /// 序号显示 "--"、上下键相邻频道也对不上。列表就绪后按 ID（再按
  /// 名字）找回同一频道替换之；找不到就保持原样不动。
  /// （2.2.2 已修过，基线重建时漏带 → 2.3.7 补回）
  void _rebindResumedChannel() {
    final cur = _currentChannel;
    if (cur == null || _categories.isEmpty) return;
    final all = [for (final cat in _categories) ...cat.channels];
    Channel? found;
    for (final c in all) {
      if (c.id == cur.id) {
        found = c;
        break;
      }
    }
    if (found == null && cur.name.isNotEmpty) {
      for (final c in all) {
        if (c.name == cur.name) {
          found = c;
          break;
        }
      }
    }
    if (found == null || identical(found, cur)) return;
    _currentChannel = found;
    if (_sourceIndex >= found.streamUrls.length) _sourceIndex = 0;
  }

  /// 跨天检查：缓存是昨天抓的（或更早）就重抓内置节目单。
  ///
  /// 只有「内置节目单」是当前 EPG 时才值得跑；用户自己加的 xmltv 源
  /// 有自己的刷新策略，这里不插手。
  Future<void> _refreshEpgIfNewDay() async {
    if (sourceManager.currentEpg?.url != BuiltinEpg.localUrl) return;
    final at = await BuiltinEpg.fetchedAt();
    if (at == null) return;
    final now = DateTime.now();
    final today = '${now.year}${now.month}${now.day}';
    if (at.year == now.year && at.month == now.month && at.day == now.day) {
      return;
    }
    if (_epgDayChecked == today) return;
    _epgDayChecked = today;
    final (ok, _) = await BuiltinEpg.refresh(force: true);
    if (!ok) return;
    await sourceManager.invalidateEpgCache(BuiltinEpg.sourceId);
    await refreshEpg();
  }

  /// 刷新 EPG 数据。
  /// - 当前 EPG 可用（缓存新鲜或联网成功）→ 正常返回；
  /// - 当前 EPG 彻底失败且还有其他 EPG 源 → 依次尝试，成功一个就
  ///   自动切为当前源并保存；
  /// - 全部失败 → 保持空，记录错误。
  Future<void> refreshEpg() async {
    _isLoadingEpg = true;
    notifyListeners();
    try {
      await sourceManager.loadEpg();
    } catch (e) {
      _lastError = '加载 EPG 失败: $e';

      // 默认 EPG 挂了：循环其他源，成功一个就自动切换
      final epgs = sourceManager.epgs;
      if (epgs.length > 1) {
        final curId = sourceManager.currentEpgId;
        for (final alt in epgs) {
          if (alt.id == curId) continue;
          try {
            await sourceManager.selectEpg(alt.id);
            await sourceManager.loadEpg();
            _lastError = '';
            // 切换了源，通知 UI 并持久化
            notifyListeners();
            break;
          } catch (_) {
            // 继续试下一个
          }
        }
      }
    } finally {
      _isLoadingEpg = false;
      notifyListeners();
    }
  }

  // ==================== 播放控制 ====================

  /// 当前播放源索引（同名频道合并后有多个源）
  int _sourceIndex = 0;
  int get sourceIndex => _sourceIndex;
  int get sourceCount => _currentChannel?.streamUrls.length ?? 0;
  // 网页频道前台时恒 true：此时切源键映射为清晰度循环切换
  bool get hasPrevSource => _webPageActive || _sourceIndex > 0;
  bool get hasNextSource => _webPageActive || _sourceIndex < sourceCount - 1;

  /// 蜻蜓 FM 的 `lhttp*.qtfm.cn/live/<id>/Nk.mp3` 被限速到约 1KB/s（播放
  /// 必然断续），而同一 id 的 HLS 分片 `ls-hw.qtfm.cn/live/<id>/64k.m3u8`
  /// 实测有上百 KB/s。这里把 HLS 插到首位，原地址保留为备用源。
  /// 已经是 HLS、或不是蜻蜓地址的台原样返回。
  static final RegExp _qtfmMp3Re = RegExp(
    r'^https?://(?:lhttp(?:-hw)?\.qtfm\.cn|lhttp\.qingting\.fm|ls\.qingting\.fm)'
    r'/live/(\d+)/\d+k\.mp3$',
    caseSensitive: false,
  );

  static Channel _preferQtfmHlsImpl(Channel ch) {
    if (!ch.isRadio || ch.isWebPage || ch.streamUrls.isEmpty) return ch;
    final m = _qtfmMp3Re.firstMatch(ch.streamUrls.first.trim());
    if (m == null) return ch;
    final id = m.group(1);
    if (id == null || id.isEmpty) return ch;
    final hls = 'https://ls-hw.qtfm.cn/live/$id/64k.m3u8';
    if (ch.streamUrls.contains(hls)) return ch;
    return ch.copyWith(streamUrls: [hls, ...ch.streamUrls]);
  }

  /// 本机内核明确播不了的 HLS 主机（本次运行内记住）。
  ///
  /// 实测（MDK，日志 `radio src TIMEOUT 12s … pos=0s playing=false
  /// err=false`）：蜻蜓这类**纯音频 MPEG-TS** 清单，内核对它既不报错
  /// 也不起播，连续 10 次、每次等满 12 秒都是 0 秒 0 状态。再给它排
  /// 首位只会让用户每次进台先听 12 秒空白、再等备用源，最后还被判定
  /// "链接失效"。记下来后同一主机直接走备用的 mp3。
  final Set<String> _radioHlsDead = <String>{};

  Channel _preferQtfmHls(Channel ch) {
    if (!ch.isRadio || ch.isWebPage || ch.streamUrls.isEmpty) return ch;
    final upgraded = _preferQtfmHlsImpl(ch);
    // 已知播不了的 HLS 主机：不管它原本排第几，一律挪到最后。
    // （存量台记录里 HLS 本来就在首位，只做"插队"判断救不了它们）
    final urls = List<String>.from(upgraded.streamUrls);
    final dead = urls.where((u) {
      final h = Uri.tryParse(u)?.host ?? '';
      return h.isNotEmpty && _radioHlsDead.contains(h);
    }).toList();
    if (dead.isEmpty || dead.length == urls.length) return upgraded;
    urls.removeWhere(dead.contains);
    urls.addAll(dead);
    return upgraded.copyWith(streamUrls: urls);
  }

  /// 播放指定频道（从第一个源开始，失败自动尝试下一个源）
  Future<void> playChannel(Channel channel) async {
    // 卡片上刚按了 ❌：这一瞬间正在飞的「下一台」不能把它拉回来。
    // 时序：后台换台本来就慢（要重建内核），用户等不及点了退出，
    // 迟到的换台随后完成 → 卡片重新出现、声音又响（实测「退不出去」）
    final exitAt = _cardExitAt;
    if (exitAt != null &&
        DateTime.now().difference(exitAt) < const Duration(seconds: 3)) {
      return;
    }
    // 手动切台 = 放弃等待投屏
    _clearCastWait();
    // 蜻蜓系 MP3 直连被限速（实测 ~1KB/s，连 64kbps 都跑不满），而同一个
    // 台 id 的 HLS 分片不限速。在线目录/自定义列表里拿到的常常是 mp3 那条，
    // 这里统一把 HLS 提到首位，原 mp3 留作备用源（HLS 起不来还能退回去）。
    channel = _preferQtfmHls(channel);
    // 新的一次选台：清掉「HLS 强制直连」标记（弱盒子代理起播超时的兜底，
    // 只用一次，换台后重新从代理开始）
    _forceDirectHls = false;
    // 同上：网页形态探测结果只对探测过的那一台有效。不清的话，播完一个
    // 影视（302→flv）台再切普通 HLS，残留标记会把 m3u8 塞进 FLV 中转，
    // 分片相对地址解析到 127.0.0.1 上全 404——表现就是「播过影视频道后，
    // 正常台一个都播不了」
    _webProbeRedirectMedia = false;
    // 全新内核会重新申请音频输出，之前的「路由失联」标记由本次起播解决
    _audioRebuildNeeded = false;
    // 内核录制绑定当前内核：换台/重播/重载都会重建内核，先把文件收尾，
    // 否则旧内核一释放录制文件就打不开。投屏流级录制与内核无关，不在这里停
    // （换投屏由 playCastUrl 处理）。
    if (_isRecording && !_usingCastRecorder) {
      await _stopRecordingIfAny('切换频道');
    }
    // 电台录音是独立连接：切到别的台前先收尾，否则界面显示新台在录，
    // 实际录的还是旧台的流
    if (RadioRecorder.isRecording && _currentChannel?.id != channel.id) {
      final path = await RadioRecorder.stop();
      notifyListeners();
      if (path != null) {
        OsdBus.show('录音已保存（切换频道）', icon: Icons.mic);
      }
    }
    // 电台不需要小窗（只有带画面的直播才值得置顶小窗）。从视频小窗切到
    // 电台时顺手还原主窗口——否则小窗里只剩一块电台底图，Windows 上
    // 还会因为原生小窗切换露一帧白底，看着像个大白框
    if (channel.isRadio && _miniWindow && isDesktop) {
      await toggleMiniWindow();
    }
    // 新频道 = 新收听会话：清空上一台的曲目栈
    if (_currentChannel?.id != channel.id) {
      // 换台：上一台若在用电台 HLS 代理，先关掉（新台不是电台 HLS 时
      // 就再没人会去停它，服务与缓存会一直挂着）
      unawaited(RadioHlsProxy.stop());
      _radioTracks.clear();
      _lastMediaTitle = '';
      _displayTrack = '';
      // 歌词数据随台清空（显示意图保留，见 RadioLyrics）；台名传过去，
      // 评书/小说/新闻台整台不查词（v2.4.15）
      RadioLyrics.instance
          .onChannelChanged(channel.id, channelName: channel.name);
    }
    // 主动播放（点台/换台/重播同一台）：即使之前按过卡片上的 ❌，
    // 也应该重新出卡片。以前只在「换到另一台」时复位，从列表里点回
    // 当前这一台就永远不出卡片了
    _audioCardClosed = false;
    // 换频道：失败重载计数清零（同一频道最多自动重试 retryTimes 次），
    // 并取消上个频道挂起的自动重试
    _autoReloadCount = 0;
    _liveEofReloads = 0;
    _liveReloadScheduled = false;
    _lastLiveEofReloadAt = null;
    _lastLiveLogSec = -1;
    // 换台复位「网页截录不可用」的探测结果
    _webCaptureUnsupported = false;
    // 换台先停掉上一台的 ICY 连接（旧标题不能再写到新台）
    _stopIcyReader();
    _softErrPending = false;
    _softErrSecondRound = false;
    _softErrTimer?.cancel();
    _softErrTimer = null;
    _autoRetryTimer?.cancel();
    _autoRetryTimer = null;
    _lastError = null;
    // 投屏中手动切台/选台 = 手动结束投屏：按 UPnP 规范先给发送端推
    // 「无媒体 STOPPED」断联信号（手机端投屏 UI 随之退出），
    // 再走正常播放流程；投屏内部换片不走这里（由 playCastUrl 处理）
    if (_isCasting && !channel.id.startsWith('__dlna_cast__')) {
      await _stopRecordingIfAny('切换频道');
      _isCasting = false;
      // 用户主动切到了新的台：紧接着下面的记录会把恢复目标更新成新台，
      // 这里不再置 null（置空会让"刚切完台又投屏、投完想回去"丢失目标）
      _castGen++;
      _castRestoreTimer?.cancel();
      _castRestoreTimer = null;
      _castEndedTimer?.cancel();
      _castEndedTimer = null;
      unawaited(CastStreamProxy.instance.stop());
      // v2.3.67：切台也是一次「离开投屏」，必须走完整断开——
      // 只 clearCurrentMedia 对微信视频号这类不订阅 GENA 的发送端无效
      //（它只认 SSDP byebye 和轮询结果），手机端会一直显示「已连接」
      dlnaService.kickCastClients();
      // 互斥锁：手动切台离开投屏后同样进入冷却期。
      _castSuppressUntil = DateTime.now().add(_castSuppressWindow);
    }
    // 记录「最后一次真实播放的台」= 投屏结束后的恢复目标。
    // 只在真实频道上写，投屏占位频道永远不写；这样连投几次屏、
    // 等待期超时、手动断开，恢复目标始终是投屏前那台直播/电台。
    if (!channel.id.startsWith('__dlna_cast__')) {
      _preCastChannel = channel;
    }
    // 无网络时等待网络（开机启动时系统网络可能未就绪）
    if (!await _waitForNetwork()) {
      // 30 秒内仍无网络：保持等待状态，后台继续检测。
      // 但必须先把「目标频道」记下来——否则等网这段里 _currentChannel
      // 还是上一台，网络一恢复 _onNetworkRestored 又会播回旧台，
      // 用户刚点的这一台就丢了
      _currentChannel = channel;
      _sourceIndex = 0;
      notifyListeners();
      return;
    }
    // 切到与「网页→内置接管」无关的频道（普通换台/启动恢复）：
    // 清空网页<->内置联动状态，控制面板切换按钮随之复位
    if (_lastWebChannel == null || channel.id != _lastWebChannel!.id) {
      _lastWebChannel = null;
      _sniffTarget = null;
      _sniffNativeActive = false;
      _abandonedSniffWebUrl = null;
      _userWebChoiceUrl = null;
      // 关键：把「本次播放来自网页嗅探」也一并清掉。它只在起播【成功】
      // 时才复位，若新台（比如电台/电视伴音）起播失败，错误分支会看到
      // 上一台遗留的 true，进而触发「切回网页播放」——表现就是播放中途
      // 突然黑屏、跳到上一个网页频道的播放页。
      _sniffedFromWeb = false;
    }
    // 网页频道（webview:// 包装的网站）：停掉视频，切到内嵌网页控件，
    // 由网站自身的播放器播放；节目单/信息面板浮层继续显示在其上。
    //
    // 例外：地址长得像网页（站点根路径，如 https://huyazhibo.de5.net/?id=1），
    // 但服务器 302 之后直接吐 FLV/HLS——WebView 播不了 FLV，会把它当文件
    // 下载（用户实测：影视频道「周星驰专场」进网页直播后右上角冒出下载
    // 图标，画面出不来）。这类先探 4KB，确认是媒体流就交给内置播放器。
    if (channel.isWebPage &&
        !channel.streamUrl.toLowerCase().startsWith('webview://') &&
        await _looksLikeDirectStream(channel)) {
      CastLog.write('web page is actually a stream, play natively: '
          '${channel.name} url=${channel.streamUrl}');
    } else if (channel.isWebPage) {
      // 源站限流（影视专场这类聚合页高频访问会 429/Cloudflare 拦截）：
      // 直接给出明确提示，不要退进网页播放（只会白屏/弹下载图标）
      if (_webProbeStatus == 429 ||
          _webProbeStatus == 403 ||
          _webProbeStatus == 503) {
        CastLog.write('web probe rate-limited http=$_webProbeStatus '
            'url=${channel.streamUrl}');
        _state = PlayerState.error;
        _lastError = '源站暂时限流（HTTP $_webProbeStatus），请稍后重试或换个频道';
        notifyListeners();
        return;
      }
      await _openWebPageChannel(channel);
      return;
    }
    if (_webPageActive) {
      _webViewClosedAt = DateTime.now();
      // 离开网页：先把页面刷成黑底，再让控件销毁。
      //
      // WebView2 的原生窗口不是立刻消失的（要等 COM 释放，约 2.5 秒），
      // 这段空档里它一直浮在 Flutter 画面最上层，露出的是它自己的默认
      // 白底——用户看到的就是「切台时冒出一大块白框，鼠标在框里也不
      // 消失，挪到窗口边缘那块小缝才慢慢没有」。提前把网页背景刷黑，
      // 窗口即便还在，露出来的也是黑的。
      // 釜底抽薪：WebView2 的原生子窗口销毁要 2.5 秒，这期间它一直浮在
      // Flutter 画布最上层，吃掉鼠标与双击，白底还会把底部面板整块盖住。
      // 光刷黑网页背景不够——页面空白、加载失败或 about:blank 本身就是白。
      // 直接把原生窗口缩成 0×0，白块立刻消失，也不再参与命中测试。
      try {
        // ignore: avoid_dynamic_calls
        await webController?.setSize(const Size(0, 0));
      } catch (_) {
        // 控制器已销毁 / 平台不支持时忽略，下面的刷黑仍然生效
      }
      try {
        // ignore: avoid_dynamic_calls
        webController?.evaluateJavascript(
          // 互斥：离开网页就把页面里的媒体全部暂停——控件被隐藏/缩小后
          // 原生 WebView 仍可能继续出声，和随后的直播/投屏叠成两路声音。
          source: "try{document.querySelectorAll('video,audio').forEach("
              "function(m){try{m.pause();}catch(e){}});}catch(e){}"
              "document.documentElement.style.background='#000';"
              "if(document.body){document.body.style.background='#000';}",
        );
      } catch (_) {
        // 网页可能还没加载完 / 已销毁，刷不上就算了，下面还有透明背景兜底
      }
    }
    _webPageActive = false;
    _webPageForeground = false;
    _webCaptureUnsupported = false;
    _syncWakelock();
    _currentChannel = channel;
    _sourceIndex = 0;
    // 立刻进 loading：换台到真正起播之间要建内核/等网络，这段空档
    // 不能让界面沿用上一台的状态（实测：进电台先闪一下「已暂停」）
    if (!_isBackgroundNow) _state = PlayerState.loading;
    // 立刻通知界面把网页控件摘掉。这里下面要等 2.5 秒让 WebView2 销毁
    // 完成（否则和 mpv 初始化抢 COM 会崩），如果这中间不刷新界面，
    // 旧的网页视图会一直挂在最上层、露出 WebView2 的白底——用户看到的
    // 就是「进电台后冒出一个大白框，随便按个键（触发重绘）又没了」。
    notifyListeners();
    // 网页→流方向同样要等 WebView2 销毁完成：网页播不出去往外退时，
    // 紧跟着就建 mpv 内核，与 WebView2 的 COM 释放竞争会撞出
    // 0xc0000005（页面加载失败状态下销毁更容易崩）。进入方向早有
    // 2500ms 间隔，退出方向一直漏着
    await _waitWebViewRebuildGap();
    if (_currentChannel?.id != channel.id) return;
    await _playCurrentSource();
  }

  /// 网页频道内嵌控件最近一次被销毁的时刻。
  ///
  /// WebView2 的「销毁 + 新建」相邻发生（投屏断开立刻回网页、网页→流→
  /// 网页快速连切）时，部分 Windows 机器会弹「Omi.exe - 系统错误：
  /// Exception Processing Message 0xc0000005」系统错误框（native 层
  /// 访问违规，Dart 侧捕获不到）。据此在重建前留一个最短间隔。
  DateTime? _webViewClosedAt;

  /// 等够 WebView 重建间隔：距上一次销毁不足 [minGap] 时补足等待。
  /// 期间界面保持黑屏缓冲（网页本来就要缓冲几秒），用户无感。
  Future<void> _waitWebViewRebuildGap() async {
    final closedAt = _webViewClosedAt;
    if (closedAt == null) return;
    // 1200ms 在部分机器上仍会踩 WebView2 COM 释放竞争
    // （0xc0000005 崩溃框），放宽到 2500ms
    const minGap = Duration(milliseconds: 2500);
    final gap = DateTime.now().difference(closedAt);
    if (gap < minGap) {
      await Future<void>.delayed(minGap - gap);
    }
  }

  /// 是否处于网页频道内嵌模式（PlayerScreen 据此显示内嵌网页控件）
  bool _webPageActive = false;
  bool get webPageActive => _webPageActive;

  /// 网页频道的 WebView 控制器（Dart 侧调用网页 JS 用，如重置光标隐藏定时器）
  dynamic webController;

  /// 网页频道的 FocusNode（用户交互后请求 WebView 焦点用）
  FocusNode? webFocusNode;

  /// 网页是否已在【前台】播放（网页在后台缓冲时为 false，视频层保持
  /// 黑屏占位；网页播放器真正带声音起播后由 JS 回调置 true，
  /// 网页推到最前、原视频层隐藏）
  bool _webPageForeground = false;
  bool get webPageForeground => _webPageForeground;

  /// 网页内视频是否处于播放态（由网页 play/pause 事件回传，
  /// 供底部面板播放按钮显示正确图标）
  bool _webPlaying = false;

  /// 网页是否已真正起播（黑幕「等到出画面才揭开」的判据，
  /// 见 player_screen 里的 _WebLoadingCurtain）
  bool get webPlaying => _webPlaying;

  /// 网页画面是否真的出来了（探针：未暂停 + readyState≥2 + 进度在走
  /// + videoWidth 达标）。比 `webPlaying`（页面 play 事件）晚，用于
  /// 决定加载幕什么时候可以揭开——事件先到、首帧后到，按事件揭幕会露黑屏
  bool _webFramesReady = false;
  bool get webFramesReady => _webFramesReady;

  void setWebFramesReady(bool ready) {
    if (_webFramesReady == ready) return;
    _webFramesReady = ready;
    notifyListeners();
  }

  /// ===== 网页频道控制桥（由内嵌 WebView 注册/注销）=====
  /// 执行 JS 并返回结果
  Future<dynamic> Function(String)? _webEval;

  /// 截取网页画面，返回 PNG 字节
  Future<List<int>?> Function()? _webScreenshot;

  /// 网页内播放/暂停切换 JS（递归同源 iframe，只操作可见面积最大的
  /// 主视频——页面常带隐藏预览/广告播放器，"任一个在播就全暂停"会
  /// 把主视频误停）。
  /// 暂停时先代点站点自身的大播放钮（央视频 CMG 等播放器只认自身
  /// 按钮激活，纯 video.play() 会被立即暂停），再兜底 play()。
  /// 返回 '1' 表示切换后暂停，'0' 表示播放中，'2' 表示没找到可见视频。
  static const _webToggleJs = r'''
(function(){
  function allVideos(root){
    var out = Array.prototype.slice.call(root.querySelectorAll('video'));
    var frames = root.querySelectorAll('iframe');
    for (var i=0;i<frames.length;i++){
      try { var d = frames[i].contentDocument;
            if (d) out = out.concat(allVideos(d)); } catch(e) {}
    }
    return out;
  }
  function collectDocs(root, out){
    out.push(root);
    var frames = root.querySelectorAll('iframe');
    for (var i=0;i<frames.length;i++){
      try { var d = frames[i].contentDocument;
            if (d) collectDocs(d, out); } catch(e) {}
    }
  }
  // 代点网站大播放按钮（VideoJS 等封装播放器不认 raw video.play()）
  function clickBigPlay(){
    var docs = [];
    collectDocs(document, docs);
    for (var di=0; di<docs.length; di++){
      var d = docs[di];
      var w = d.defaultView;
      var ww = (w.innerWidth || 1), hh = (w.innerHeight || 1);
      var pts = [[ww/2, hh/2], [ww/2, hh*0.3], [ww/2, hh*0.7],
                 [ww*0.3, hh/2], [ww*0.7, hh/2]];
      var vids = d.querySelectorAll('video');
      for (var vi=0;vi<vids.length;vi++)
        vids[vi].style.setProperty('pointer-events','none','important');
      for (var k=0;k<pts.length;k++){
        var el = null;
        try { el = d.elementFromPoint(pts[k][0], pts[k][1]); } catch(e){}
        for (var vi=0;vi<vids.length;vi++){
          try { vids[vi].style.removeProperty('pointer-events'); } catch(e){}
        }
        var n = el, dep = 0;
        while (n && n !== d && dep < 6){
          var tg = (n.tagName || '').toLowerCase();
          var role = n.getAttribute ? n.getAttribute('role') : '';
          var cls = ((n.className && n.className.toString) ? n.className.toString() : '')
              + ' ' + (n.id || '');
          if (tg === 'button' || role === 'button'
              || /play|start|poster|cover|bigplay/i.test(cls)) {
            try { n.click(); } catch(e){}
            return true;
          }
          n = n.parentNode; dep++;
        }
      }
    }
    return false;
  }
  var vs = allVideos(document);
  var anyPlaying = false;
  for (var i=0;i<vs.length;i++){
    if (!vs[i].paused) { anyPlaying = true; break; }
  }
  // 通知 kick()：暂停时不再自动拉起
  try { window.__omUserPaused = anyPlaying; } catch(e) {}
  if (anyPlaying) {
    // 暂停：raw video.pause() 即可
    for (var i=0;i<vs.length;i++){ try { vs[i].pause(); } catch(e){} }
    // VideoJS 等封装播放器也暂停
    try {
      if (window.videojs && videojs.getAllPlayers) {
        var ps = videojs.getAllPlayers();
        for (var pi=0; pi<ps.length; pi++){
          try { ps[pi].pause(); } catch(e){}
        }
      }
    } catch(e) {}
  } else {
    // 播放：先 VideoJS API，再 raw play()，最后代点网站播放钮
    try {
      if (window.videojs && videojs.getAllPlayers) {
        var ps = videojs.getAllPlayers();
        for (var pi=0; pi<ps.length; pi++){
          try { ps[pi].muted(false); ps[pi].play(); } catch(e){}
        }
      }
    } catch(e) {}
    for (var i=0;i<vs.length;i++){
      var v = vs[i];
      try {
        v.removeAttribute('muted'); v.muted = false;
        var wv = window.__omVol;
        v.volume = (typeof wv === 'number') ? wv : 1;
        var p = v.play(); if (p && p.catch) p.catch(function(){});
      } catch(e) {}
    }
    clickBigPlay();
  }
  return anyPlaying ? '1' : '0';
})();
''';

  /// 注册网页控制桥（WebView 创建后）
  void attachWebBridge({
    required Future<dynamic> Function(String) eval,
    required Future<List<int>?> Function() screenshot,
  }) {
    _webEval = eval;
    _webScreenshot = screenshot;
    _webPlaying = true;
    // 网页前台播放时鼠标静止 3 秒隐藏光标（原生实现，CSS 管不到跨域 iframe）
    WinHotkeys().setCursorHide(true);
    // 把当前音量同步给页面 video（kick 起播锁定后不再改写音量）
    _applyWebVolume();
    // 网页频道用 CSS filter 调光（系统亮度 API 管不到 WebView2）
    _applyWebBrightness();
    // 清晰度按设置下发：页面脚本/清晰度菜单渲染较晚，立即+延迟补发
    _applyWebQuality();
    Timer(const Duration(seconds: 3), _applyWebQuality);
    Timer(const Duration(seconds: 8), _applyWebQuality);
  }

  /// 网页频道清晰度档位（站点不同档位不同，从大到小排列，首档=最高=默认）：
  /// 央视频 3 档 1080/720/540（起点 540P、中间档 720P）；央视网多两档共
  /// 5 档 1080/720/576/480/360——注意央视网的「高清」是 576P、「超清」
  /// 才是 720P，中间档为 576P 而非 720P；低档位更省流量
  List<String> get webQualityLevels {
    final url = _currentChannel?.webPageUrl ?? '';
    if (url.contains('cctv.com') || url.contains('cctv.cn')) {
      return const ['1080', '720', '576', '480', '360'];
    }
    return const ['1080', '720', '540'];
  }

  /// 当前档位下标（0=最高，默认直接播放最大分辨率）
  int _webQualityIndex = 0;

  /// 网页档位下标（0=最高档）。网页频道的「清晰度档位」在界面上
  /// 归入线路体系：步进器/线路徽标显示「线路 n/m」，左侧分辨率徽标
  /// 显示所选线路的分辨率（线路一 1080P → 左边就是 1080P）
  int get webQualityIndex => _webQualityIndex;

  /// 面板/OSD 显示用：纯分辨率标签（如 1080P），不带「自动/蓝光」等字样
  String get webQualityLabel => '${webQualityLevels[_webQualityIndex]}P';

  /// 线路菜单直接跳到第 i 档（0 起）
  void selectWebQuality(int i) {
    final levels = webQualityLevels;
    if (i < 0 || i >= levels.length || i == _webQualityIndex) return;
    _webQualityIndex = i;
    _applyWebQuality();
    OsdBus.show('线路 ${i + 1}：${webQualityLabel}', icon: Icons.hd_outlined);
    notifyListeners();
  }

  /// 画质偏好 → 默认档位下标：自动/全高清/超清=最高档，高清=中间档，
  /// 标清=最省流档（央视频中间=720P、央视网中间=576P）
  int _webQualityIndexFromPref(List<String> levels) {
    switch (_settings.preferredQuality) {
      case VideoQuality.low:
        return levels.length - 1;
      case VideoQuality.medium:
        return levels.length ~/ 2;
      case VideoQuality.auto:
      case VideoQuality.high:
      case VideoQuality.ultra:
        return 0;
    }
  }

  /// 把当前档位下发给网页播放器（点击其自带清晰度菜单，OMTV 同款）
  void _applyWebQuality() {
    final eval = _webEval;
    if (eval == null) return;
    eval(
        'window.__omSetRes && window.__omSetRes("${webQualityLevels[_webQualityIndex]}")');
  }

  /// 网页清晰度切换：网页频道前台时，遥控器左右键即调清晰度（档位并入
  /// 切源逻辑，面板不单独设按钮）。档位列表从大到小排列，dir=1 升一档
  /// （往更清晰）、dir=-1 降一档（往省流量），到顶/到底后环绕循环
  String cycleWebQuality([int dir = 1]) {
    final levels = webQualityLevels;
    var i = _webQualityIndex - dir;
    if (i < 0) i = levels.length - 1;
    if (i >= levels.length) i = 0;
    _webQualityIndex = i;
    _applyWebQuality();
    final label = webQualityLabel;
    OsdBus.show('清晰度：$label', icon: Icons.hd_outlined);
    notifyListeners();
    return label;
  }

  /// 注销网页控制桥（WebView 销毁前）
  void detachWebBridge() {
    _webEval = null;
    _webScreenshot = null;
    _webPlaying = false;
    WinHotkeys().setCursorHide(false);
  }

  /// 网页内播放/暂停状态回传
  void setWebPlaying(bool playing) {
    if (_webPlaying == playing) return;
    _webPlaying = playing;
    if (!playing) _webFramesReady = false;
    notifyListeners();
  }

  /// 网页起播后推到前台（由内嵌网页的 JS 回调触发）
  void setWebForeground(bool value) {
    if (_webPageForeground == value) return;
    _webPageForeground = value;
    // 网页到前台后 WebView2 HWND 会吞掉全部按键，低级钩子才需要拦截
    // 转发；后台缓冲/普通视频时放行，保留 Flutter 完整按键事件
    WinHotkeys().setWebForward(value);
    // 起播成功：把 App 音量写入页面 video（attachWebBridge 时页面
    // 可能还没有 video 元素，这里才是真正生效的时机）
    if (value) _applyWebVolume();
    notifyListeners();
  }

  /// 打开网页频道（TVBox webview:// 链接，如央视网网站播放器）
  Future<void> _openWebPageChannel(Channel channel) async {
    // 网页直播支持已关闭：不创建/调用 WebView，给一条提示后保持原状
    if (!_settings.webEnabled) {
      OsdBus.show('网页直播支持已关闭，可在 设置 → 系统 中开启', icon: Icons.language);
      return;
    }
    // 系统没有可用的内嵌网页运行时（老系统/未装 WebView2）：
    // 绝不能创建 InAppWebView 平台视图——创建即抛异常，退出时也容易
    // 连带崩溃。这里直接拦下并提示，普通频道/EPG/多源管理不受影响
    if (!webEmbeddedRuntimeReady()) {
      OsdBus.show('未检测到可用的 WebView2 运行时，网页频道不可用', icon: Icons.language);
      return;
    }
    // 已在播放同一个网页频道：保持现状（网页已在前台/后台缓冲中），
    // 不要把前景状态重置回黑屏缓冲、重新走一遍探测流程
    if (_webPageActive && _currentChannel?.id == channel.id) {
      return;
    }
    _resetWebRecording();
    _webCaptureUnsupported = false;
    await _disposeVideoController();
    _currentChannel = channel;
    _sourceIndex = 0;
    // 清晰度档位复位：默认直接播放最大分辨率（设置里选了标清/高清的按偏好起步）
    _webQualityIndex = _webQualityIndexFromPref(webQualityLevels);
    _state = PlayerState.idle;
    await _saveLastChannel();
    // Windows/Android/macOS/Web：使用窗体内嵌网页控件（信息/节目单/EPG
    // 浮层叠加其上，原视频控件隐藏）；Linux 无内嵌实现，回退系统浏览器
    if (await supportsEmbeddedWeb()) {
      // 上一次 WebView 刚销毁就新建，WebView2 内部会踩 COM 释放竞争
      // （部分机器弹 0xc0000005 系统错误框），先补足最小间隔
      if (!_webPageActive) {
        await _waitWebViewRebuildGap();
        // 等待期间用户可能已经又切走了：本次进入作废，别把网页态
        // 盖到新频道上
        if (_currentChannel?.id != channel.id) return;
      }
      // 上一个频道（电台/直播流）刚拆完解码器就创建 WebView2，
      // 部分机器会撞出 0xc0000005，先让系统喘口气
      await Future<void>.delayed(const Duration(milliseconds: 600));
      if (_currentChannel?.id != channel.id) return;
      // 网页先在后台全屏缓冲（视频位保持黑屏），起播后再推到前台
      _webPageActive = true;
      _webPageForeground = false;
      _webPlaying = false;
      _webFramesReady = false;
      _syncWakelock();
      notifyListeners();
    } else {
      await launchExternal(channel.webPageUrl);
    }
  }

  /// 退出网页频道内嵌模式（隐藏网页控件，回到普通播放界面）
  void exitWebPage() {
    if (!_webPageActive) return;
    _resetWebRecording();
    _webViewClosedAt = DateTime.now();
    // 同 playChannel：原生窗口先缩到 0×0 再走销毁，否则这 2.5 秒里
    // 它会一直盖在画面上（白底 + 吃鼠标 + 吃双击）
    try {
      // ignore: avoid_dynamic_calls
      unawaited(
          webController?.setSize(const Size(0, 0)) ?? Future<void>.value());
    } catch (_) {}
    _webPageActive = false;
    _webPageForeground = false;
    _webPlaying = false;
    _webFramesReady = false;
    _syncWakelock();
    WinHotkeys().setCursorHide(false);
    WinHotkeys().setWebForward(false);
    notifyListeners();
    // WebView 平台视图销毁后清理其用户数据目录：网页视频播放久了
    // 缓存膨胀会让后续频道读入变慢（用户实测删除目录后立即变快）。
    // InPrivate 下文件关闭即释放，可整个删除；仍有锁定时
    // cleanWebView2Cache 内部退化为只删缓存子目录，下次启动再全删。
    Timer(const Duration(milliseconds: 1500), () {
      try {
        cleanWebView2Cache();
      } catch (_) {}
    });
  }

  /// 嗅探转原生播放失败时回退用的原网页频道
  Channel? _lastWebChannel;
  bool _sniffedFromWeb = false;

  /// 已判定无法内置播放、放弃自动切换的网页地址（内置播放失败回退
  /// 网页后，同一页面本次运行内不再重复嗅探切换，避免循环）
  String? _abandonedSniffWebUrl;

  /// 用户通过控制面板手动切回网页播放的网页地址：该页本次运行内
  /// 不再自动接管为内置（尊重用户选择，避免切回去又被自动切回来）
  String? _userWebChoiceUrl;

  /// overlay 是否应跳过自动嗅探接管：内置播放失败放弃的页面、
  /// 或用户手动选择网页观看的页面
  bool shouldSkipAutoSniff(String webUrl) =>
      _abandonedSniffWebUrl == webUrl || _userWebChoiceUrl == webUrl;

  /// 最近一次预检通过的嗅探目标（控制面板网页/内置来回切换用）
  _SniffTarget? _sniffTarget;

  /// 当前是否处于「网页频道→内置播放器」接管状态
  bool _sniffNativeActive = false;

  /// 控制面板「网页/内置切换」按钮是否可用：必须是网页频道且拿到过
  /// 可直连的嗅探流（加密页/普通频道为 false，按钮置灰）
  bool get canSwitchWebNative =>
      _lastWebChannel != null && _sniffTarget != null;

  /// 当前是否正在内置播放器中播放接管的网页流
  bool get isNativeSniffPlayback => _sniffNativeActive && !_webPageActive;

  /// 底部面板「网页/内置切换」按钮是否显示：仅网页频道体系内
  /// （网页播放中 / 已接管为内置播放）。纯流频道没有机会转网页播放，
  /// 按钮不显示
  bool get showWebNativeButton => _webPageActive || _sniffNativeActive;

  /// 该按钮当前是否可点：网页态需嗅探到可直连流；接管态可直接切回网页
  bool get canToggleWebNative {
    if (_webPageActive) return canSwitchWebNative;
    return _sniffNativeActive;
  }

  /// 底部面板「网页/内置切换」：网页态 → 内置（用已登记的嗅探流）；
  /// 内置接管态 → 回网页。纯流频道没有该按钮，不会走到这里
  Future<void> switchWebNativePlayback() async {
    final web = _lastWebChannel;
    final t = _sniffTarget;
    if (_webPageActive) {
      if (web != null && t != null) {
        // 网页 → 内置
        _userWebChoiceUrl = null;
        OsdBus.show('正在切换到内置播放器全屏播放', icon: Icons.switch_video);
        await playSniffedWebStream(
          url: t.url,
          referer: t.referer,
          userAgent: t.ua,
        );
      }
      return;
    }
    if (_sniffNativeActive && web != null) {
      // 内置接管态 → 网页：标记用户选择，不再自动接管
      OsdBus.show('正在切换到网页播放器全屏播放', icon: Icons.language);
      _sniffNativeActive = false;
      _userWebChoiceUrl = web.webPageUrl;
      await _openWebPageChannel(web);
    }
  }

  /// 预检嗅探到的媒体流能否被内置播放器（ffmpeg 内核）直接播放。
  /// 带 Referer/UA 模拟网页环境；HLS/DASH 下载清单文本判断是否
  /// DRM/自定义加密，HTTP-FLV 校验文件头。
  Future<bool> checkSniffedStreamPlayable({
    required String url,
    required String kind,
    required String referer,
    required String userAgent,
  }) async {
    Map<String, String> hdrs() => {
          'User-Agent': userAgent,
          if (referer.isNotEmpty) 'Referer': referer,
          'Accept': '*/*',
        };
    try {
      if (kind == 'hls') {
        final r = await http
            .get(Uri.parse(url), headers: hdrs())
            .timeout(const Duration(seconds: 8));
        if (r.statusCode != 200 && r.statusCode != 206) return false;
        final body = r.body;
        if (!body.contains('#EXTM3U')) return false;
        // FairPlay / SAMPLE-AES / 自定义 WASM 解密：内置播不了
        if (body.contains('SAMPLE-AES') ||
            body.contains('skd://') ||
            body.contains('streamingkeydelivery') ||
            body.contains('METHOD=UNKNOWN')) {
          return false;
        }
        // AES-128 标准 HLS 加密 ffmpeg 可直接解密（key 可访问时），放行
        return true;
      } else if (kind == 'dash') {
        final r = await http
            .get(Uri.parse(url), headers: hdrs())
            .timeout(const Duration(seconds: 8));
        if (r.statusCode != 200 && r.statusCode != 206) return false;
        final body = r.body;
        if (!body.contains('<MPD')) return false;
        // 含 ContentProtection（Widevine/PlayReady/Marlin）= DRM
        if (body.contains('ContentProtection')) return false;
        return true;
      } else if (kind == 'flv') {
        final h = hdrs()..['Range'] = 'bytes=0-4095';
        final r = await http
            .get(Uri.parse(url), headers: h)
            .timeout(const Duration(seconds: 8));
        if (r.statusCode != 200 && r.statusCode != 206) return false;
        final ct = r.headers['content-type'] ?? '';
        if (ct.contains('x-flv') || ct.contains('video-flv')) return true;
        final b = r.bodyBytes;
        // FLV 文件头：0x46 0x4C 0x56 ("FLV")
        return b.length >= 3 && b[0] == 0x46 && b[1] == 0x4C && b[2] == 0x56;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// 探测「看起来是网页」的地址是否其实直接返回媒体流。
  ///
  /// 典型例子：`https://huyazhibo.de5.net/?id=11336587`（影视频道 24 小时
  /// 轮播）。路径是 `/`，按 [Channel.isWebPage] 会判成网页，但它 302 到
  /// `al.flv.huya.com/...flv`，WebView 只能把 FLV 当文件下载。这里跟随
  /// 跳转读前 4KB：Content-Type 是音视频/清单，或开头是 FLV、#EXTM3U、
  /// <MPD、ftyp、TS 同步字节（0x47），就按直播流走内置播放器。
  ///
  /// 只读第一块就断连，直播流不会一直下；text/html 等网页直接返回 false。
  Future<bool> _looksLikeDirectStream(Channel channel) async {
    _webProbeRedirectMedia = false;
    _webProbeStatus = 0;
    final uri = Uri.tryParse(channel.streamUrl);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return false;
    }
    final ua = channel.userAgent.trim();
    final ref = channel.httpReferer.trim();
    void hdrs(http.BaseRequest r) {
      if (ua.isNotEmpty) r.headers['User-Agent'] = ua;
      if (ref.isNotEmpty) r.headers['Referer'] = ref;
    }

    // ① 先只看跳转目标：影视频道这类地址固定 302 到 *.flv。
    // 只发一次不跟随的请求、读完 Location 就断开，不依赖首包和网络速度——
    // 安卓弱网下 3~4 秒常常拿不到首块，会误判成网页，最后白屏。
    final c0 = http.Client();
    try {
      final req = http.Request('GET', uri)
        ..followRedirects = false
        ..headers['Range'] = 'bytes=0-0';
      hdrs(req);
      final resp = await c0.send(req).timeout(const Duration(seconds: 6));
      _webProbeStatus = resp.statusCode;
      final loc = resp.headers['location'] ?? '';
      if (resp.statusCode >= 300 && resp.statusCode < 400 && loc.isNotEmpty) {
        final lp = (Uri.tryParse(loc)?.path ?? loc).toLowerCase();
        if (lp.endsWith('.flv') ||
            lp.contains('.flv') ||
            lp.endsWith('.m3u8') ||
            lp.endsWith('.ts') ||
            lp.endsWith('.mp4')) {
          CastLog.write('web probe redirect->media '
              'host=${Uri.tryParse(loc)?.host ?? '-'}');
          _webProbeRedirectMedia = true;
          return true;
        }
      }
    } catch (e) {
      CastLog.write('web probe redirect failed: $e');
    } finally {
      c0.close();
    }

    // ② 跟随跳转读首块：Content-Type 或文件头判断。
    // 带 Range 失败（有的源对 Range 直接 4xx/超时）再去掉 Range 试一次。
    for (final withRange in [true, false]) {
      final client = http.Client();
      try {
        final req = http.Request('GET', uri)..followRedirects = true;
        if (withRange) req.headers['Range'] = 'bytes=0-4095';
        hdrs(req);
        final resp = await client.send(req).timeout(const Duration(seconds: 6));
        _webProbeStatus = resp.statusCode;
        if (resp.statusCode != 200 && resp.statusCode != 206) {
          CastLog.write('web probe http=${resp.statusCode} '
              'url=${channel.streamUrl}');
          // 聚合页限流/拒绝时，若有未过期的 CDN 直链就直接用它播放：
          // 中转代理读的是同一份缓存，完全不必再问聚合页一次
          final cached = await CastStreamProxy.cachedDirect(channel.streamUrl);
          if (cached != null) {
            CastLog.write('web probe use cached direct '
                'host=${Uri.tryParse(cached)?.host ?? '-'}');
            _webProbeRedirectMedia = true;
            return true;
          }
          return false;
        }
        final ct = (resp.headers['content-type'] ?? '').toLowerCase();
        // 网页/脚本先排除，避免把普通站点误判成流
        if (ct.contains('text/') ||
            ct.contains('html') ||
            ct.contains('json') ||
            ct.contains('javascript')) {
          CastLog.write('web probe html ct=$ct');
          return false;
        }
        final first =
            await resp.stream.first.timeout(const Duration(seconds: 6));
        final head = first.length > 64 ? first.sublist(0, 64) : first;
        final txt = String.fromCharCodes(head);
        final magic = txt.startsWith('FLV') ||
            txt.startsWith('#EXTM3U') ||
            txt.startsWith('<MPD') ||
            (head.isNotEmpty && head[0] == 0x47) ||
            (head.length >= 8 && txt.substring(4, 8) == 'ftyp');
        final ok = magic ||
            ct.startsWith('video/') ||
            ct.startsWith('audio/') ||
            ct.contains('mpegurl') ||
            ct.contains('dash+xml') ||
            ct.contains('x-flv');
        if (!ok) {
          CastLog.write('web probe not media ct=$ct head=${txt.length > 12 ? txt.substring(0, 12) : txt}');
        }
        return ok;
      } catch (e) {
        CastLog.write('web probe attempt range=$withRange failed: $e');
      } finally {
        client.close();
      }
    }
    return false;
  }

  /// 登记嗅探到的可直连流为「内置播放器播放」按钮的手动目标。
  /// 网页频道一律先按网页方式播放，不自动接管；用户点按钮才切换
  void offerSniffTarget({
    required String url,
    required String referer,
    required String userAgent,
  }) {
    if (_sniffNativeActive || !_webPageActive) return;
    _sniffTarget = _SniffTarget(url: url, referer: referer, ua: userAgent);
    notifyListeners();
  }

  /// 把网页内 XHR/fetch 嗅探到的真实媒体流（m3u8/mpd/flv 等）
  /// 交给内置原生播放器全屏播放（完整遥控器/进度/录制交互）。
  /// 保留原网页频道的全部身份字段（id/tvgId/台名/台标/分类），
  /// 左上角台名与右侧 EPG 节目单保持不变。
  Future<void> playSniffedWebStream({
    required String url,
    required String referer,
    String? userAgent,
  }) async {
    final web = (_currentChannel != null && _currentChannel!.isWebPage)
        ? _currentChannel
        : null;
    _lastWebChannel = web;
    // 记住最近一个可直连嗅探目标：控制面板可在网页/内置间来回切换
    _sniffTarget = _SniffTarget(
      url: url,
      referer: referer,
      ua: (userAgent ?? '').trim(),
    );
    _sniffNativeActive = true;
    exitWebPage();
    const desktopUa =
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';
    final ua = (userAgent != null && userAgent.trim().isNotEmpty)
        ? userAgent.trim()
        : desktopUa;
    final Channel ch;
    if (web != null) {
      // 只换流地址与防盗链头，身份字段原样保留：EPG 按原 id/tvgId
      // 匹配，左上角台名/台标不丢
      ch = web.copyWith(
        streamUrls: [url],
        userAgent: ua,
        httpReferer: referer,
      );
    } else {
      ch = Channel(
        id: 'sniff_${DateTime.now().millisecondsSinceEpoch}',
        name: '网页视频',
        streamUrls: [url],
        categoryId: '',
        userAgent: ua,
        httpReferer: referer,
      );
    }
    _sniffedFromWeb = true;
    await playChannel(ch);
  }

  /// 嗅探流原生播放失败：标记本页放弃自动切换，提示并自动回退到
  /// 原网页全屏继续观看
  void _sniffPlaybackFailed() {
    if (!_sniffedFromWeb) return;
    _sniffedFromWeb = false;
    _sniffNativeActive = false;
    // 预检放行但原生仍解不了（自定义加密/鉴权失败）：切换按钮置灰，
    // 回退网页后本页不再自动接管
    _sniffTarget = null;
    final web = _lastWebChannel;
    if (web != null) _abandonedSniffWebUrl = web.webPageUrl;
    OsdBus.show('内置播放器无法播放该流，已切回网页播放', icon: Icons.language);
    if (web != null) {
      Future(() => _openWebPageChannel(web));
    }
  }

  /// 换台/退出网页时复位网页录制状态（旧 WebView 销毁后 JS 上下文
  /// 随之消失，无法再取回末尾分块，已落盘部分保留为可用文件）
  void _resetWebRecording() {
    if (!_isRecording && !_webRecStarting) return;
    _isRecording = false;
    _recordPath = null;
    _webRecDone = null;
    _webRecBytes = 0;
    _webRecStarting = false;
    _pendingWebChunks.clear();
  }

  /// 切换到上一个播放源（网页频道前台时 = 降一档清晰度）
  Future<void> prevSource() async {
    if (_webPageActive) {
      cycleWebQuality(-1);
      return;
    }
    if (!hasPrevSource) return;
    _sourceIndex--;
    await _playCurrentSource();
  }

  /// 切换到下一个播放源（网页频道前台时 = 升一档清晰度）
  Future<void> nextSource() async {
    if (_webPageActive) {
      cycleWebQuality(1);
      return;
    }
    if (!hasNextSource) return;
    _sourceIndex++;
    await _playCurrentSource();
  }

  /// 直接跳选第 i 个源（换源步进器的线路菜单用）
  Future<void> switchSource(int i) async {
    if (i < 0 || i >= sourceCount || i == _sourceIndex) return;
    _sourceIndex = i;
    await _playCurrentSource();
  }

  /// 上一个频道
  Future<void> previousChannel() => playAdjacentChannel(-1);

  /// 下一个频道
  Future<void> nextChannel() => playAdjacentChannel(1);

  /// 查询相邻频道（不触发播放）。
  /// 供换台防抖预览：OSD 立即显示目标频道，停顿后 playChannel 真正切流
  Channel? adjacentChannel(int delta) => _stepChannel(delta);

  /// 从指定台起算的相邻频道（不触发播放）。
  ///
  /// 连按 ↑/↓ 时必须从「当前预览台」继续走，否则每一步都从正在播的
  /// 台算 ±1，按五下还是同一个台（用户实测：连按不前进）
  Channel? adjacentChannelFrom(Channel base, int delta) =>
      _stepChannel(delta, base: base);

  /// 同域内按偏移取下一台，跳过黑名单。
  /// OSD 预览（adjacentChannel）与实际换台（playAdjacentChannel）共用这一份，
  /// 否则会出现"预览显示 A、切过去是 B"。
  Channel? _stepChannel(int delta, {Channel? base}) {
    final all = _switchDomainChannels;
    if (all.isEmpty) return null;
    final from = base ?? _currentChannel;
    if (from == null) return all.first;
    final idx = all.indexWhere((c) => c.id == from.id);
    if (idx < 0) return all.first;
    var i = idx;
    // 最多绕一圈：全部被屏蔽时停在原地，不能死循环
    for (var n = 0; n < all.length; n++) {
      i = (i + delta + all.length) % all.length;
      if (!ChannelBlacklist.blocks(all[i])) return all[i];
    }
    return all[idx];
  }

  /// 数字选台部分匹配：返回序号以 [buffer] 开头的第一个频道。
  /// 供输入提示"123 → CCTV-1 综合"；无匹配返回 null。
  ///
  /// 列表口径必须与 [playChannelByNumber] / [channelNumberOf] 一致：
  /// 电台走跨源目录（[_switchDomainChannels]），电视走当前源。原先
  /// 写死查 [flatChannels]（电视列表），电台模式下输入数字时 OSD
  /// 预览后缀拿到的是电视频道，和实际跳过去的电台台名/序号对不上
  /// （用户实测「电台输入数字，显示的台排名不对」）。
  Channel? previewChannelByNumber(int buffer) {
    if (buffer <= 0) return null;
    final all = _switchDomainChannels;
    final prefix = buffer.toString();
    for (var i = 0; i < all.length; i++) {
      if ((i + 1).toString().startsWith(prefix)) return all[i];
    }
    return null;
  }

  /// 换台用的频道序列：电视走当前源，电台走跨源目录。
  ///
  /// 方案 12.6「换台边界」：上下键只在当前域内循环——听电台时按下一台
  /// 不能跳进电视频道里去。电台目录由 [RadioCatalog] 提供（内置 + 我的电台），
  /// 与当前节目源无关，所以从左侧电台标签起的台也能一直往下翻。
  List<Channel> get _switchDomainChannels {
    final isRadio = _currentChannel?.isRadio ?? false;
    if (isRadio) {
      // 电台域只在电台目录里循环。目录没准备好就返回空（本次不换台）——
      // 绝不能退到电视列表：在通知栏按「下一台」会切进需要画面的电视频道，
      // 后台拿不到 Surface，起播就停在等纹理上（用户实测「按了没反应，
      // 回 App 才跳台」）。不换台总比换错域强。
      return [for (final cat in _radioCategories) ...cat.channels];
    }
    return [for (final cat in _categories) ...cat.channels];
  }

  /// 按偏移量切换频道（同域内跨分类、循环）
  Future<void> playAdjacentChannel(int delta) async {
    final target = _stepChannel(delta);
    if (target != null) await playChannel(target);
  }

  // ==================== 频道序号（数字选台） ====================

  /// 全部频道按播放列表顺序展平（序号 = 下标 + 1）
  List<Channel> get flatChannels =>
      [for (final cat in _categories) ...cat.channels];

  /// 频道序号（1 起），不在列表中返回 null。
  ///
  /// ID 精确匹配失败时按名字兜底：开机恢复播放时若播放列表还没加载完
  /// （或临时频道对象不在列表里），卡片序号会一直是 "--"（实测：
  /// 退出重进后切台卡片没有 ID，网页源/电台反而正常）。同名频道在
  /// 当前列表里几乎总是同一个台，显示序号按它算。
  int? channelNumberOf(Channel? ch) {
    if (ch == null) return null;
    // 按频道所属域取号：电台预览/电台当前台必须查电台目录。
    // 原来只查电视列表（flatChannels），电台里上下切台时 OSD 的
    // 大号序号一直显示「--」（用户实测「切台那个 ID 没了」）
    final all = ch.isRadio
        ? [for (final cat in _radioCategories) ...cat.channels]
        : flatChannels;
    var idx = all.indexWhere((c) => c.id == ch.id);
    if (idx < 0 && ch.name.isNotEmpty) {
      idx = all.indexWhere((c) => c.name == ch.name);
    }
    return idx < 0 ? null : idx + 1;
  }

  /// 当前频道序号（1 起，同域口径）。ID 匹配不到时按名字兜底，
  /// 否则恢复播放的临时频道对象会让切台卡片永远显示 "--"
  int? get currentChannelNumber {
    final ch = _currentChannel;
    if (ch == null) return null;
    final all = _switchDomainChannels;
    var idx = all.indexWhere((c) => c.id == ch.id);
    if (idx < 0 && ch.name.isNotEmpty) {
      idx = all.indexWhere((c) => c.name == ch.name);
    }
    return idx < 0 ? null : idx + 1;
  }

  /// 按序号跳台（1 起），序号无效时忽略。
  /// 电台域跳的是电台目录序号（与左侧列表显示一致），电视域跳源内序号。
  Future<void> playChannelByNumber(int number) async {
    final all = _switchDomainChannels;
    if (number < 1 || number > all.length) return;
    await playChannel(all[number - 1]);
  }

  /// 日志用短地址：只留 host + 末段，避免整条 URL 把日志撑爆
  static String _shortUrl(String url) {
    final u = Uri.tryParse(url);
    if (u == null) return url.length > 48 ? url.substring(0, 48) : url;
    final segs = u.pathSegments.where((s) => s.isNotEmpty).toList();
    final tail = segs.isEmpty ? '' : '/${segs.last}';
    return '${u.host}$tail';
  }

  /// 日志用调用方：跳过本文件自身的栈帧，只留第一个外部帧
  /// （`player_screen.dart:4232` 这样），排查「谁在周期性重启播放」时
  /// 不用再靠猜。
  static String _callerTag() {
    try {
      for (final line in StackTrace.current.toString().split('\n')) {
        if (line.contains('player_controller.dart')) continue;
        final m = RegExp(r'([\w./\\-]+\.dart:\d+:\d+)').firstMatch(line);
        if (m != null) {
          final s = m.group(1)!.replaceAll('\\', '/');
          return s.split('/').last;
        }
      }
    } catch (_) {}
    return '-';
  }

  /// 播放当前频道的当前源；初始化失败时自动尝试下一个源。
  /// 使用代际令牌防止并发调用（Stop→换片、快速切台）的迟到 initialize
  /// 覆盖当前播放器。
  Future<void> _playCurrentSource() async {
    final channel = _currentChannel;
    if (channel == null || channel.streamUrls.isEmpty) {
      _state = PlayerState.error;
      notifyListeners();
      return;
    }
    if (_sourceIndex < 0 || _sourceIndex >= channel.streamUrls.length) {
      _sourceIndex = 0;
    }
    final gen = ++_playGeneration;
    // 换台先把上一路的直播中转停掉：它在后台仍持着旧源在拉数据，
    // 弱盒子（2G 内存）上会和正在起播的新台抢 CPU/带宽，表现为
    // 「切过去像卡死、半天没换台」
    if (!_isCasting) {
      await CastStreamProxy.instance.stop();
    }
    _instanceBornAt = DateTime.now();
    // 电台排障：以前日志里只有 proxy listen，看不出「谁、第几次」在重启，
    // 「每 20 秒重载一次」只能靠猜。把源序号/代际/调用方一起写下来，
    // 一次复现就能定位是超时换源还是外部重载。
    final entryUrl = channel.streamUrls[_sourceIndex];
    if (channel.isRadio) {
      CastLog.write('radio src gen=$gen i=${_sourceIndex + 1}/'
          '${channel.streamUrls.length} url=${_shortUrl(entryUrl)} '
          'state=${_state.name} caller=${_callerTag()}');
    } else if (!channel.isWebPage) {
      // 电视排障：安卓上报 invalid or unsupported media 时，至少要知道
      // 是第几代、哪条源、起播前状态（以前电视这边一行都不记）。
      CastLog.write('tv src gen=$gen i=${_sourceIndex + 1}/'
          '${channel.streamUrls.length} url=${_shortUrl(entryUrl)} '
          'state=${_state.name} caller=${_callerTag()}');
    }
    // 后台换台不要进 loading：卡片会跟着在「播放/暂停」之间闪一下，
    // 而且加载失败时用户看到的是一张不知道在干嘛的卡片。后台保持
    // 上一态直到真有结果（成功 → playing，失败 → 暂停等用户点）
    if (!_isBackgroundNow) {
      _state = PlayerState.loading;
      notifyListeners();
    }

    // 缓冲设置即时生效：每次起播前按当前设置重新注册 fvp 选项，
    // 不必重启程序（registerWith 的全局选项对之后创建的播放器生效）。
    // 投屏点播（非 HLS）给独立的 30 秒缓冲：日志里视频号/腾讯视频 CDN
    // 频繁出现「No stream event」停滞 15~30 秒，旧值 15 秒正好与代理
    // 15 秒断流超时叠在同一时刻——缓冲一空就被迫重连，肉眼可见卡顿，
    // 还会被卡顿看门狗误判成流挂死、触发没必要的内核重建。抬到 30 秒
    // 后重连发生时缓冲通常还没见底，播放不中断；start 预读仍固定 3 秒
    // （见 omi_video_mdk），seek 后不会等缓冲攒满才恢复，不会重现旧版
    // 90 秒「seek 后永远播不出」的问题（mpv/Macast 也是小预读即开播）。
    // 投屏 HLS 直播在用户设置基础上封顶 10 秒：直播分片实时生成，
    // 播放列表滑动窗口只有十来秒可下，目标缓冲比窗口还大物理上
    // 永远填不满，接收端迟迟不进播放态，发送端 SDK 等不到就直接
    // 断开投屏（实测缓冲设 20 秒后抖音投屏必掉）
    // 电台（纯音频直播）单独一档：见下方 radio 分支。
    final rawUrl = channel.streamUrls[_sourceIndex].toLowerCase();
    final isHls = rawUrl.contains('.m3u8') || rawUrl.contains('.m3u');
    // 电台（纯音频直播）单独一档：连续流沿用用户设置的缓冲；HLS 见下。
    final radio = channel.isRadio && !_isCasting;
    var bufSecs = _settings.bufferSeconds;
    if (radio && isHls) {
      // HLS 直播分片动辄 7~10 秒：缓冲上限比一片还小的话，播放器会一直
      // 贴着分片边界跑，网络稍抖就断。电台没有进度条，垫到 20 秒无感。
      if (bufSecs < 20) bufSecs = 20;
    } else if (_isCasting) {
      if (isHls) {
        if (bufSecs > 10) bufSecs = 10;
      } else {
        bufSecs = 30;
      }
    }
    // 读超时保持 15 秒：v2.4.23 曾给电台压到 5 秒，属于误判，已回退——
    // HLS 等下一个分片时本来就可能长时间没有数据到达，5 秒会被判成断流，
    // 表现正是「突然失效 / 反复卡」。
    const rwTimeoutUs = 15000000;

    // 频道声明的自定义 UA（M3U http-user-agent）：部分源（如 APTV）
    // 必须带指定 UA，否则返回 404/广告。fvp 经 ffmpeg 透传 HTTP 头。
    // 注意：不要给投屏 URL 主动补 UA/Referer——视频号 CDN 实测对
    // 带微信 UA 的断点请求直接挂死（v1.0.131 实验证伪，已回滚）。
    final headers = <String, String>{};
    if (channel.userAgent.trim().isNotEmpty) {
      headers['User-Agent'] = channel.userAgent.trim();
    }
    // 网页嗅探出的真实流普遍校验 Referer 防盗链
    if (channel.httpReferer.trim().isNotEmpty) {
      headers['Referer'] = channel.httpReferer.trim();
    }

    await _disposeVideoController();

    // 等待释放期间用户已切新台（新代已接管）：本代直接作废，
    // 不再做预检/建播放器，避免慢源迟到后与新台两路并存
    if (gen != _playGeneration) return;

    // libmpv 自行嗅探容器格式，无需 formatHint；Web 端 video_player 仍需
    // 依据后缀/MIME 选择正确解析器，这里统一算好交给门面
    // 依据后缀或轻量预检推断格式
    var streamUrl = channel.streamUrls[_sourceIndex];
    // 投屏点播经本地中转代理：mdk 对视频号 CDN 的 Range 断点请求会挂死
    // （服务器接受但永不回数据，mpv 无此问题）。代理保证每请求全新连接
    // + 停滞 15 秒断开/重试，配合 avio.reconnect 实现 mpv 式断点续传。
    // HLS 走下面的清单代理（m3u8 分片相对路径由代理绝对化）。
    if (_isCasting && !isHls) {
      final proxied = await CastStreamProxy.instance.wrapUrl(streamUrl);
      if (proxied != null) {
        CastLog.write('cast proxy: ${Uri.parse(streamUrl).host} -> 127.0.0.1');
        streamUrl = proxied;
      }
    }
    // 投屏 HLS 先探一次源（顺带矫正，见 [_preflightCastHls]）：
    // 这类源常按 UA 区别对待来访者，浏览器 UA 拿到的是网页而不是清单，
    // 内核因此报 invalid or unsupported media（日志实测：云初令 · NewBox）
    if (_isCasting && isHls) {
      final fix = await _preflightCastHls(streamUrl, headers);
      if (fix != null) {
        if (fix.url.isNotEmpty && fix.url != streamUrl) streamUrl = fix.url;
        if (fix.ua.isNotEmpty) headers['User-Agent'] = fix.ua;
      }
      // 预检期间用户已切台/结束投屏：本代作废
      if (gen != _playGeneration) return;
    }
    // 点播投屏放宽缓冲：分片是已生成的完整文件，预读 30 秒能顶住源站
    // 偶发慢/断流（客户端自己播不卡、投过来一播一缓，主因就是缓冲只有
    // 10 秒、贴着分片边界跑）；直播仍保持上面的 10 秒上限
    if (_isCasting && isHls && _castHlsVod && bufSecs < 30) {
      bufSecs = 30;
      CastLog.write('cast hls vod buffer=${bufSecs}s');
    }
    // HLS（电台、电视直播、投屏点播）经本地代理（[RadioHlsProxy]）：远端
    // 分片常是协议相对写法（//host/x.ts），部分内核解析不了；且内核按顺序
    // 逐片拉，网络一抖就断在分片边界。代理把分片绝对化、把密钥/初始化段
    // 的 URI 绝对化，让分片走内存 LRU 并后台并行预取 3 片。
    // 注意：只有交给内核的地址换成 127.0.0.1，UI/EPG/记录/收藏仍用原始
    // 地址；代理起不来或不支持（如 BYTERANGE 清单）时 start() 返回原地址。
    var playUrl = streamUrl;
    // 电台改走代理的「连续 TS」出口（见 RadioHlsProxy._serveLiveTs）：
    // 内核对纯音频 HLS 不起播，但把分片首尾相接后就是一路普通 TS 直播流，
    // 内核按普通流处理即可。此时地址不再是 HLS，格式提示与起播超时都
    // 要按「普通流」来算。
    var continuousTs = false;
    if (isHls && !_forceDirectHls) {
      playUrl = await RadioHlsProxy.start(
        streamUrl,
        userAgent: headers['User-Agent'] ?? '',
        referer: headers['Referer'] ?? '',
      );
      // 起代理期间用户已切台：本代作废
      if (gen != _playGeneration) return;
      if (!_isCasting) {
        // 电台 HLS 在本机代理不起来（清单拉不到 / 源站拒绝）：与其白等一个
        // 必然失败的起播超时，不如立刻换下一个源（通常是原 MP3）。
        // 用户实测：双源台「第一个源连不上」卡很久，就是卡在这一步。
        if (radio && !RadioHlsProxy.lastStartOk && hasNextSource) {
          CastLog.write('radio hls unavailable, skip to next source '
              'host=${Uri.tryParse(streamUrl)?.host ?? ''}');
          await nextSource();
          return;
        }
        if (radio && RadioHlsProxy.liveTsUrl.isNotEmpty) {
          playUrl = RadioHlsProxy.liveTsUrl;
          continuousTs = true;
        }
      } else {
        // 投屏 HLS 同走清单代理：分片改写成 /seg/<n> 后，代理在后台并行
        // 预取后 3 片（等价客户端播放器自己的预读），弱源单连接被限速也
        // 能靠并发顶住。起不来（BYTERANGE 清单等）时 start 已回退原地址。
        CastLog.write('cast hls proxy='
            '${RadioHlsProxy.lastStartOk ? 'on' : 'off'} '
            'host=${Uri.tryParse(streamUrl)?.host ?? ''}');
      }
    }
    final path = (Uri.tryParse(streamUrl)?.path ?? '').toLowerCase();
    final segName = path.split('/').isEmpty ? '' : path.split('/').last;
    final dotIdx = segName.lastIndexOf('.');
    final ext = dotIdx >= 0 ? segName.substring(dotIdx + 1) : '';
    const knownMediaExt = {
      'mp4',
      'mkv',
      'avi',
      'flv',
      'ts',
      'mov',
      'wmv',
      'm4v',
      'webm',
      'mpg',
      'mpeg',
      '3gp',
      'rmvb',
      'rm',
      'mp3',
      'aac',
      'flac',
      'ogg',
      'wav',
      'mka',
    };
    String? formatHint;
    if (ext == 'm3u8' || ext == 'm3u') {
      // 连续 TS 出口给内核的是普通 mpegts（不是 HLS），别再按 HLS 解
      formatHint = continuousTs ? null : 'hls';
    } else if (ext == 'mpd') {
      formatHint = 'dash';
    } else if (!knownMediaExt.contains(ext)) {
      // 后缀无法识别（php/html/无后缀等）：预检拿真实 Content-Type
      final fmt = await inferStreamFormat(url: streamUrl, headers: headers);
      formatHint = (fmt == 'hls' || fmt == 'dash') ? fmt : null;
    }

    // 慢源预检/代理等待期间用户已切新台：本代作废，不再创建播放器。
    // 关键防并存点——否则迟到的旧代会覆盖 _videoController，出现
    // 新台前播、旧台后台出声的双路直播
    if (gen != _playGeneration) return;

    // 302 跳到媒体文件的「网页形态」地址（影视频道这类）：安卓内核直连
    // 报 invalid or unsupported media（内核 HTTP 层不跟跳转/TLS 差异），
    // 统一改经本机中转——跳转由 Dart 跟完，内核只看到本地一条 http 流，
    // 与 Windows 上已能播的路径一致。
    if (!_isCasting &&
        !isHls &&
        (_webProbeRedirectMedia || streamUrl.toLowerCase().contains('.flv'))) {
      final local = await CastStreamProxy.instance.wrapUrl(streamUrl, live: true);
      if (gen != _playGeneration) return;
      if (local != null) {
        playUrl = local;
        CastLog.write('tv relay on 127.0.0.1 <- '
            '${Uri.tryParse(streamUrl)?.host ?? '-'}');
      }
    }

    // 视频与电台统一走 MDK。电台原本依赖 libmpv 的 ICY 曲目名，
    // 现在由 [IcyMetadataReader] 自己补（见起播成功后的启动逻辑）。
    final c = createOmiVideoBackend(
      // HLS 此时可能已是本地代理地址（其余情况 playUrl == streamUrl）
      url: Uri.parse(playUrl),
      // UA/Referer 由 fvp 经 ffmpeg 透传；Web 端直接给 video 元素
      headers: headers.isEmpty ? null : headers,
      formatHint: formatHint,
      bufferSeconds: bufSecs,
      rwTimeoutUs: rwTimeoutUs,
      // 「真波形纹理/电平驱动波形」两个实验项已下架（2026-11：与音效
      // 滤镜抢 af/vo 链，冲突排查成本高）；波形一律走 Flutter 模拟动画
    );
    // 闭包绑定实例身份：迟到的旧 controller 事件不得读取/修改全局状态
    final closure = () => _onVideoListener(c);
    c.addListener(closure);
    // 新内核的音量对齐应用音量：不设的话静音/调音量在换台后会失效
    unawaited(c.setVolume(_volume));
    // 关键：initialize 完成前绝不能把 c 挂到 _videoController。
    // 4K 等高码率台 initialize 很慢，用户此时切台会进入
    // _disposeVideoController，对仍在初始化的实例调 pause/dispose，
    // 与 fvp 原生初始化并发 → flutter_windows.dll 0xc0000409 崩溃
    // （实测必现：浙江卫视 4K → 湖南卫视）

    // 起播超时：
    // - 普通频道按用户设置（默认 5 秒，超时自动切下一个源）
    // - 投屏只有一个地址且没有备用源，HLS 跨网慢时给 45 秒，
    //   其它流 15 秒（与投屏重试逻辑配合）
    final Duration initTimeout;
    if (_isCasting) {
      initTimeout =
          isHls ? const Duration(seconds: 45) : const Duration(seconds: 15);
    } else if (radio && isHls && !continuousTs) {
      // 电台 HLS：能播的内核一般秒开。实测某台连续 10 次都是「等满 12 秒
      // 仍然 pos=0 / playing=false / err=false」——内核既不报错也不起播，
      // 再等下去只是白等，所以 6 秒判死，早点换到能播的备用源。
      final hlsSecs = _settings.sourceTimeoutSeconds.clamp(6, 12);
      initTimeout = Duration(seconds: hlsSecs);
    } else if (radio) {
      // 电台直连（mp3/aac）：实测正常起播常要 4~5 秒，而用户设置默认 5 秒，
      // 正好卡在边界上——一半概率把"正常起播"误判成失败，于是换源→重试，
      // 正是「每 20 秒重新加载一次」的来源。电台至少给 12 秒。
      final s = _settings.sourceTimeoutSeconds;
      initTimeout = Duration(seconds: s < 12 ? 12 : s.clamp(3, 60));
    } else {
      initTimeout =
          Duration(seconds: _settings.sourceTimeoutSeconds.clamp(3, 60));
    }

    // 代际已过期：静默移除监听并丢弃结果（controller 已被新代 dispose）
    void discardLate() {
      try {
        c.removeListener(closure);
      } catch (_) {}
      // 必须真正释放：只移除监听会泄漏整个 native 播放器。
      // 内核 release 内部 dispose 原生播放器，且自身有幂等守卫
      Future<void>(() async {
        try {
          await c.release().timeout(const Duration(seconds: 5));
        } catch (_) {
          // 释放卡住（内核挂死）：不再触碰该实例，交给进程回收
        }
      });
    }

    try {
      // 加超时：流地址失效或后端不支持时显示"播放失败"，避免永远转圈
      await c.initialize().timeout(initTimeout);
      if (gen != _playGeneration) {
        discardLate();
        return;
      }
      // initialize 完成、代际仍有效：此时才接管为当前播放器，
      // 后续切台对它的释放不会与初始化并发
      _videoController = c;
      _videoListenerClosure = closure;
      _lastVideoIsPlaying = false;
      _systemPaused = false;
      await c.setLooping(false);
      await c.play();
      _syncWakelock(playing: true);

      _state = PlayerState.playing;
      _userPaused = false;
      _systemPaused = false;
      if (channel.isRadio) {
        // 起播耗时是这次「20 秒循环」判定的核心数据：如果它逼近
        // initTimeout（HLS 12 秒），说明超时阈值定得太紧——音频其实
        // 已经起来了，只是 Dart 侧先放弃，被丢弃的实例继续出声，
        // 与下一个实例叠成双声道卡顿。
        CastLog.write('radio src OK '
            '${DateTime.now().difference(_instanceBornAt!).inMilliseconds}ms '
            'engine=${c.engine} url=${_shortUrl(entryUrl)}');
      }
      // 电台：MDK/fvp 不暴露 ICY 曲目名，自己连一路元数据补齐
      // （通知栏/锁屏卡片、曲目历史、歌词锚点都读同一条 _lastMediaTitle）
      if (channel.isRadio && !_isCasting) {
        _startIcyReader(streamUrl, headers);
      }
      // 起播成功：清错误提示与挂起的自动重试
      _lastError = null;
      _autoRetryTimer?.cancel();
      _autoRetryTimer = null;
      // 嗅探流起播成功：清回退标记
      _sniffedFromWeb = false;
      // 记录当前频道，下次启动时恢复。网页嗅探接管时保存的是原网页
      // 频道（webview://），而不是带时效 token 的嗅探流地址
      if (_lastWebChannel != null &&
          _currentChannel?.id == _lastWebChannel!.id) {
        await _saveLastChannel(channel: _lastWebChannel);
      } else {
        await _saveLastChannel();
      }
    } on TimeoutException {
      if (gen != _playGeneration) {
        discardLate();
        return;
      }
      // initialize 超时只是 Dart 侧放弃等待，底层初始化/解码仍在进行。
      // 此时绝不能 pause/dispose——与在途初始化并发会让 fvp 直接崩溃
      // （0xc0000409）。该实例既不接管也不释放，任其自然结束
      debugPrint('源 ${_sourceIndex + 1}/$sourceCount 初始化超时');
      if (channel.isRadio) {
        CastLog.write('radio src TIMEOUT ${initTimeout.inSeconds}s '
            'url=${_shortUrl(entryUrl)} next=$hasNextSource '
            'pos=${c.value.position.inSeconds}s playing=${c.value.isPlaying} '
            'err=${c.value.hasError}');
      }
      // 电台 HLS「既不报错也不起播」= 本机内核播不了这路（实测蜻蜓的
      // 纯音频 TS）。记进 _radioHlsDead，之后的换台/重试直接跳过它，
      // 不再每次都先空等一轮。
      if (channel.isRadio &&
          isHls &&
          !_isCasting &&
          !c.value.isPlaying &&
          c.value.position.inMilliseconds < 300 &&
          !c.value.hasError) {
        final deadHost = Uri.tryParse(entryUrl)?.host ?? '';
        if (deadHost.isNotEmpty && _radioHlsDead.add(deadHost)) {
          CastLog.write('radio hls dead (no start, no error) host=$deadHost');
        }
      }
      // 电台超时但内核其实已经在出声（位置已推进 / 状态为播放）：说明只是
      // initialize 的完成比阈值晚到。旧逻辑把这个实例静默丢弃、换备用源、
      // 再失败重试——被丢弃的实例并不会停（下面注释写明不释放），于是
      // 一个接一个实例叠着放同一路电台，听感就是「每隔二十秒卡一下、还带
      // 回音」，日志里则是 proxy 每隔固定时间重启一次。
      // 这里直接接管这个已经在放的实例，不再换源、不再重试。
      if (channel.isRadio && !_isCasting) {
        final lateValue = c.value;
        if (lateValue.isPlaying ||
            lateValue.position.inMilliseconds > 300) {
          CastLog.write('radio src late-adopt pos='
              '${lateValue.position.inSeconds}s playing=${lateValue.isPlaying} '
              'url=${_shortUrl(entryUrl)}');
          _videoController = c;
          _videoListenerClosure = closure;
          _lastVideoIsPlaying = lateValue.isPlaying;
          _state = PlayerState.playing;
          _userPaused = false;
          _systemPaused = false;
          _lastError = null;
          _autoRetryTimer?.cancel();
          _autoRetryTimer = null;
          _syncWakelock(playing: true);
          unawaited(c.play().catchError((_) {}));
          _startIcyReader(streamUrl, headers);
          await _saveLastChannel();
          notifyListeners();
          return;
        }
      }
      if (!_isCasting && !channel.isRadio && !channel.isWebPage) {
        CastLog.write('tv src TIMEOUT ${initTimeout.inSeconds}s gen=$gen '
            'url=${_shortUrl(entryUrl)} play=${_shortUrl(playUrl)}');
      }
      // 弱盒子（2G 内存）上本地 HLS 预取代理偶发起播超时：直连再试一次，
      // 不直接换源/报错（用户实测：代理方式起不来，直连能播）
      if (isHls &&
          !_isCasting &&
          !_forceDirectHls &&
          playUrl != streamUrl) {
        _forceDirectHls = true;
        CastLog.write('tv hls init TIMEOUT, retry direct gen=$gen '
            'host=${Uri.tryParse(streamUrl)?.host ?? '-'}');
        await _playCurrentSource();
        return;
      }
      if (_isCasting) {
        CastLog.write('cast init TIMEOUT ${initTimeout.inSeconds}s '
            'hls=$isHls host=${Uri.tryParse(streamUrl)?.host ?? ''}');        // 投屏首拉偶发"音频已通、视频尺寸迟迟不上报"导致 initialize 超时：
        // 用同一 URL 原地重拉一次，仍失败再走备用源/报错
        if (!_castInitRetried) {
          _castInitRetried = true;
          await _playCurrentSource();
          return;
        }
      }
      // 自动尝试下一个源
      if (hasNextSource) {
        _sourceIndex++;
        await _playCurrentSource();
        return;
      }
      if (_isCasting) {
        // 投屏最终失败：清空 DLNA 媒体状态，发送端轮询会发现无媒体，
        // 不再一直显示"已连接"或等待
        dlnaService.clearCurrentMedia();
      }
      if (_sniffedFromWeb) {
        _sniffPlaybackFailed();
        return;
      }
      // 所有源都失败：按设置自动重试，次数用尽判定链接失效
      _enterErrorOrRetry();
    } catch (e) {
      if (gen != _playGeneration) {
        discardLate();
        return;
      }
      // initialize 抛错（非超时）：实例已结束，可安全释放，避免泄漏
      if (!identical(c, _videoController)) discardLate();
      debugPrint('源 ${_sourceIndex + 1}/$sourceCount 播放失败: $e');
      if (_isCasting) {
        CastLog.write('cast init ERROR hls=$isHls '
            'host=${Uri.tryParse(streamUrl)?.host ?? ''}: $e');
      }
      if (channel.isRadio) {
        CastLog.write('radio src ERROR url=${_shortUrl(entryUrl)}: $e');
      } else if (!channel.isWebPage) {
        CastLog.write('tv src ERROR gen=$gen i=${_sourceIndex + 1}/'
            '${channel.streamUrls.length} url=${_shortUrl(entryUrl)} '
            'play=${_shortUrl(playUrl)}: $e');
      }
      // 自动尝试下一个源
      if (hasNextSource) {
        _sourceIndex++;
        await _playCurrentSource();
        return;
      }
      if (_isCasting) {
        dlnaService.clearCurrentMedia();
      }
      if (_sniffedFromWeb) {
        _sniffPlaybackFailed();
        return;
      }
      _enterErrorOrRetry();
    }
    notifyListeners();
  }

  /// 投屏 HLS 源预检 + 自动矫正（在起播前调用，最多几个小请求）。
  ///
  /// 日志实测（云初令 · NewBox 线路二，host=111.170.141.203）：投过来的
  /// m3u8 用浏览器 UA 请求，源站返回 `200 text/plain` 的网页（`<pre>` 开头），
  /// 不是 #EXTM3U 清单，内核因此报 invalid or unsupported media。
  /// 这类源按 UA 区分来访者：浏览器给网页，播放器才给清单。
  ///
  /// 处理顺序：原样请求 → 换播放器 UA（okhttp / stagefright）→ 从返回的
  /// 网页里挖真实流地址。拿到清单就把对应 UA 透传给内核；都拿不到就明确
  /// 提示换源，而不是黑屏等 45 秒超时。
  Future<({String url, String ua})?> _preflightCastHls(
      String url, Map<String, String> headers) async {
    final host = Uri.tryParse(url)?.host ?? '';
    _castHlsVod = false;
    final baseUa = headers['User-Agent'] ?? '';
    // 源已声明 UA（URL 后缀解析出来的）就按它来，不擅自替换
    final tries = <String>[
      baseUa,
      if (baseUa.isEmpty) ...[
        'okhttp/3.14.9',
        'stagefright/1.2 (Linux;Android 10)',
      ],
    ];
    final mediaRe = RegExp(
        "https?://[^\\s\"'<>\\\\]+?\\.(?:m3u8|mp4|flv)(?:\\?[^\\s\"'<>\\\\]*)?");
    var lastBody = '';
    for (final ua in tries) {
      String body;
      try {
        final r = await _castFetch(url, ua, headers);
        body = r.body;
        lastBody = body;
        final t = body.trimLeft();
        CastLog.write('cast preflight ua=${ua.isEmpty ? '(default)' : ua} '
            'code=${r.code} ct=${r.ct} host=$host head='
            '${t.substring(0, t.length.clamp(0, 100)).replaceAll('\r', ' ').replaceAll('\n', ' ')}');
        if (r.code >= 400) {
          OsdBus.show('投屏源返回 ${r.code}，可能被源站防盗链拦截',
              icon: Icons.error_outline);
          return null;
        }
        if (t.startsWith('#EXTM3U')) {
          // 点播清单带 ENDLIST（整片已生成），主清单通常是影视聚合源的点播
          // 多码率入口；两者都给 30 秒缓冲，纯直播清单保持 10 秒
          final isMaster = t.contains('#EXT-X-STREAM-INF');
          final vod = isMaster || t.contains('#EXT-X-ENDLIST');
          _castHlsVod = vod;
          CastLog.write('cast hls type=${isMaster ? 'master' : 'media'} '
              'vod=$vod host=$host');
          // 拿到真清单：若是靠换 UA 拿到的，把这个 UA 交给播放内核
          return ua == baseUa ? null : (url: '', ua: ua);
        }
        // 源站明说「链接已失效」：这类取流接口按次签发（一次性/短时效/
        // 绑定来源），发送端 App 能播是因为它现场重新解析领新地址，
        // 投过来的这条是它用剩的凭证。换 UA、换内核都没用，直接告诉
        // 用户怎么办，不必再试其余 UA
        if (_isExpiredCastPage(body)) {
          CastLog.write('cast link expired host=$host');
          OsdBus.show('投屏链接已失效，请重新播放后再投屏一次',
              icon: Icons.link_off);
          return null;
        }
        // 返回的是网页：试着把真实流地址挖出来直接播
        final m = mediaRe.firstMatch(body);
        if (m != null) {
          final found = m.group(0)!;
          CastLog.write('cast html resolved: '
              '${found.substring(0, found.length.clamp(0, 200))}');
          OsdBus.show('源站返回的是网页，已解析出真实地址重试', icon: Icons.link);
          return (url: found, ua: ua == baseUa ? '' : ua);
        }
      } catch (e) {
        CastLog.write('cast preflight FAILED host=$host ua=$ua: $e');
        if (ua == tries.last) {
          OsdBus.show('投屏源连不上：$host', icon: Icons.error_outline);
        }
        continue;
      }
    }
    if (lastBody.isNotEmpty) {
      // 各种 UA 都没拿到清单：把网页开头留下来定位（本地日志，不上传）
      final flat = lastBody.replaceAll('\r', ' ').replaceAll('\n', ' ');
      CastLog.write(
          'cast html body: ${flat.substring(0, flat.length.clamp(0, 1200))}');
      OsdBus.show('投屏链接无效：不是视频流，请换个源再试',
          icon: Icons.error_outline);
    }
    return null;
  }

  /// 源站返回的是不是「链接已失效」提示页。
  /// 实测（getAdvM3u8 一类取流接口）：失效时返回的是 200 text/plain，
  /// 正文写着「链接失效了 / 请重新获取」，不是 HTTP 错误码，只能按内容
  /// 识别。各家措辞不同，多认几种写法
  bool _isExpiredCastPage(String body) {
    const keys = [
      '链接失效',
      '链接已失效',
      '地址失效',
      '地址已失效',
      '请重新获取',
      '链接已过期',
      '已过期',
    ];
    for (final k in keys) {
      if (body.contains(k)) return true;
    }
    return false;
  }

  /// 预检用的轻量 GET：只取前 8KB，拿到清单/网页开头就够判断了
  Future<({int code, String ct, String body})> _castFetch(
      String url, String ua, Map<String, String> headers) async {
    final client = http.Client();
    try {
      final req = http.Request('GET', Uri.parse(url));
      req.headers.addAll(headers);
      if (ua.isNotEmpty) req.headers['User-Agent'] = ua;
      final resp = await client.send(req).timeout(const Duration(seconds: 8));
      final buf = <int>[];
      await for (final c in resp.stream.timeout(const Duration(seconds: 8))) {
        buf.addAll(c);
        if (buf.length >= 8192) break;
      }
      return (
        code: resp.statusCode,
        ct: resp.headers['content-type'] ?? '',
        body: utf8.decode(buf.take(8192).toList(), allowMalformed: true),
      );
    } finally {
      try {
        client.close();
      } catch (_) {}
    }
  }

  void _onVideoListener(OmiVideoBackend self) {
    // 只处理当前 controller 的事件，旧实例的迟到事件一律忽略
    if (!identical(self, _videoController)) return;
    final v = self.value;
    // 外部暂停识别：我们以为是播放中、用户也没按暂停，底层却停了
    // （连蓝牙音箱/来电/其它 App 抢音频焦点）。标记后回前台自动续播。
    final wasPlaying = _lastVideoIsPlaying;
    _lastVideoIsPlaying = v.isPlaying;
    if (wasPlaying &&
        !v.isPlaying &&
        !v.isCompleted &&
        !v.hasError &&
        _state == PlayerState.playing &&
        !_userPaused) {
      _systemPaused = true;
      // 电台：这种暂停几乎都是音频焦点被抢（蓝牙连上/来电），底层的
      // 音频输出不会跟着切到新路由——续播会"在播但没声音"，标记重载
      if (_currentChannel?.isRadio ?? false) _audioRebuildNeeded = true;
    }
    // ICY 曲目变化：记进"本次已播"，供电台版节目单面板（方案 13.2）
    final track = v.mediaTitle.trim();
    if (track.isNotEmpty && track != _lastMediaTitle) {
      _lastMediaTitle = track;
      // 非电台（视频）立即上台；电台按偏移延后（见 _scheduleDisplayTrack）
      _scheduleDisplayTrack(track);
      // URL 文件名（index.m3u8 / 64k.mp3）不进曲目栈
      if ((_currentChannel?.isRadio ?? false) && !isJunkTrack(track)) {
        _radioTracks.remove(track);
        _radioTracks.insert(0, track);
        if (_radioTracks.length > 20) _radioTracks.removeLast();
        // 歌词锚点：曲名变化那一刻的播放位置 = 这首歌的第 0 秒
        RadioLyrics.instance.onTrack(track, position);
        notifyListeners();
      }
    }
    if (v.hasError) {
      if (_isCasting) {
        // 投屏只有一个源，出错基本意味着流真的断了（直播间关播/CDN 掐流）。
        // 直接切回投屏前频道，比停在 error 等用户手动操作体验好。
        stopCastAndRestore();
        return;
      }
      // ---- 错误判定：一次 error 不足以判死 ----
      //
      // 底层是 ffmpeg：AAC 坏包、单帧解码失败、切台瞬间上一条连接的残留
      // 都会抛一次 error，但流本身还在走——用户实测「弹了重试卡片，后台
      // 其实一直在正常播」。起播阶段最容易被误判：此时 state 还没到
      // playing、position 还是 0，旧逻辑直接进重试链路，白重连三次才落到
      // 「链接失效」错误页。
      //
      // 改成：先挂一次延迟复检（起播阶段给 3.5 秒宽限，播放中 2.5 秒），
      // 期间只要「在播 / 位置推进」就当作误报忽略；真的既没声音也没进度、
      // 而且错误仍在，才走换源/重试。
      if (!_softErrPending && !_isCasting) {
        final born = _instanceBornAt;
        final earlyStart = born != null &&
            DateTime.now().difference(born) < const Duration(seconds: 8);
        _softErrPending = true;
        // 定位用：把内核名与底层错误写进 CastLog（用户反馈「MPV 黑屏、
        // MDK 正常」时，日志里能直接看到 mpv 到底报了什么）
        CastLog.write('play error engine=${self.engine} '
            'ch=${_currentChannel?.name ?? '-'} '
            'err=${v.errorDescription ?? '-'}');
        final startPos = v.position;
        _softErrTimer?.cancel();
        // 后台（卡片在操作）把复检压到 1.2 秒：用户看不到界面，长时间
        // 「没反应」比误判严重——快一点收敛到暂停，卡片按钮变「播放」
        _softErrTimer = Timer(
          Duration(
              milliseconds: _isBackgroundNow ? 1200 : (earlyStart ? 3500 : 2500)),
          () {
            _softErrPending = false;
            final vc = _videoController;
            // 期间已换台/换实例：本次判定作废
            if (vc == null || !identical(vc, self)) return;
            final cur = vc.value;
            // 在播或进度在走 = 流是活的，这次 error 是噪声。
            // 如果刚才已经落到错误页，这里顺手恢复——否则会出现
            // 「界面停在重试卡片、后台声音一直在放」的鬼状态
            if (cur.isPlaying || cur.position > startPos) {
              _recoverFromSoftError();
              return;
            }
            // error 已消失（底层自己恢复了）
            if (!cur.hasError) return;
            // 电台 AAC 流坏包扎堆：一轮复检不够，再给一轮 4 秒——
            // 两轮过去仍然既没进度又在报错，才真正走重试
            if ((_currentChannel?.isRadio ?? false) && !_softErrSecondRound) {
              _softErrSecondRound = true;
              _softErrPending = true;
              final pos2 = cur.position;
              _softErrTimer?.cancel();
              _softErrTimer = Timer(
                  Duration(milliseconds: _isBackgroundNow ? 1500 : 4000), () {
                _softErrPending = false;
                final vc2 = _videoController;
                if (vc2 == null || !identical(vc2, self)) return;
                final v2 = vc2.value;
                if (v2.isPlaying || v2.position > pos2) {
                  _recoverFromSoftError();
                  return;
                }
                if (!v2.hasError) return;
                if (hasNextSource) {
                  nextSource();
                  return;
                }
                if (_sniffedFromWeb) {
                  _sniffPlaybackFailed();
                  return;
                }
                _enterErrorOrRetry();
              });
              return;
            }
            if (hasNextSource) {
              nextSource();
              return;
            }
            if (_sniffedFromWeb) {
              _sniffPlaybackFailed();
              return;
            }
            _enterErrorOrRetry();
          },
        );
        return;
      }
      // 播放中途出错且有备用源时自动切换
      if (hasNextSource) {
        nextSource();
        return;
      }
      if (_sniffedFromWeb) {
        _sniffPlaybackFailed();
        return;
      }
      // 播放中途出错且无备用源：按设置自动重试，次数用尽判定链接失效
      _enterErrorOrRetry();
      return;
    }
    // 电台直播流被内核判成「播完了」（清单被当成有限列表走到尾部时
    // 会置 isCompleted）：下面只处理投屏，电台会停在原地不出声。
    // 先只记日志（这是排障用的观测点），确认真的出现再决定自愈方式。
    if (!_isCasting &&
        v.isCompleted &&
        _state == PlayerState.playing &&
        (_currentChannel?.isRadio ?? false)) {
      CastLog.write('radio completed pos=${v.position.inSeconds}s '
          'dur=${v.duration.inSeconds}s ch=${_currentChannel?.name ?? '-'}');
    }
    // 直播流「播完」= 上游把连接关了（FLV 直播最常见：CDN 定时掐连接、
    // 302 的 wsTime token 到期）。以前电视这边不处理，画面就停在那儿、
    // 什么都不发生——用户反馈「影视频道播几秒就停」。这里按同一频道
    // 重拉（重新走 302 拿新 token），3 分钟内最多 5 次；仍不行才落到
    // 重试/错误页，避免无限重连。
    if (!_isCasting &&
        v.isCompleted &&
        _state == PlayerState.playing &&
        !(_currentChannel?.isRadio ?? false) &&
        !(_currentChannel?.isWebPage ?? false) &&
        v.duration <= Duration.zero &&
        !_liveReloadScheduled) {
      final now = DateTime.now();
      final last = _lastLiveEofReloadAt;
      if (last == null ||
          now.difference(last) > const Duration(minutes: 3)) {
        _liveEofReloads = 0;
      }
      _lastLiveEofReloadAt = now;
      _liveEofReloads++;
      CastLog.write('live tv completed ch=${_currentChannel?.name ?? '-'} '
          'pos=${v.position.inSeconds}s reload=$_liveEofReloads');
      if (_liveEofReloads > 5) {
        _enterErrorOrRetry();
        return;
      }
      _liveReloadScheduled = true;
      final chId = _currentChannel?.id;
      Future<void>.delayed(const Duration(milliseconds: 700), () {
        _liveReloadScheduled = false;
        if (_isCasting || _currentChannel?.id != chId) return;
        unawaited(_playCurrentSource());
      });
    }
    // 投屏点播内容正常播完：状态切到 ended（DLNA 上报 STOPPED），
    // 发送端据此知道视频结束。之后按「投屏播完后」设置处理：
    // 0=立即切回直播；N 秒=等待连播（电视剧下一集），超时才切回；
    // -1=一直等待新投屏或用户手动切台/断开。
    if (_isCasting && v.isCompleted && _state == PlayerState.playing) {
      _state = PlayerState.ended;
      notifyListeners();
      _castEndedTimer?.cancel();
      final wait = _settings.castEndWaitSeconds;
      if (wait < 0) {
        // 一直等待：停在本片结束画面（DLNA 已上报 STOPPED），
        // 新投屏到来会被 playCastUrl 直接接管
        OsdBus.show('投屏已播完，等待下一条投屏…', icon: Icons.cast);
      } else {
        _castEndedTimer = Timer(Duration(seconds: wait), () {
          _castEndedTimer = null;
          if (_isCasting && _state == PlayerState.ended) {
            stopCastAndRestore();
          }
        });
      }
    }
  }

  // ==================== 安卓通知栏音频卡片（方案 12.5） ====================

  bool get _androidNative =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  String _lastAudioSig = '';

  /// 用户点了通知卡片上的「关闭」：卡片收起来之后**不要再自动弹回来**。
  /// 以前 stop 只是暂停 + 关卡片，而暂停会走 notifyListeners → 签名变化
  /// → 又推一次 audioUpdate，表现就是「卡片闪一下又回来了」。
  bool _audioCardClosed = false;

  /// 卡片上按 ❌ 的时刻：之后 3 秒内到期的换台一律作废（见 playChannel）
  DateTime? _cardExitAt;

  /// 通知权限只申请一次（系统窗只弹一次，之后拒绝就只能去设置里开）
  bool _notifAsked = false;

  /// 卡片 ❌ 的界面层收尾（结束 Activity + 杀进程），由播放页注册。
  /// 放在界面层是为了不在 controller 里 import dart:io（Web 构建会挂）
  Future<void> Function()? onCardExit;

  Future<void> _ensureNotifPermission() async {
    if (_notifAsked) return;
    _notifAsked = true;
    try {
      if (await notifGranted()) return;
      final ok = await requestNotif();
      if (!ok) {
        // 系统框只在首次真正弹出；拒绝过之后只能手动去开。这里给一次
        // 轻提示，指明入口，别让用户以为是「后台播放坏了」
        OsdBus.show('通知权限未开，后台听电台看不到控制卡片（设置→系统可开启）',
            icon: Icons.notifications_off_outlined);
      }
    } catch (_) {}
  }

  /// 电台 ICY 歌名：起播成功后自己连一路元数据（独立轻量 HTTP 连接）。
  /// 标题会写进 `_lastMediaTitle`，与播放内核无关；通知栏/锁屏卡片、
  /// 曲目历史、歌词锚点都消费同一个字段。
  void _startIcyReader(String url, Map<String, String> headers) {
    _stopIcyReader();
    final gen = ++_icyGen;
    final reader = IcyMetadataReader(onTitle: (title) {
      if (gen != _icyGen) return;
      _queueIcyTitle(title);
    });
    _icyReader = reader;
    final u = Uri.tryParse(url);
    if (u == null) return;
    unawaited(reader.start(u, headers: headers.isEmpty ? null : headers));
  }

  /// ICY 标题比声音早到：服务端在新歌开始前就把 StreamTitle 换掉了，
  /// 而播放器还有几秒缓冲要放，直接落库就是「上一首还在唱、标题已经跳了」。
  /// 延迟几秒再写，与耳朵听到的声音对齐；期间再来新标题直接顶掉旧的。
  void _queueIcyTitle(String raw) {
    final track = raw.trim();
    if (track.isEmpty) return;
    _icyTitleTimer?.cancel();
    final gen = _icyGen;
    _icyTitleTimer = Timer(_icyTitleDelay, () {
      if (gen != _icyGen) return;
      _onIcyTitle(track);
    });
  }

  void _stopIcyReader() {
    _icyGen++;
    _icyTitleTimer?.cancel();
    _icyTitleTimer = null;
    final r = _icyReader;
    _icyReader = null;
    if (r != null) unawaited(r.stop());
  }

  /// ICY 标题变化：与 libmpv 的 media-title 走同一套消费逻辑
  /// （曲目历史 + 歌词锚点 + 通知栏/锁屏卡片）
  void _onIcyTitle(String raw) {
    final track = raw.trim();
    if (track.isEmpty || track == _lastMediaTitle) return;
    _lastMediaTitle = track;
    if ((_currentChannel?.isRadio ?? false) && !isJunkTrack(track)) {
      _radioTracks.remove(track);
      _radioTracks.insert(0, track);
      if (_radioTracks.length > 20) _radioTracks.removeLast();
      RadioLyrics.instance.onTrack(
        track,
        _videoController?.value.position ?? Duration.zero,
      );
      _scheduleDisplayTrack(track);
      notifyListeners();
    }
    _syncAudioNotification();
  }

  /// 曲目上台：非电台（视频）立即显示；电台交给 RadioLyrics 决定
  /// （它按「本台歌词偏移」把新歌压后台预读、到点才上台），上台时
  /// [_onRadioLyricsChanged] 会把标题同步过来
  void _scheduleDisplayTrack(String track) {
    final isRadio = _currentChannel?.isRadio ?? false;
    if (!isRadio) {
      _displayTrack = track;
      return;
    }
    if (isJunkTrack(track)) {
      _displayTrack = '';
      return;
    }
    // 进台第一首没有「上一首」可留，直接显示；之后的等 RadioLyrics 上台
    if (_displayTrack.isEmpty) _displayTrack = track;
  }

  /// RadioLyrics 状态变化：新歌正式上台（延迟到点）时同步标题。
  /// 歌名、歌词、通知卡片三者用同一个时刻切换
  void _onRadioLyricsChanged() {
    if (!(_currentChannel?.isRadio ?? false)) return;
    final t = RadioLyrics.instance.currentTrack;
    if (t.isEmpty || t == _displayTrack) return;
    _displayTrack = t;
    _syncAudioNotification();
    notifyListeners();
  }

  /// 通知栏/锁屏卡片：只在电台域出现（电视正常播放有画面，不需要）。
  /// 台名 + 当前曲目 + 播放态，变化时才推给原生，避免每 500ms 跨通道。
  void _syncAudioNotification() {
    // 电视/盒子不做后台播放：没有通知栏，息屏也不该挂着前台服务
    if (!_androidNative || _isTv) return;
    // 用户主动关掉了卡片：等他回 App 重新播放，不要自动弹回来
    if (_audioCardClosed) return;
    final ch = _currentChannel;
    if (ch == null || !ch.isRadio) {
      if (_lastAudioSig.isNotEmpty) {
        _lastAudioSig = '';
        unawaited(audioStop());
      }
      return;
    }
    // Android 13+ 没授 POST_NOTIFICATIONS 时，卡片与锁屏控件都不会出现
    // （前台服务照跑，但系统把通知吞了）——首次进电台先申请
    unawaited(_ensureNotifPermission());
    final icy = _displayTrack;
    final program = (icy.isNotEmpty && !isJunkTrack(icy))
        ? icy
        : (currentProgram?.title ?? '');
    final name = ChannelAlias.displayName(ch);
    final sig = '${ch.id}|$name|$program|${isPlaying ? 1 : 0}';
    if (sig == _lastAudioSig) return;
    _lastAudioSig = sig;
    // 台标：源里给的优先，其次 Radio Browser 索引（与 ChannelBadge 同源）；
    // 原生下载做卡片大图 + 锁屏封面，失败回落应用图标
    final logoUrl = ch.logoUrl.isNotEmpty ? ch.logoUrl : RadioLogo.logoFor(ch);
    unawaited(audioNotify(
      name: name,
      program: program,
      playing: isPlaying,
      logoUrl: logoUrl,
    ));
  }

  /// 通知栏按钮回调：只在本域内换台，播完关卡片
  void _onAudioCommand(String cmd) {
    // 卡片只属于电台域。万一有残留卡片（刚切到视频台、原生还没收到
    // stop），上一台/下一台也不能把视频台切走
    final radio = _currentChannel?.isRadio ?? false;
    switch (cmd) {
      case 'playpause':
        unawaited(togglePlayPause());
      case 'prev':
        if (radio) unawaited(playAdjacentChannel(-1));
      case 'next':
        if (radio) unawaited(playAdjacentChannel(1));
      case 'stop':
        // ❌ = 与退出卡片上「退出」完全同一条流程（用户口径）：
        // 停内核 → 收前台服务 → 结束 Activity → 杀进程。
        // 以前只做「暂停 + 收卡片」，用户看到的是「后台还活着」，
        // 自然就认为「叉没退出去」
        unawaited(_quitFromCard());
      case 'restore':
        // 原生侧负责把界面拉回前台，这里只需要刷新一次状态
        notifyListeners();
    }
  }

  /// 卡片 ❌：走退出流程（停播 → 关服务 → 由界面层结束 Activity/杀进程）
  Future<void> _quitFromCard() async {
    await shutdownForExit();
    final cb = onCardExit;
    if (cb == null) {
      _exitFromCard();
      return;
    }
    try {
      await cb();
    } catch (_) {}
  }

  /// 通知卡片 ❌ 的旧实现（只暂停 + 收卡片），仅作无界面回调时的兜底。
  /// 必须**无条件**把内核停下来。
  ///
  /// 以前这里是 `if (isPlaying) togglePlayPause()`。后台换台失败正在自动
  /// 重试时 `isPlaying` 是 false，于是什么都没停：卡片收了、声音还在，
  /// 用户只能杀进程——再从桌面点图标就是一个新内核 + 旧内核同时在响
  /// （用户实测「退不出去，再开一个出现两个声音」）。
  void _exitFromCard() {
    _audioCardClosed = true;
    _cardExitAt = DateTime.now();
    // 作废所有在飞的播放流程：❌ 到达时后台换台可能正跑到一半
    // （预检 / 建内核），这些流程的每个 await 检查点都会
    // 因代际变化退出。没有这一刀，迟到的换台会建出新内核开播——
    // 卡片没了、界面显示暂停、声音却还在响（用户实测）
    _playGeneration++;
    _autoRetryTimer?.cancel();
    _autoRetryTimer = null;
    _softErrTimer?.cancel();
    _softErrTimer = null;
    _softErrPending = false;
    _softErrSecondRound = false;
    _autoReloadCount = 0;
    final vc = _videoController;
    if (vc != null) unawaited(vc.pause());
    _state = PlayerState.paused;
    _lastError = null;
    _lastAudioSig = '';
    // 兜底硬停：pause 在内核初始化中途不保证生效，只有把内核整个释放
    // 才能保证「后台一定没声」。回前台再按播放会重建内核
    unawaited(_hardStopForCardExit());
    notifyListeners();
  }

  /// 卡片 ❌ 之后的兜底硬停：先 pause，再释放内核，最后收前台服务。
  /// 任何一步失败都不阻塞下一步（各自带超时）。
  Future<void> _hardStopForCardExit() async {
    try {
      await _videoController
          ?.pause()
          .timeout(const Duration(milliseconds: 500));
    } catch (_) {}
    try {
      await _disposeVideoController().timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      await audioStop().timeout(const Duration(milliseconds: 500));
    } catch (_) {}
  }

  /// 真正退出应用前调用：把播放停干净 + 收掉前台服务。
  ///
  /// 安卓上点「退出」只是 finish Activity，FlutterEngine 与 Dart isolate
  /// 一起被销毁时 mpv 的原生实例不保证释放——声音继续响，再从桌面点图标
  /// 就成了两路同时在放。必须在销毁前主动 pause + stop 服务。
  Future<void> shutdownForExit() async {
    _audioCardClosed = true;
    _cardExitAt = DateTime.now();
    // 退出前：先保存录制，再通知投屏发送端断开（设备即将消失）
    try {
      await finishForExit('退出程序');
    } catch (_) {}
    // 作废在飞的换台（同 _exitFromCard），然后**真正释放内核**：
    // 只 pause 的话 isolate 销毁后 mpv 原生实例的清理没有着落，
    // 进程残留 + 再次启动就是两路声音甚至起播崩溃
    _playGeneration++;
    _autoRetryTimer?.cancel();
    _autoRetryTimer = null;
    _softErrTimer?.cancel();
    _softErrTimer = null;
    try {
      await _videoController
          ?.pause()
          .timeout(const Duration(milliseconds: 400));
    } catch (_) {}
    try {
      await _disposeVideoController().timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      await audioStop().timeout(const Duration(milliseconds: 400));
    } catch (_) {}
    // 内核已释放：电台 HLS 代理随之关停（进程马上销毁，不等结果）
    unawaited(RadioHlsProxy.stop());
    // 给原生侧留一点收尾时间（服务 stopForeground / mpv 线程退出）
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }

  // ---------- 睡眠定时（方案 12.4 / 13.3：睡前听广播的高频场景） ----------

  Timer? _sleepTimer;
  DateTime? _sleepAt;
  SleepAction _sleepAction = SleepAction.pause;

  /// 到点动作（设置面板可切换，写进 PlayerSettings 跨启动记住）
  SleepAction get sleepAction => _sleepAction;

  /// 定时目标时刻（固定时间点时界面显示「23:30 关闭」）
  DateTime? get sleepAt => _sleepAt;

  /// 每秒刷新的剩余时间（界面倒计时徽标用；不走 notifyListeners，
  /// 免得整棵播放树每秒重建）
  final ValueNotifier<Duration?> sleepCountdown =
      ValueNotifier<Duration?>(null);
  Timer? _sleepTickTimer;

  void _startSleepTick() {
    _sleepTickTimer?.cancel();
    // 先立刻算一次：徽标/卡片不必等第一个整秒才出现
    final first = sleepRemain;
    sleepCountdown.value =
        (first == null || first <= Duration.zero) ? null : first;
    _sleepTickTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      final r = sleepRemain;
      sleepCountdown.value = (r == null || r <= Duration.zero) ? null : r;
      if (r == null) t.cancel();
    });
  }

  /// 剩余时间；null 表示未设定时
  Duration? get sleepRemain {
    final at = _sleepAt;
    if (at == null) return null;
    final d = at.difference(DateTime.now());
    return d.isNegative ? Duration.zero : d;
  }

  static SleepAction _parseSleepAction(String? k) {
    switch (k) {
      case 'exit':
        return SleepAction.exit;
      case 'shutdown':
        return SleepAction.shutdown;
      default:
        return SleepAction.pause;
    }
  }

  static String sleepActionKey(SleepAction a) {
    switch (a) {
      case SleepAction.exit:
        return 'exit';
      case SleepAction.shutdown:
        return 'shutdown';
      case SleepAction.pause:
        return 'pause';
    }
  }

  /// 只改到点动作，不动已设定的时间（设置面板里单独切换时用）
  void setSleepAction(SleepAction action) {
    // 移动端没有关机权限，静默降级为退出（界面也不显示关机项）
    if (action == SleepAction.shutdown && !isDesktop) {
      action = SleepAction.exit;
    }
    if (action == _sleepAction) return;
    _sleepAction = action;
    updateSettings(_settings.copyWith(
      sleepActionKey: sleepActionKey(action),
    ));
    notifyListeners();
  }

  /// 定时关闭：[d] 为 null 表示取消。
  Future<void> setSleepTimer(Duration? d, {SleepAction? action}) =>
      setSleepAt(d == null ? null : DateTime.now().add(d), action: action);

  /// 定时关闭到「某个时刻」（固定时间点，例如今晚 23:30）。
  ///
  /// 到点动作由 [action] 决定（不传则沿用上次选择）：
  /// - [SleepAction.pause]：只暂停播放，程序留着（电台用户多半听着睡着，
  ///   第二天还想接着听）
  /// - [SleepAction.exit]：直接退出应用（看电视睡着不必挂一整夜）
  /// - [SleepAction.shutdown]：先发系统关机命令再退出（桌面端独有）
  Future<void> setSleepAt(DateTime? at, {SleepAction? action}) async {
    if (action != null) _sleepAction = action;
    // 移动端没有「关机」语义（iOS/安卓应用无权关机），降级为退出
    if (_sleepAction == SleepAction.shutdown && !isDesktop) {
      _sleepAction = SleepAction.exit;
    }
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTickTimer?.cancel();

    if (at == null) {
      _sleepAt = null;
      sleepCountdown.value = null;
      updateSettings(_settings.copyWith(sleepAtMs: 0));
      OsdBus.show('已取消定时关闭', icon: Icons.bedtime_outlined);
      notifyListeners();
      return;
    }

    // 已经过了的时刻（手动选到今天凌晨）顺延到明天，别立刻触发
    var target = at;
    if (!target.isAfter(DateTime.now())) {
      target = target.add(const Duration(days: 1));
    }
    _sleepAt = target;
    updateSettings(_settings.copyWith(
      sleepAtMs: target.millisecondsSinceEpoch,
      sleepActionKey: sleepActionKey(_sleepAction),
    ));
    _armSleepTimer(target, announce: true);
    notifyListeners();
  }

  /// 装定时器（设定/重启恢复共用）。
  /// [announce] 为 false 时只静默恢复，不弹 OSD。
  void _armSleepTimer(DateTime target, {bool announce = false}) {
    _sleepTimer?.cancel();
    _startSleepTick();
    final d = target.difference(DateTime.now());
    _sleepTimer = Timer(d.isNegative ? Duration.zero : d, _runSleepAction);
    if (announce) {
      final tail = switch (_sleepAction) {
        SleepAction.pause => '暂停播放',
        SleepAction.exit => '退出应用',
        SleepAction.shutdown => '退出并关机',
      };
      // 一小时内报「45 分钟后」，更远的直接报时刻「23:30」
      final when = d.inMinutes < 60
          ? '${d.inMinutes < 1 ? 1 : d.inMinutes} 分钟后'
          : '${_hhmm(target)}';
      OsdBus.show('$when自动$tail', icon: Icons.bedtime_outlined);
    }
  }

  Future<void> _runSleepAction() async {
    _sleepTimer = null;
    _sleepTickTimer?.cancel();
    _sleepAt = null;
    sleepCountdown.value = null;
    // 先清持久化，避免"到点后又重启"重复触发（退出前必须落盘：
    // ExitGuard 走的是 runner 快速结束进程，dispose 未必来得及写）
    updateSettings(_settings.copyWith(sleepAtMs: 0));
    await flushSettings();

    switch (_sleepAction) {
      case SleepAction.shutdown:
        OsdBus.show('定时关闭：15 秒后关机', icon: Icons.power_settings_new);
        notifyListeners();
        // 关机前先保存录制、再断开投屏并通知发送端（v2.3.67）
        await finishForExit('定时关机');
        // 先发系统命令再退程序：进程先死也不影响系统照常关闭。
        // shutdown /p 立即关机、无系统倒计时通知（2.1.46 定稿）
        if (isDesktop) {
          await shutdownSystem(delaySeconds: 15);
        }
        if (isDesktop) {
          await ExitGuard.quit();
        } else if (!kIsWeb) {
          await SystemNavigator.pop();
        }
        return;
      case SleepAction.exit:
        OsdBus.show('定时关闭：退出应用', icon: Icons.bedtime);
        notifyListeners();
        await finishForExit('定时退出');
        if (isDesktop) {
          await ExitGuard.quit();
        } else if (!kIsWeb) {
          await SystemNavigator.pop();
        }
        return;
      case SleepAction.pause:
        break;
    }
    if (isPlaying) {
      await togglePlayPause();
    }
    OsdBus.show('定时关闭：已暂停播放', icon: Icons.bedtime);
    notifyListeners();
  }

  static String _hhmm(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  /// 启动时恢复上次的定时关闭（重启服务器/客户端都不该把闹钟弄丢）。
  /// 已过期的目标时刻直接清掉，不补触发。
  void _restoreSleepTimer() {
    _sleepAction = _parseSleepAction(_settings.sleepActionKey);
    final ms = _settings.sleepAtMs;
    if (ms <= 0) return;
    final at = DateTime.fromMillisecondsSinceEpoch(ms);
    if (!at.isAfter(DateTime.now())) {
      updateSettings(_settings.copyWith(sleepAtMs: 0));
      return;
    }
    _sleepAt = at;
    _armSleepTimer(at);
  }

  /// 播放/暂停切换
  Future<void> togglePlayPause() async {
    // 网页频道：通过 JS 控制页面内主 <video>（含同源 iframe）
    if (_webPageActive) {
      final eval = _webEval;
      if (eval == null) return;
      try {
        final r = await eval(_webToggleJs);
        // '1' = 切换后已暂停，'0' = 播放中，'2' = 无可见视频（忽略）
        final s = r?.toString();
        if (s == '0' || s == '1') setWebPlaying(s == '0');
      } catch (_) {}
      return;
    }
    if (_videoController == null || !_videoController!.value.isInitialized) {
      // 卡片 ❌ 的兜底硬停会把内核整个释放（pause 在 mpv loadfile 中途
      // 不保证生效）：回前台后按「播放」要在这里重建内核，不能再静默
      // return（用户按了没反应）
      final ch = _currentChannel;
      if (ch != null && ch.streamUrls.isNotEmpty) {
        await playChannel(ch);
      }
      return;
    }
    if (_videoController!.value.isPlaying) {
      // 先置标记再 pause：pause 触发的回调里不能把这次当成"外部暂停"
      _userPaused = true;
      _systemPaused = false;
      await _videoController!.pause();
      _state = PlayerState.paused;
    } else {
      // 电台直播流：先尝试原地续播，2 秒没起来再整段重载（待办 M）。
      //
      // 为什么不能一律 unpause：断流（网络抖动）之后到服务器的连接其实
      // 已经死了，`play()` 只是把 pause 拍回去，拿着一条不存在的连接
      // 干等，恢复无声。但反过来一律重载也不对——连蓝牙、来电报这类
      // 系统抢占音频焦点只是把播放器暂停了，连接是好的，重载只会让
      // 用户白等一次缓冲（用户实测：暂停再点播放，界面显示"重新载入"）。
      // 所以先 play() 快速续播，2 秒后仍没声音/进度才回落到重载。
      // 电视频道不动：暂停放视频是常见操作，恢复不能把画面拉回直播头。
      final ch = _currentChannel;
      if (ch != null && ch.isRadio) {
        _audioCardClosed = false;
        // 系统抢焦点（蓝牙音箱连上/来电）导致的暂停：音频输出已和新路由
        // 脱钩，原地 play() 会"显示在播却没声音"（用户实测，只能重新选台
        // 才恢复）。这种情况直接重建内核，OSD 用「恢复声音」而不是「重载」
        if (_audioRebuildNeeded) {
          _audioRebuildNeeded = false;
          _systemPaused = false;
          OsdBus.show('正在恢复声音', icon: Icons.volume_up);
          await _autoReloadCurrent(force: true);
          return;
        }
        // 先原地续播：蓝牙连接 / 来电报 / 其它 App 抢音频焦点导致的系统
        // 暂停，底层连接通常还活着，整段重载既慢又白等一次缓冲。
        // 只有续播 2 秒后仍没起来（真断流）才回落到整段重载（待办 M）。
        final vc = _videoController!;
        final gen = _playGeneration;
        _userPaused = false;
        _systemPaused = false;
        _state = PlayerState.playing;
        notifyListeners();
        try {
          await vc.play();
        } catch (_) {
          await reloadCurrentChannel();
          return;
        }
        unawaited(Future<void>(() async {
          await Future<void>.delayed(const Duration(seconds: 2));
          if (gen != _playGeneration) return;
          if (!identical(vc, _videoController)) return;
          final v = vc.value;
          if (v.isPlaying || v.hasError) return;
          await _autoReloadCurrent();
        }));
        return;
      }
      await _videoController!.play();
      _state = PlayerState.playing;
      _userPaused = false;
      _systemPaused = false;
      // 用户重新开始播：允许卡片重新出现（此前按过 ❌ 收起来过）
      _audioCardClosed = false;
    }
    notifyListeners();
  }

  /// 设置音量 (0.0 - 1.0)
  Future<void> setVolume(double value) async {
    _volume = value.clamp(0.0, 1.0);
    // 音量被外部调大时自动解除静音标记
    if (_volume > 0.01) _isMuted = false;
    if (_webPageActive) {
      // 网页频道：只写页面 video 音量。系统音量与 WebView2 子进程
      // 音频叠加会造成双重衰减；且不动系统音量，不影响其它程序
      _applyWebVolume();
    } else {
      // 只调播放器自身增益，**不动系统音量**：
      // ① 摸鱼/静音以前调系统音量，进程异常退出后整机音量停在 0，
      //    下次启动读到 0 就"播放没有声音"（用户实测踩过）；
      // ② 也不该影响用户其它程序的声音
      try {
        await _videoController?.setVolume(_volume);
      } catch (_) {}
    }
    // 记住用户调的音量（走既有写盘去抖，连滑只落一次盘）；
    // 静音值不记——落盘处有 >0.01 门槛，这里避免无谓的调度
    if (_volume > 0.01) _scheduleSaveSettings();
    notifyListeners();
  }

  /// 把当前音量/静音状态写入页面内所有 video（递归同源 iframe）
  void _applyWebVolume() {
    final eval = _webEval;
    if (eval == null) return;
    final v = _volume.toStringAsFixed(3);
    final m = _volume <= 0.01 ? 'true' : 'false';
    eval('(function(){window.__omVol=$v;'
        'function av(root){var out=Array.prototype.slice.call('
        'root.querySelectorAll("video"));var f=root.querySelectorAll("iframe");'
        'for(var i=0;i<f.length;i++){try{var d=f[i].contentDocument;'
        'if(d)out=out.concat(av(d));}catch(e){}}return out;}'
        'var vs=av(document);for(var i=0;i<vs.length;i++){'
        'try{vs[i].volume=$v;vs[i].muted=$m;}catch(e){}}})();');
  }

  /// 静音/恢复（M 键）
  Future<void> toggleMute() async {
    if (_isMuted) {
      _isMuted = false;
      // 恢复到静音前的音量；之前音量接近 0 则恢复默认
      final restore = _volumeBeforeMute <= 0.01 ? 0.8 : _volumeBeforeMute;
      await setVolume(restore);
      // 面板平时是隐藏的，按键切换必须给即时反馈（待办 H 上半）
      OsdBus.show('已取消静音', icon: Icons.volume_up);
    } else {
      _volumeBeforeMute = _volume;
      _isMuted = true;
      await setVolume(0.0);
      OsdBus.show('已静音（画面右上角有常驻提示）', icon: Icons.volume_off);
    }
    notifyListeners();
  }

  /// 设置指定静音状态（DLNA 发送端调用，与当前状态相同则不动作）
  Future<void> setMuted(bool muted) async {
    if (_isMuted == muted) return;
    await toggleMute();
  }

  /// 设置亮度 (0.0 - 1.0)
  Future<void> setBrightness(double value) async {
    _brightness = value.clamp(0.0, 1.0);
    // Windows 走 App 内遮罩（见 [_useAppInternalBrightness]）跳过原生；
    // Android/iOS 写窗口亮度，退出 App 自动恢复系统亮度
    final skipNative = _useAppInternalBrightness;
    if (!skipNative) {
      try {
        await ScreenBrightness.instance
            .setApplicationScreenBrightness(_brightness);
      } catch (_) {}
    }
    // 网页频道：仅 Windows 的 WebView2 原生 HWND 不受系统亮度影响，
    // 用 CSS filter 调光；Android 的窗口亮度对 WebView 同样生效，不再叠加
    if (_webPageActive) _applyWebBrightness();
    // 记住用户调的亮度（与音量一致）
    _scheduleSaveSettings();
    notifyListeners();
  }

  /// 网页频道：把亮度写入所有 video 的 CSS filter。
  /// 仅 Windows（WebView2 不透传窗口亮度）；Android 走窗口亮度，无需叠加。
  void _applyWebBrightness() {
    if (!_useAppInternalBrightness) return;
    final eval = _webEval;
    if (eval == null) return;
    final b = _brightness.toStringAsFixed(3);
    eval('(function(){function av(root){var out=Array.prototype.slice.call('
        'root.querySelectorAll("video"));var f=root.querySelectorAll("iframe");'
        'for(var i=0;i<f.length;i++){try{var d=f[i].contentDocument;'
        'if(d)out=out.concat(av(d));}catch(e){}}return out;}'
        'var vs=av(document);for(var i=0;i<vs.length;i++){'
        'try{vs[i].style.filter="brightness(" + $b + ")";}catch(e){}}})();');
  }

  /// 调节音量增量
  Future<void> adjustVolume(double delta) async {
    await setVolume(_volume + delta * _settings.gestureSensitivity);
  }

  /// 调节亮度增量
  Future<void> adjustBrightness(double delta) async {
    await setBrightness(_brightness + delta * _settings.gestureSensitivity);
  }

  /// 切换全屏（仅桌面端）
  /// 全屏切换进行中：窗口样式连续变更期间（mpv 渲染线程/WebView2 子
  /// 窗口都在响应 WM_SIZE），再次切换极易把渲染端打出访问冲突
  /// （实测：网页直播里遥控器 OK 全屏，0xc0000005 直接退进程）
  bool _fsToggling = false;

  /// 进入全屏前的 Windows 前置动作：清掉 frameless 标志。
  ///
  /// window_manager 的原生 `SetFullScreen()` 里，整段「设置全屏尺寸/样式」
  /// 的逻辑被 `if (!is_frameless_)` 包着——**frameless 窗口调它是空操作**。
  /// 本应用为了去掉窗口四周残留的 8px 系统描边，启动时调了
  /// `setAsFrameless()`（v2.3.36），结果双击画面、控制栏全屏按钮全部失效
  /// （v2.3.36 实测回归）。`setTitleBarStyle()` 内部第一行就是
  /// `is_frameless_ = false`，所以每次进入全屏前先走一遍 hidden，
  /// 让原生全屏分支重新可用。
  Future<void> _prepareFullscreenEnter() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return;
    try {
      await windowManager.setTitleBarStyle(TitleBarStyle.hidden);
    } catch (_) {}
  }

  Future<void> toggleFullscreen() async {
    if (!isDesktop) return;
    if (_fsToggling) return; // 切换未落地前的连按全部忽略
    _fsToggling = true;
    try {
      // 先让按键回调这轮事件循环走完：在输入分发的调用栈里直接改窗口
      // 样式，等于一边处理消息一边销毁/重建窗口结构，是崩溃的高发姿势
      await Future<void>.delayed(Duration.zero);
      // 小窗状态下按 F/F11 或双击画面：全屏没有意义（窗口只有 420×236），
      // 先恢复原窗口，避免 miniWindow 与全屏状态并存
      // （否则全屏后左上角仍挂着「恢复窗口」按钮、双击又变成缩窗）
      if (_miniWindow) {
        await toggleMiniWindow();
        return;
      }
      _isFullscreen = !_isFullscreen;
      if (_isFullscreen) await _prepareFullscreenEnter();
      await windowManager.setFullScreen(_isFullscreen);
      // 三个原生窗口操作之间各隔一帧，让 WM_SIZE/WM_STYLECHANGED 消息
      // 排队处理完再动下一个，不再一次性全砸进同一轮消息循环
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await _applyAlwaysOnTop();
      if (!_isFullscreen) {
        // 退出全屏后恢复隐藏式标题栏（与启动默认一致）
        await Future<void>.delayed(const Duration(milliseconds: 60));
        // 兜底：还原矩形若被记成小窗尺寸，强制回到固定窗口大小
        await _ensureWindowedSize();
        await _restoreHiddenChrome();
      }
      notifyListeners();
    } finally {
      _fsToggling = false;
    }
  }

  /// 恢复「无标题栏」窗口外观，并去掉 Windows 的残留描边。
  ///
  /// window_manager 的 [TitleBarStyle.hidden] 在 Windows 上是靠 WM_NCCALCSIZE
  /// 把客户区往下压：顶部不留、**左/右/下各留 8px 非客户区**（那是给拖边
  /// 缩放留的命中区）。于是窗口化时看起来是「左边、右边、下边有框，上边
  /// 没有框」。本窗口本来就 `setResizable(false)`（固定 1280×720），这 8px
  /// 既不承担缩放也无任何用处，纯视觉瑕疵。
  ///
  /// [WindowManager.setAsFrameless] 让 WM_NCCALCSIZE 直接返回 0（客户区 =
  /// 整窗），四周一起干净。**注意**：`setTitleBarStyle()` 内部会把
  /// `is_frameless_` 重置为 false，所以每次恢复 hidden 之后都必须再调一次。
  Future<void> _restoreHiddenChrome() async {
    await windowManager.setTitleBarStyle(TitleBarStyle.hidden);
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
      await windowManager.setAsFrameless();
    }
  }

  /// 若当前处于全屏则退出全屏（用于返回键/ESC）
  Future<bool> exitFullscreenIfNeeded() async {
    if (!_isFullscreen || _fsToggling) return false;
    _fsToggling = true;
    try {
      _isFullscreen = false;
      await windowManager.setFullScreen(false);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await _applyAlwaysOnTop();
      // 退出全屏后恢复隐藏式标题栏（与启动默认一致）
      await Future<void>.delayed(const Duration(milliseconds: 60));
      // 兜底：还原矩形若被记成小窗尺寸，强制回到固定窗口大小
      await _ensureWindowedSize();
      await _restoreHiddenChrome();
      notifyListeners();
      return true;
    } finally {
      _fsToggling = false;
    }
  }

  // ==================== 锁定 / 小窗 / 重载 ====================

  /// 频道锁定：屏蔽遥控器误触。锁定期间除「返回键」/ L 键解锁外，
  /// 切台、切源、播放控制、打开面板全部忽略
  bool _locked = false;
  bool get locked => _locked;

  void toggleLock() {
    _locked = !_locked;
    OsdBus.show(_locked ? '已锁定，按返回键或 L 键解锁' : '已解锁',
        icon: _locked ? Icons.lock : Icons.lock_open);
    notifyListeners();
  }

  void unlock() {
    if (!_locked) return;
    _locked = false;
    OsdBus.show('已解锁', icon: Icons.lock_open);
    notifyListeners();
  }

  /// 小窗播放（仅桌面端）：窗口缩成 420×236 并置顶，再点一次恢复原尺寸
  bool _miniWindow = false;
  bool get miniWindow => _miniWindow;
  Size _sizeBeforeMini = const Size(1280, 720);

  /// 进小窗前的窗口状态：退出时原样恢复——
  /// 原来全屏就回全屏，原来最大化就回最大化，原来是普通窗口就回原尺寸
  bool _wasFullscreenBeforeMini = false;
  bool _wasMaximizedBeforeMini = false;

  /// 切换小窗的重入保护：setSize 是异步的，连点「小窗播放/恢复窗口」
  /// 会在上一次还没完成时再次进入，第二次 getSize() 抓到的是小窗尺寸——
  /// 之后每次恢复都回小窗大小（用户实测「退出小窗后记住了小窗尺寸」）
  bool _miniToggling = false;
  static const _miniSize = Size(420, 236);

  bool _isMiniLikeSize(Size s) =>
      (s.width - _miniSize.width).abs() < 16 &&
      (s.height - _miniSize.height).abs() < 16;

  /// 窗口化时的标准尺寸（固定大小，不支持拖边缩放）
  static const _windowedSize = Size(1280, 720);

  /// 退出全屏后的尺寸兜底。
  ///
  /// Windows 是全屏退出时按「进入全屏那一刻记录的窗口矩形」还原。如果那次
  /// 进全屏是从小窗（420×236）直接切过去的，还原出来就是小窗大小，桌面
  /// 左右都露出来（用户实测「全屏↔窗体↔小窗切几次后，窗体模式变成小窗
  /// 大小」）。这里统一校验：不像正常窗口就强制改回固定窗口尺寸并居中。
  Future<void> _ensureWindowedSize() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return;
    try {
      final s = await windowManager.getSize();
      // 宽度明显小于正常窗口，或正好是小窗尺寸：都算被污染
      if (s.width < 900 || _isMiniLikeSize(s)) {
        await windowManager.setResizable(true);
        await windowManager.setSize(_windowedSize);
        await windowManager.center();
        await windowManager.setResizable(false);
      }
    } catch (_) {}
  }

  Future<void> toggleMiniWindow() async {
    if (!isDesktop || _miniToggling) return;
    _miniToggling = true;
    _miniWindow = !_miniWindow;
    try {
      if (_miniWindow) {
        // 记住进小窗前的状态，退出时原样恢复（全屏↔最大化↔普通窗口）
        _wasFullscreenBeforeMini = await windowManager.isFullScreen();
        _wasMaximizedBeforeMini = await windowManager.isMaximized();
        // 全屏时任务栏被盖住、无法操作小窗，先退出全屏；
        // 最大化状态下 Windows 会忽略 setSize（窗口仍铺满），也先还原
        if (_wasFullscreenBeforeMini) {
          _isFullscreen = false;
          await windowManager.setFullScreen(false);
          await _restoreHiddenChrome();
        }
        if (_wasMaximizedBeforeMini) {
          await windowManager.unmaximize();
        }
        final cur = await windowManager.getSize();
        // 极端情况下窗口已经是小窗尺寸（上一次切换被打断）：
        // 此时不能再把它记成「原尺寸」，否则恢复永远回到小窗
        if (!_isMiniLikeSize(cur)) {
          _sizeBeforeMini = cur;
        }
        await windowManager.setAlwaysOnTop(true);
        // 固定尺寸：小窗 420×236 不可拖边缩放（防面板变形/文字堆叠）
        await windowManager.setResizable(true);
        await windowManager.setSize(_miniSize);
        await windowManager.setResizable(false);
      } else {
        if (_wasFullscreenBeforeMini) {
          // 原来就是全屏：直接回全屏。
          //
          // 但**必须先恢复窗口尺寸再进全屏**：Windows 记的是「进全屏前的
          // 窗口矩形」，此刻窗口还是 420×236，直接 setFullScreen(true)
          // 会让它把还原矩形记成小窗尺寸——下次退全屏就变成小窗大小
          // （用户复现链：全屏→小窗→按 F 回全屏→再退全屏，窗口只剩
          // 420×236，桌面两侧全露出来）
          _wasFullscreenBeforeMini = false;
          _wasMaximizedBeforeMini = false;
          var target = _sizeBeforeMini;
          if (_isMiniLikeSize(target) || target.width < 900) {
            target = _windowedSize;
          }
          await windowManager.setResizable(true);
          await windowManager.setSize(target);
          await windowManager.setResizable(false);
          // 让 WM_SIZE 处理完再切全屏，避免两条窗口消息互相覆盖
          await Future<void>.delayed(const Duration(milliseconds: 60));
          _isFullscreen = true;
          await windowManager.setAlwaysOnTop(false);
          await _prepareFullscreenEnter();
          await windowManager.setFullScreen(true);
        } else {
          // _sizeBeforeMini 若已被污染成小窗尺寸，退回默认窗口大小
          if (_isMiniLikeSize(_sizeBeforeMini)) {
            _sizeBeforeMini = const Size(1280, 720);
          }
          await windowManager.setResizable(true);
          await windowManager.setSize(_sizeBeforeMini);
          // 窗口固定尺寸（不再支持最大化），原最大化状态直接还原成普通窗口
          _wasMaximizedBeforeMini = false;
          await windowManager.setResizable(false);
          await _applyAlwaysOnTop();
        }
      }
    } catch (_) {}
    _miniToggling = false;
    notifyListeners();
  }

  /// 网页频道重载序号：每次重载 +1，播放页据此重建网页控件（页面重新加载）
  int _webReloadSerial = 0;
  int get webReloadSerial => _webReloadSerial;

  /// 当前频道的自动重载次数（网页卡死看门狗用，换频道清零）
  int _autoReloadCount = 0;
  int get autoReloadCount => _autoReloadCount;

  void markAutoReload() => _autoReloadCount++;

  /// 清零自动重载次数：网页看门狗连续稳定播放足够久后调用，
  /// 让次数预算只约束「连续失败」，不约束整场会话
  void clearAutoReload() {
    if (_autoReloadCount == 0) return;
    _autoReloadCount = 0;
  }

  // ==================== 音频直播「假死」判定 ====================
  //
  // 电台是纯音频 HLS/ICY 流，mpv 偶尔会甩一个 hasError（解复用 EOF、
  // 播放列表 reload 瞬间的错误），声音其实一直没断。旧逻辑一见 hasError
  // 就进 error → 3 秒后重建播放器：用户看到的是「显示重试、后台还在响、
  // 再等一会儿声音断掉」。
  //
  // 现在的判定：出错时如果播放位置还在推进，就当软错误忽略，6 秒后复检；
  // 复检仍不推进才真正走重试（真断流位置会停在原地，兜底不会丢）。
  bool _softErrPending = false;
  Timer? _softErrTimer;

  /// 电台第二轮复检标志：AAC 坏包偶尔扎堆出现，一轮宽限里
  /// 「既没进度又在报错」不代表流真断了，再给一轮 4 秒复检
  bool _softErrSecondRound = false;

  /// 当前播放实例的创建时刻：判断「起播阶段」用（起播阶段的偶发解码
  /// 报错要更宽容，见 _onVideoListener 的错误判定）
  DateTime? _instanceBornAt;

  /// 重载当前频道：网页频道整页重新载入（站点脚本随后按频道名重新点台），
  /// 直播流频道从第一个源重新播放。底部面板「重载」按钮与网页卡死
  /// 看门狗都走这里
  Future<void> reloadCurrentChannel() async {
    final channel = _currentChannel;
    if (channel == null) return;
    // 投屏接收中：播放会话由发送端控制，本地重载只会与发送端进度
    // 脱钩，直接忽略（投屏卡顿由投屏看门狗自愈，或发送端重新推流）
    if (_isCasting) return;
    // 手动重载必须清零自动重试计数：以前次数用尽后停在错误页，点「重试」
    // 仍沿用旧计数，一失败立刻又判「链接失效」，看起来就是按钮没反应
    _autoReloadCount = 0;
    _liveEofReloads = 0;
    _lastLiveEofReloadAt = null;
    OsdBus.show('正在重载「${channel.name}」', icon: Icons.refresh);
    if (_webPageActive) {
      _webReloadSerial++;
      setWebForeground(false);
      _webPlaying = false;
      notifyListeners();
      return;
    }
    _sourceIndex = 0;
    await _playCurrentSource();
  }

  /// 播放失败统一入口：「失败自动重载」开启且次数未用尽时，3 秒后自动
  /// 重载当前频道（从第一个源重新拉流，与手动点「重载」一致）；
  /// 次数用尽仍失败则判定链接失效，停留错误页等用户手动处理。
  /// 与网页频道卡死自动重载共用同一开关与次数（autoReloadStall/retryTimes）
  /// 误判纠正：底层其实在播（或有进度），把界面从错误态拉回来。
  ///
  /// 触发场景（用户实测）：电台切台/切引擎瞬间，底层抛一次解码 error，
  /// 界面进了「重试」甚至错误页，但声音从头到尾没断。既然流是活的，
  /// 就别让用户看着重试卡片听广播。
  void _recoverFromSoftError() {
    _softErrPending = false;
    _softErrSecondRound = false;
    _softErrTimer?.cancel();
    _softErrTimer = null;
    _autoRetryTimer?.cancel();
    _autoRetryTimer = null;
    _autoReloadCount = 0;
    if (_state == PlayerState.error) {
      _state = PlayerState.playing;
      _lastError = null;
      OsdBus.show('已恢复播放', icon: Icons.play_circle_fill);
      notifyListeners();
    }
  }

  void _enterErrorOrRetry() {
    _autoRetryTimer?.cancel();
    _autoRetryTimer = null;
    final total = _settings.retryTimes;
    WebDiag.log('play_err', 'ch=${_currentChannel?.name ?? '-'}');
    // 后台（通知卡片在操作）不重试。
    //
    // 后台没有界面可看，重试只会让卡片在「播放/暂停」之间反复闪、声音
    // 断断续续，三五个来回之后用户只会觉得「它一直在重试、退不出去」
    // （实测）。停到暂停态，卡片上的按钮会变成「播放」——用户想再试
    // 自己点一下即可，比自动转圈可控。
    if (_isBackgroundNow && !_isCasting) {
      _state = PlayerState.paused;
      _lastError = null;
      notifyListeners();
      return;
    }
    if (_settings.autoReloadStall &&
        total > 0 &&
        _autoReloadCount < total &&
        _currentChannel != null &&
        !_isCasting) {
      _autoReloadCount++;
      final n = _autoReloadCount;
      if (_currentChannel?.isRadio ?? false) {
        CastLog.write('radio retry $n/$total '
            'ch=${_currentChannel?.name ?? '-'}');
      }
      // 自动重试期间不再整屏进错误页：启动恢复/网络抖动时错误卡片会闪现
      // 一下又自己恢复（用户实测重进 App 闪「重试」后正常）。保持当前
      // 状态 + OSD 轻提示即可，次数用尽才进错误页等用户手动处理。
      _lastError = null;
      OsdBus.show('连接失败，正在自动重试（第 $n/$total 次）…', icon: Icons.refresh);
      notifyListeners();
      final ch = _currentChannel;
      _autoRetryTimer = Timer(const Duration(seconds: 3), () {
        _autoRetryTimer = null;
        // 期间用户已切台/手动重试/开始投屏：放弃本次自动重试
        if (!identical(_currentChannel, ch) || _isCasting) {
          return;
        }
        // 电台：本机播不了的 HLS 主机已记进 _radioHlsDead，重试前再排一次
        // 源顺序（把它挪到最后），别每一轮都从它开始空等一轮超时。
        final cur = _currentChannel;
        if (cur != null && cur.isRadio) {
          _currentChannel = _preferQtfmHls(cur);
        }
        _sourceIndex = 0;
        _playCurrentSource();
      });
      return;
    }
    _state = PlayerState.error;
    _lastError = _autoReloadCount > 0
        ? '链接失效：已自动重试 $_autoReloadCount 次仍无法播放，请更换频道或检查直播源'
        : null;
    notifyListeners();
  }

  // ==================== 设置持久化 ====================

  static const _kAutoPlayNext = 'settings_auto_play_next';
  static const _kSensitivity = 'settings_sensitivity';
  static const _kAutoHide = 'settings_auto_hide';
  static const _kTuneDwell = 'settings_tune_dwell_ms';
  static const _kLaunchAtStartup = 'settings_launch_at_startup';
  static const _kStartFullscreen = 'settings_start_fullscreen';
  static const _kShowClock = 'settings_show_clock';
  static const _kAlwaysOnTop = 'settings_always_on_top';
  static const _kDlnaEnabled = 'settings_dlna_enabled';
  static const _kDefaultVolume = 'settings_default_volume';
  /// App 内最近一次调过的播放器音量（非静音值才写）。
  /// 以前启动只读系统音量，用户侧滑调大的增益没有落点，重启就回旧值
  /// （安卓电台实测反馈：调大→退出→重进又变小）。
  static const _kLastVolume = 'settings_last_volume';
  /// App 内最近一次调过的亮度（与音量一致）。
  static const _kLastBrightness = 'settings_last_brightness';
  static const _kDefaultBrightness = 'settings_default_brightness';
  static const _kSourceTimeout = 'settings_source_timeout_seconds';
  static const _kBufferSeconds = 'settings_buffer_seconds';
  static const _kUiScale = 'settings_ui_scale';
  static const _kUiScaleAuto = 'settings_ui_scale_auto';
  static const _kRemoteAdmin = 'settings_remote_admin';
  static const _kWebEnabled = 'settings_web_enabled';
  static const _kWebLegacyRender = 'settings_web_legacy_render';
  static const _kWebHardwareAccel = 'settings_web_hardware_accel';
  static const _kAutoReloadStall = 'settings_auto_reload_stall';
  static const _kRetryTimes = 'settings_retry_times';
  static const _kCastEndWait = 'settings_cast_end_wait_seconds';
  static const _kSleepAction = 'settings_sleep_action';
  static const _kSleepAt = 'settings_sleep_at_ms';
  static const _kResumeLastChannel = 'settings_resume_last_channel';
  static const _kCloseToTray = 'settings_close_to_tray';
  static const _kFishHotkey = 'settings_fish_hotkey';
  static const _kLyricsEnabled = 'settings_lyrics_enabled';
  static const _kLyricsOffset = 'settings_lyrics_offset_ms';
  static const _kLyricsVariant = 'settings_lyrics_variant';
  static const _kShowWebNativeToggle = 'settings_show_web_native_toggle';
  static const _kHideUnavailable = 'settings_hide_unavailable_channels';
  static const _kReservationRecord = 'settings_reservation_record';
  static const _kRecordSaveDir = 'settings_record_save_dir';
  static const _kCastRecordFullSpeed = 'settings_cast_record_full_speed';
  // 旧单列表收藏键已迁到 SceneFavorites（omi_scene_favorites_v1），
  // 迁移逻辑在 SceneFavorites.ensure()，这里不再读

  /// 投屏结束后等待档位只认五档：0 / 60 / 300 / 600 / -1。
  /// 老版本存过 5、30 秒，统一归到"马上返回"（0），避免出现
  /// 界面里没有对应选项的野值。
  static int _normalizeCastWait(int v) {
    if (v < 0) return -1;
    if (v == 0) return 0;
    if (v == 60 || v == 300 || v == 600) return v;
    return 0;
  }

  Future<void> _loadSettings() async {
    try {
      final p = await SharedPreferences.getInstance();
      _settings = PlayerSettings(
        autoPlayNext: p.getBool(_kAutoPlayNext) ?? true,
        gestureSensitivity: p.getDouble(_kSensitivity) ?? 1.0,
        autoHideDelay: p.getInt(_kAutoHide) ?? 3000,
        tuneDwellMs: p.getInt(_kTuneDwell) ?? 2500,
        launchAtStartup: p.getBool(_kLaunchAtStartup) ?? false,
        startFullscreen: p.getBool(_kStartFullscreen) ?? false,
        showClock: p.getBool(_kShowClock) ?? false,
        // 置顶默认开：避免窗口失焦后快捷键失灵
        alwaysOnTop: p.getBool(_kAlwaysOnTop) ?? true,
        dlnaEnabled: p.getBool(_kDlnaEnabled) ?? true,
        defaultVolume: p.getDouble(_kDefaultVolume) ?? 0.8,
        defaultBrightness: p.getDouble(_kDefaultBrightness) ?? 0.8,
        sourceTimeoutSeconds: p.getInt(_kSourceTimeout) ?? 5,
        bufferSeconds: p.getInt(_kBufferSeconds) ?? 5,
        uiScale: p.getDouble(_kUiScale) ?? 1.0,
        uiScaleAuto: p.getBool(_kUiScaleAuto) ?? true,
        remoteAdminEnabled: p.getBool(_kRemoteAdmin) ?? true,
        webEnabled: p.getBool(_kWebEnabled) ?? true,
        webLegacyRender: p.getBool(_kWebLegacyRender) ?? false,
        webHardwareAcceleration: p.getBool(_kWebHardwareAccel) ?? true,
        autoReloadStall: p.getBool(_kAutoReloadStall) ?? true,
        retryTimes: p.getInt(_kRetryTimes) ?? 3,
        castEndWaitSeconds: _normalizeCastWait(p.getInt(_kCastEndWait) ?? 0),
        sleepActionKey: p.getString(_kSleepAction) ?? 'pause',
        sleepAtMs: p.getInt(_kSleepAt) ?? 0,
        resumeLastChannel: p.getBool(_kResumeLastChannel) ?? true,
        closeToTray: p.getBool(_kCloseToTray) ?? false,
        fishHotkey: p.getBool(_kFishHotkey) ?? true,
        showWebNativeToggle: p.getBool(_kShowWebNativeToggle) ?? false,
        hideUnavailableChannels: p.getBool(_kHideUnavailable) ?? true,
        lyricsEnabled: p.getBool(_kLyricsEnabled) ?? false,
        lyricsOffsetMs: p.getInt(_kLyricsOffset) ?? 0,
        lyricsVariant: p.getInt(_kLyricsVariant) ?? 0,
        reservationRecord: p.getBool(_kReservationRecord) ?? false,
        recordSaveDir: p.getString(_kRecordSaveDir) ?? '',
        castRecordFullSpeed: p.getBool(_kCastRecordFullSpeed) ?? false,
      );
      // 录制目录覆盖（桌面端）：必须在任何录制/截图之前生效
      MediaCaptureService.overrideDir =
          isDesktop ? _settings.recordSaveDir : '';
      // 同步独立通知器的初值
      clockVisible.value = _settings.showClock;
      settingsNotifier.value = _settings;
      // ✕ 最小化到托盘：读回设置并同步给关闭拦截（Windows）
      if (isDesktop && kIsWindowsDesktop) {
        TrayService.closeToTray = _settings.closeToTray;
        // 拦截**无条件**开着：关窗事件必须由 onWindowClose 统一分流
        // （隐藏 or 有序退出）。跟着开关一起关掉的话，开关为 false 时
        // 点 ✕ 直接 destroy 窗口，绕过 ExitGuard 的析构顺序 →
        // 网页控件/mpv 线程还在跑就被拆，退出崩溃（0xc0000005）又回来
        unawaited(windowManager.setPreventClose(true));
      }
      // 定时关闭跨启动续上（过期则直接清掉）
      _restoreSleepTimer();
      // App 内上次音量/亮度（启动恢复用）
      _lastVolume = p.getDouble(_kLastVolume);
      _lastBrightness = p.getDouble(_kLastBrightness);
    } catch (_) {}
  }

  /// 设置写盘去抖：连续拨滑块/连点开关只在停手后写一次。
  /// 原来每次变更都 getInstance + 19 次 setXxx，Windows 上 shared_prefs
  /// 是"每次都整文件重写"，播放高负载时这就是卡顿源。
  Timer? _settingsSaveTimer;
  bool _settingsDirty = false;

  void _scheduleSaveSettings() {
    _settingsDirty = true;
    _settingsSaveTimer?.cancel();
    _settingsSaveTimer = Timer(const Duration(milliseconds: 250), () {
      if (!_settingsDirty) return;
      _settingsDirty = false;
      unawaited(_saveSettings());
    });
  }

  /// 立即落盘（退出前用）
  Future<void> flushSettings() async {
    _settingsSaveTimer?.cancel();
    _settingsSaveTimer = null;
    if (!_settingsDirty) return;
    _settingsDirty = false;
    await _saveSettings();
  }

  /// 退出前的收尾：停掉播放内核、落盘设置。
  ///
  /// 退出崩溃的另一半原因是 mpv 的解码/音频线程在引擎 shutdown 期间
  /// 被连带拆除（flutter_windows.dll 内 0xc0000005）。这里主动释放，
  /// 让原生资源先安静下来，再由 ExitGuard 结束进程。
  Future<void> prepareForExit() async {
    try {
      await flushSettings();
    } catch (_) {}
    // 退出前：先保存录制，再通知投屏发送端断开（设备即将消失，不补 alive）
    try {
      await finishForExit('退出程序');
    } catch (_) {}
    // 网页态由播放页负责拆（平台视图随 widget 树销毁），这里只停内核
    try {
      await _disposeVideoController();
    } catch (_) {}
  }

  Future<void> _saveSettings() async {
    try {
      final p = await SharedPreferences.getInstance();
      // 只写变化的键：每个 set 在 Windows 上都是一次平台通道 + 整文件
      // 重写（平台线程 = UI 线程）。一次拨开关把 25 个键全写一遍，在老机器
      // 上就是一两秒的假死。SharedPreferences 本身有内存缓存，get 是同步
      // 且便宜的，比较后再写，通常只落 1 个键。
      Future<void> putBool(String k, bool v) async {
        if (p.getBool(k) == v) return;
        await p.setBool(k, v);
      }

      Future<void> putInt(String k, int v) async {
        if (p.getInt(k) == v) return;
        await p.setInt(k, v);
      }

      Future<void> putDouble(String k, double v) async {
        if (p.getDouble(k) == v) return;
        await p.setDouble(k, v);
      }

      Future<void> putString(String k, String v) async {
        if (p.getString(k) == v) return;
        await p.setString(k, v);
      }

      await putBool(_kShowWebNativeToggle, _settings.showWebNativeToggle);
      await putBool(
          _kHideUnavailable, _settings.hideUnavailableChannels);
      await putBool(_kLyricsEnabled, _settings.lyricsEnabled);
      await putInt(_kLyricsOffset, _settings.lyricsOffsetMs);
      await putInt(_kLyricsVariant, _settings.lyricsVariant);
      await putBool(_kAutoPlayNext, _settings.autoPlayNext);
      await putDouble(_kSensitivity, _settings.gestureSensitivity);
      await putInt(_kAutoHide, _settings.autoHideDelay);
      await putInt(_kTuneDwell, _settings.tuneDwellMs);
      await putBool(_kLaunchAtStartup, _settings.launchAtStartup);
      await putBool(_kStartFullscreen, _settings.startFullscreen);
      await putBool(_kShowClock, _settings.showClock);
      await putBool(_kAlwaysOnTop, _settings.alwaysOnTop);
      await putBool(_kDlnaEnabled, _settings.dlnaEnabled);
      await putDouble(_kDefaultVolume, _settings.defaultVolume);
      // 播放器音量：只在非静音值时记（静音是临时态，不该被当成"上次音量"）
      if (_volume > 0.01) await putDouble(_kLastVolume, _volume);
      await putDouble(_kDefaultBrightness, _settings.defaultBrightness);
      // 亮度与音量同一档，每次调过就记下来
      await putDouble(_kLastBrightness, _brightness);
      await putInt(_kSourceTimeout, _settings.sourceTimeoutSeconds);
      await putInt(_kBufferSeconds, _settings.bufferSeconds);
      await putDouble(_kUiScale, _settings.uiScale);
      await putBool(_kUiScaleAuto, _settings.uiScaleAuto);
      await putBool(_kRemoteAdmin, _settings.remoteAdminEnabled);
      await putBool(_kWebEnabled, _settings.webEnabled);
      await putBool(_kWebLegacyRender, _settings.webLegacyRender);
      await putBool(_kWebHardwareAccel, _settings.webHardwareAcceleration);
      await putBool(_kAutoReloadStall, _settings.autoReloadStall);
      await putInt(_kRetryTimes, _settings.retryTimes);
      await putInt(_kCastEndWait, _settings.castEndWaitSeconds);
      await putString(_kSleepAction, _settings.sleepActionKey);
      await putInt(_kSleepAt, _settings.sleepAtMs);
      await putBool(_kResumeLastChannel, _settings.resumeLastChannel);
      // ✕ 最小化到托盘 / F9 摸鱼：此前从未落盘，重启读回默认值，
      // 用户实测「开关打开点 ✕ 退出后，开关自己变回去」
      await putBool(_kCloseToTray, _settings.closeToTray);
      await putBool(_kFishHotkey, _settings.fishHotkey);
      await putBool(_kReservationRecord, _settings.reservationRecord);
      await putString(_kRecordSaveDir, _settings.recordSaveDir);
      await putBool(_kCastRecordFullSpeed, _settings.castRecordFullSpeed);
    } catch (_) {}
  }

  /// 启动时进入全屏（仅在程序启动时由播放器界面调用一次）。
  /// 必须等窗口与 Flutter 首帧布局稳定后再延迟执行，否则在窗口显示
  /// 瞬间切全屏会出现白屏方块+黑边、视频纹理不渲染（只有声音）。
  /// 直接读持久化值，避免与 _loadSettings() 的异步加载竞态。
  Future<void> applyStartupFullscreen() async {
    if (!isDesktop) return;
    try {
      final p = await SharedPreferences.getInstance();
      final want = p.getBool(_kStartFullscreen) ?? false;
      if (!want) {
        _isFullscreen = false;
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 600));
      final already = await windowManager.isFullScreen();
      if (!already) {
        await _prepareFullscreenEnter();
        await windowManager.setFullScreen(true);
      }
      _isFullscreen = true;
      await _applyAlwaysOnTop();
      notifyListeners();
    } catch (_) {}
  }

  /// 更新设置并持久化（开机启动项会同步到系统）
  void updateSettings(PlayerSettings settings) {
    final lyricsChanged = settings.lyricsEnabled != _settings.lyricsEnabled;
    final launchChanged = settings.launchAtStartup != _settings.launchAtStartup;
    final topChanged = settings.alwaysOnTop != _settings.alwaysOnTop;
    final closeToTrayChanged = settings.closeToTray != _settings.closeToTray;
    final dlnaChanged = settings.dlnaEnabled != _settings.dlnaEnabled;
    final qualityChanged =
        settings.preferredQuality != _settings.preferredQuality;
    final remoteAdminChanged =
        settings.remoteAdminEnabled != _settings.remoteAdminEnabled;
    final webChanged = settings.webEnabled != _settings.webEnabled;
    final lyricsOffsetChanged =
        settings.lyricsOffsetMs != _settings.lyricsOffsetMs;
    final lyricsVariantChanged =
        settings.lyricsVariant != _settings.lyricsVariant;
    final recordDirChanged =
        settings.recordSaveDir != _settings.recordSaveDir;
    _settings = settings;
    _settingsDirty = true;
    _scheduleSaveSettings();
    // 歌词开关：同步给歌词状态机（UI 直接监听它，不走整树重建）
    if (lyricsChanged) RadioLyrics.instance.setEnabled(settings.lyricsEnabled);
    if (lyricsOffsetChanged) {
      RadioLyrics.instance.setOffset(settings.lyricsOffsetMs);
    }
    if (lyricsVariantChanged) {
      RadioLyrics.instance.setVariant(settings.lyricsVariant);
    }
    // 录制目录立即生效：之后开始的录制/截图/录音都写到新目录
    if (recordDirChanged) {
      MediaCaptureService.overrideDir =
          isDesktop ? settings.recordSaveDir : '';
    }
    if (launchChanged && isDesktop) {
      setAutoLaunchEnabled(settings.launchAtStartup);
    }
    if (topChanged && isDesktop) {
      _applyAlwaysOnTop();
    }
    if (closeToTrayChanged && kIsWindowsDesktop) {
      // ✕ 最小化到托盘：拦截系统关闭，窗口隐藏继续播。
      // 拦截本身**不跟着开关关**——一直 true，关窗事件始终由
      // onWindowClose 分流（hide 或 ExitGuard）。跟着关掉的话，
      // 关掉开关后点 ✕ 是直接 destroy，绕过有序退出 → 退出崩溃
      TrayService.closeToTray = settings.closeToTray;
      unawaited(windowManager.setPreventClose(true));
      // 这一项决定 ✕ 的去向：开着后立刻点 ✕，去抖写盘来不及落盘，
      // 下次启动读回旧值，看起来像「开关自己变回去」。立即写一次
      unawaited(flushSettings());
    }
    if (dlnaChanged) {
      if (settings.dlnaEnabled) {
        _startDlna();
      } else {
        _stopDlna();
      }
    }
    if (remoteAdminChanged) {
      if (settings.remoteAdminEnabled) {
        _startRemoteAdmin();
      } else {
        _stopRemoteAdmin();
      }
    }
    if (webChanged) {
      if (settings.webEnabled) {
        // 打开：按需创建 WebView2 运行时环境（启动时关闭过则此时才创建）
        initWebViewEnvironment();
      } else if (_webPageActive) {
        exitWebPage();
      }
    }
    if (qualityChanged) {
      // 网页频道：画质偏好变化 → 重算默认档位并立即下发给站点播放器
      _webQualityIndex = _webQualityIndexFromPref(webQualityLevels);
      _applyWebQuality();
      Timer(const Duration(seconds: 2), _applyWebQuality);
    }
    // 只通知订阅设置的地方（设置面板 / 字号缩放 / 待机壳），
    // **不** notifyListeners：播放树不该为设置变化重建
    settingsNotifier.value = settings;
  }

  /// 单独切换「显示时间」。
  ///
  /// 时钟的显隐走独立的 [clockVisible]，只通知时钟本身，不调用
  /// [notifyListeners]——因此切换时整棵播放 Stack 不会重建。旧实现复用
  /// updateSettings，反复切换会反复整树重建，导致画面出现灰死。
  void setShowClock(bool value) {
    if (_settings.showClock == value) return;
    _settings = _settings.copyWith(showClock: value);
    _settingsDirty = true;
    _scheduleSaveSettings();
    clockVisible.value = value;
  }

  /// 应用窗口置顶设置（全屏时强制置顶，退出全屏后按设置恢复）
  Future<void> _applyAlwaysOnTop() async {
    if (!isDesktop) return;
    try {
      await windowManager
          .setAlwaysOnTop(_isFullscreen ? true : _settings.alwaysOnTop);
    } catch (_) {}
  }

  // ==================== 后台播放 / 摸鱼模式（桌面端） ====================

  /// 摸鱼模式：窗口隐藏 + 静音，托盘图标是唯一入口（方案：后台播放场景矩阵）
  bool get fishMode => TrayService.instance.fishMode;
  bool? _mutedBeforeFish;

  /// 注入托盘回调：托盘菜单/左键如何驱动窗口与播放状态（启动时调用一次）
  Future<void> bindTrayHandlers() async {
    if (!isDesktop || !kIsWindowsDesktop) return;
    TrayService.onShowWindow = () async {
      try {
        await windowManager.show();
        await windowManager.focus();
      } catch (_) {}
    };
    TrayService.onEnterFish = () => enterFishMode();
    TrayService.onExitFish = () => exitFishMode();
    TrayService.onQuit = () async {
      await flushSettings();
      // 与标题栏 ✕ 走同一套有序析构（先拆网页控件/内核再结束进程）
      await ExitGuard.quit();
    };
    unawaited(TrayService.ensure());
  }

  /// 是否 Windows 桌面（托盘只实装在 Windows）
  bool get kIsWindowsDesktop =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

  /// 后台播放：窗口缩到托盘，只听声（电视/电台都可用）。
  /// 窗口状态（全屏/尺寸）原样保留，show 回来就是原来的样子。
  Future<void> enterBackgroundAudio() async {
    if (!kIsWindowsDesktop) return;
    await TrayService.ensure();
    // 托盘图标没建起来时绝不隐藏窗口：用户没有入口能把窗口找回来，
    // 只能任务管理器结束进程（摸鱼模式同理）
    if (!TrayService.ready) {
      OsdBus.show('托盘图标不可用，未隐藏窗口',
          icon: Icons.warning_amber_rounded);
      return;
    }
    try {
      await windowManager.hide();
    } catch (_) {}
  }

  /// 摸鱼模式：静音 + 隐藏窗口（音量状态先记住）
  Future<void> enterFishMode() async {
    if (!kIsWindowsDesktop || fishMode) return;
    await TrayService.ensure();
    // 托盘图标没建起来也不再拦：F9 是全局恢复键（原生钩子拦截），
    // 隐藏后一定能按回来。提示一下让用户知道退出方式
    if (!TrayService.ready) {
      OsdBus.show('托盘图标不可用：按 F9 可退出摸鱼',
          icon: Icons.keyboard);
    }
    await TrayService.updateMenu(fishMode: true);
    _mutedBeforeFish = _isMuted;
    if (!_isMuted) await setMuted(true);
    // 先让原生侧进入"全局拦 F9"状态，再隐藏窗口：
    // 顺序反了的话隐藏完成后第一下 F9 可能仍按窗口焦点判断而被放行
    await WinHotkeys().setFishMode(true);
    try {
      await windowManager.hide();
    } catch (_) {}
    notifyListeners();
  }

  /// 退出摸鱼：显示窗口 + 还原音量状态
  Future<void> exitFishMode() async {
    if (!kIsWindowsDesktop || !fishMode) return;
    await TrayService.updateMenu(fishMode: false);
    if (_mutedBeforeFish == false) await setMuted(false);
    _mutedBeforeFish = null;
    try {
      await windowManager.show();
      await windowManager.focus();
    } catch (_) {}
    // 窗口回来后再把 F9 交还给系统，避免占用其它程序的 F9
    await WinHotkeys().setFishMode(false);
    notifyListeners();
  }

  bool get showWebNativeToggle => _settings.showWebNativeToggle;

  /// 是否隐藏探测确认不可用的内置频道（死台在清单里保留，恢复即回来）
  bool get hideUnavailableChannels => _settings.hideUnavailableChannels;

  /// 电台歌词开关（设置面板 / 扫码页共用）
  bool get lyricsEnabled => _settings.lyricsEnabled;

  void setLyricsEnabled(bool v) {
    if (_settings.lyricsEnabled == v) return;
    updateSettings(_settings.copyWith(lyricsEnabled: v));
  }

  /// 歌词时间微调（毫秒，正 = 歌词延后）：±120s（部分电台推曲名偏早
  /// 半分钟以上，旧的 ±10s 顶不住），UI 按 1s 步进
  int get lyricsOffsetMs => _settings.lyricsOffsetMs;

  void setLyricsOffset(int ms) {
    final v = ms.clamp(-120000, 120000);
    if (_settings.lyricsOffsetMs == v) return;
    updateSettings(_settings.copyWith(lyricsOffsetMs: v));
  }

  /// 歌词简繁转换（0 = 原文，1 = 转简体，2 = 转繁体），
  /// 与扫码管理页的「歌词简繁转换」同一份数据
  int get lyricsVariant => _settings.lyricsVariant;

  void setLyricsVariant(int v) {
    final nv = v.clamp(0, 2);
    if (_settings.lyricsVariant == nv) return;
    updateSettings(_settings.copyWith(lyricsVariant: nv));
  }

  /// 切换「隐藏不可用频道」：立刻按新口径重建两个列表，不用重启
  Future<void> setHideUnavailableChannels(bool v) async {
    if (_settings.hideUnavailableChannels == v) return;
    updateSettings(_settings.copyWith(hideUnavailableChannels: v));
    StreamProbe.hideUnavailable = v;
    RadioCatalog.invalidate();
    await reloadRadioCatalog();
    if (sourceManager.currentPlaylist?.type == PlaylistSourceType.builtin) {
      await refreshChannels();
    }
  }

  /// 手动检测内置电台流可用性；返回 (探测条数, 可用, 不可用)
  Future<(int, int, int)> probeBuiltinStreams({bool force = false}) async {
    final cats = await RadioCatalog.builtinRawCategories();
    final chs = <Channel>[
      for (final c in cats) ...c.channels,
    ];
    if (chs.isEmpty) return (0, 0, 0);
    final n = await StreamProbe.probeChannels(chs, force: force);
    final (ok, dead, unknown) = StreamProbe.summarize(chs);
    return (n, ok, dead + unknown);
  }

  /// 清单刚更新完：后台全量重探一轮（新清单里的台都没探过，老结果可能
  /// 已过期），完成后用 OSD 汇报。不阻塞更新调用本身——60 路最坏要一分
  /// 多钟，卡在「检查更新」按钮上会让人以为卡死
  Future<void> probeBuiltinStreamsAfterUpdate() async {
    final (n, alive, bad) = await probeBuiltinStreams(force: true);
    if (n == 0) return;
    OsdBus.show(
      bad > 0
          ? '频道检测完成：$alive 路可用，$bad 路暂不可用（已隐藏）'
          : '频道检测完成：$alive 路全部可用',
      icon: Icons.network_check,
    );
  }


  // ==================== EPG & 节目信息 ====================

  /// 获取当前频道的 EPG（无真实数据时返回空，不使用模拟数据）
  List<EpgProgram> getCurrentEpg() {
    if (_currentChannel == null) return [];
    return sourceManager.getProgramsForChannel(_currentChannel!);
  }

  /// 当前正在播放的节目
  EpgProgram? get currentProgram {
    final now = DateTime.now();
    for (final p in getCurrentEpg()) {
      if (now.isAfter(p.startTime) && now.isBefore(p.endTime)) return p;
    }
    return null;
  }

  /// 指定频道当前正在播出的节目名（无 EPG 数据时返回空串）。
  /// 左侧频道列表用它显示每路的"正在播"小字
  String currentProgramTitleFor(Channel channel) {
    final now = DateTime.now();
    for (final p in sourceManager.getProgramsForChannel(channel)) {
      if (now.isAfter(p.startTime) && now.isBefore(p.endTime)) return p.title;
    }
    return '';
  }

  /// 即将播放的下一个节目
  EpgProgram? get nextProgram {
    final now = DateTime.now();
    for (final p in getCurrentEpg()) {
      if (p.startTime.isAfter(now)) return p;
    }
    return null;
  }

  /// 当前频道台标（M3U tvg-logo 或 EPG icon），无则空串
  String get currentLogo => _currentChannel == null
      ? ''
      : sourceManager.getLogoForChannel(_currentChannel!);

  /// 视频分辨率文字，如 "1280 × 720"
  String get resolutionText {
    final vc = _videoController;
    if (vc == null || !vc.value.isInitialized) return '';
    final w = vc.value.size.width.round();
    final h = vc.value.size.height.round();
    if (w <= 0 || h <= 0) return '';
    return '$w × $h';
  }

  /// fvp 对直播流上报的时长极大（double.maxFinite 微秒 ≈ 9.2e18 秒），
  /// 远超任何真实点播。用"超过 1 天"判定，避免在 web 下使用无法被 JS
  /// 精确表示的大整数字面量导致编译失败。
  static bool _isLiveDuration(Duration d) => d.inSeconds > 86400;

  /// 是否为可拖动进度的点播（非直播流）
  bool get isSeekable {
    final vc = _videoController;
    if (vc == null || !vc.value.isInitialized) return false;
    final d = vc.value.duration;
    // 直播（时长极大）或未知（时长<=0）一律不可拖动
    if (d <= Duration.zero || _isLiveDuration(d)) return false;
    // DLNA 投屏推送的是独立媒体文件：只要时长已知且有限就显示进度条。
    // 视频号/腾讯视频的 stodownload 链接没有文件后缀，旧逻辑用">10 分钟"兜底，
    // 导致几分钟的短视频不显示进度条
    if (_isCasting) return true;
    final raw = _currentChannel?.streamUrls[_sourceIndex] ?? '';
    final path = raw.toLowerCase().split('?').first;
    if (path.startsWith('rtmp') || path.startsWith('rtsp')) return false;
    if (RegExp(r'\.(mp4|mkv|avi|mov|m4v|webm|flv)$').hasMatch(path)) {
      return true;
    }
    // HLS/TS 通常是直播；时长超过 10 分钟的视为点播
    if (path.endsWith('.m3u8') ||
        path.endsWith('.m3u') ||
        path.endsWith('.ts')) {
      return d.inSeconds > 600;
    }
    return d.inSeconds > 600;
  }

  Duration get position => _videoController?.value.position ?? Duration.zero;
  Duration get duration {
    final d = _videoController?.value.duration ?? Duration.zero;
    // 对 UI 隐藏 fvp 直播标记/未知时长，避免 Slider 拿到天文数字时长
    return (d <= Duration.zero || _isLiveDuration(d)) ? Duration.zero : d;
  }

  Future<void> seekTo(Duration position) async {
    // 直播/时长未知的投屏流不支持 seek：部分发送端（微信视频号等）会
    // 周期性下发 Seek 做进度同步，对 HTTP-FLV/HLS 直播执行 seek 会把
    // 播放内核挂起（画面永久卡死），直接忽略
    final rawDur = _videoController?.value.duration ?? Duration.zero;
    if (_isCasting && (rawDur <= Duration.zero || _isLiveDuration(rawDur))) {
      if (rawDur <= Duration.zero) {
        // 起播瞬间时长还没上报：第三方投屏端（TVBox/乐播）的续播 Seek
        // 正是在 SetURI 后 1 秒内到达。直接丢弃会让它轮询到的位置永远
        // 是 0:00:00，卡在「等待投屏状态」。先挂起，时长可用后补做
        _castPendingSeek = position;
        _castPendingSeekAt = DateTime.now();
        CastLog.write('seekTo(${position.inSeconds}s) DEFERRED rawDur=0s '
            'init=${_videoController?.value.isInitialized ?? false}');
        return;
      }
      CastLog.write(
          'seekTo(${position.inSeconds}s) IGNORED rawDur=${rawDur.inSeconds}s (live/unknown)');
      return;
    }
    CastLog.write('seekTo(${position.inSeconds}s) dur=${rawDur.inSeconds}s');
    await _videoController?.seekTo(position);
    CastLog.write(
        'seekTo(${position.inSeconds}s) done pos=${_videoController?.value.position.inSeconds}s');
    // seek 后位置会立即变化，重置看门狗观察计时，避免误判为卡顿
    _watchPosMs = -1;
    _watchAdvanceAt = null;
    _stallNudged = false;
    _lastBufferedEndMs = -1;
    // 长视频 seek 到远处后播放内核要重新发起 Range 请求缓冲。
    // 宽限期 30 秒：覆盖 CDN 断点请求的响应死寂（实测 10~25 秒）。
    // 宽限期内既不判 stall 也不累积 buffering 超时；下载在推进时另有
    // 缓冲增长豁免（见 _checkCastStall），慢速下载不受影响。
    _seekGraceUntil = DateTime.now().add(const Duration(seconds: 30));
    notifyListeners();
  }

  /// 补做起播阶段挂起的投屏续播 Seek（由 500ms tick 驱动）。
  ///
  /// 时长一旦可用就按目标位置补一次 seek；确认是直播（时长超 1 天）或
  /// 20 秒还拿不到时长（真直播 / 起播失败）就丢弃，不无限挂着。
  void _applyPendingCastSeek() {
    final p = _castPendingSeek;
    if (p == null) return;
    if (!_isCasting) {
      _castPendingSeek = null;
      _castPendingSeekAt = null;
      return;
    }
    final vc = _videoController;
    if (vc == null || !vc.value.isInitialized) return;
    final d = vc.value.duration;
    if (_isLiveDuration(d)) {
      _castPendingSeek = null;
      _castPendingSeekAt = null;
      CastLog.write('cast seek drop: live dur=${d.inSeconds}s');
      return;
    }
    if (d <= Duration.zero) {
      final at = _castPendingSeekAt;
      if (at != null &&
          DateTime.now().difference(at) > const Duration(seconds: 20)) {
        _castPendingSeek = null;
        _castPendingSeekAt = null;
        CastLog.write('cast seek drop: duration unknown after 20s');
      }
      return;
    }
    _castPendingSeek = null;
    _castPendingSeekAt = null;
    var target = p;
    if (target >= d) target = d - const Duration(seconds: 1);
    if (target <= Duration.zero) return;
    CastLog.write(
        'cast seek apply deferred ${target.inSeconds}s dur=${d.inSeconds}s');
    unawaited(seekTo(target));
  }

  /// 投屏卡顿看门狗（500ms 一次）。
  ///
  /// 点播 seek 后下载【完全停滞】（缓冲零增长满 30 秒）时，重建内核换
  /// 全新连接并从最后确认可播的位置（[_lastGoodPosMs]）恢复——CDN 挂死了
  /// seek 目标的 Range 请求，恢复到那里必然再次挂死（同一内核上直接
  /// seek 也会被拖进永久缓冲，必须重建）。回退性重建后仍停滞才断开。
  /// 整场投屏【只重建一次】（[_castReinitDone] 统一守门，所有路径共用）：
  /// - 未重建：位置 12 秒不推进先 play() 轻推，25 秒仍不动则重建；
  ///   seek 宽限期结束后 buffering 再持续 30 秒则软回退/重建（宽限期内
  ///   长视频远距 seek 的缓冲不计时）；有声无画 8 秒则重建
  /// - 已重建：再卡/再缓冲 20 秒即判定流不可恢复，断开并恢复投屏前频道
  void _checkCastStall() {
    if (!_isCasting) return;
    // 「恢复投屏前频道」的 800ms 延迟已在途时不再做任何检测/触发，
    // 否则重复调用会把恢复 timer 无限重置（表现为几十秒无法真正断开）
    if (_castRestoreTimer != null) return;
    final vc = _videoController;
    if (vc == null) return;
    final now = DateTime.now();
    final v = vc.value;

    // initialize 尚未完成时不做任何判定
    if (!v.isInitialized) return;

    final posMs = v.position.inMilliseconds;
    final isBuf = v.isBuffering;
    final vw = v.size.width.toInt();
    final vh = v.size.height.toInt();
    // 电台流没有视频轨，尺寸恒为 0：不能走「有声无画」恢复，
    // 否则会每 8 秒重建一次连接、电台永远起不来
    final noVideo =
        !(_currentChannel?.isRadio ?? false) && (vw <= 0 || vh <= 0);

    // buffering 持续计时。两条豁免规则：
    // 1. 已缓冲末尾仍在增长 = 下载在推进只是慢（长视频远距 seek 后 CDN
    //    限速下载），不断刷新计时基准，只要在下就不判卡死；
    // 2. seek 宽限期内缓冲不计时（见 seekTo）。
    // 若 buffered 上报为空（部分平台），bufEnd 恒 0 不触发豁免，退化为
    // 原来的固定超时判定，行为不回归。
    final inSeekGrace =
        _seekGraceUntil != null && now.isBefore(_seekGraceUntil!);
    if (isBuf) {
      // 内核只上报"已缓冲末尾"，取该值作为下载推进判据；
      // 悬空区间（seek 留下的空洞）不影响"是否还在下载"的判断
      final bufEnd = v.bufferedEnd.inMilliseconds;
      if (bufEnd > _lastBufferedEndMs) {
        _lastBufferedEndMs = bufEnd;
        _bufferingSince = now;
      } else if (inSeekGrace) {
        _bufferingSince = now;
      } else {
        _bufferingSince ??= now;
      }
    } else {
      _bufferingSince = null;
    }

    // buffering：未重建持续 30 秒→先软回退再重建；已重建再持续 20 秒→放弃。
    // 能进到 30 秒分支说明缓冲零增长（增长会不断刷新 _bufferingSince）。
    // 点播零增长 = CDN 把该位置的 Range 请求挂死（实测多在 >93% 尾部）。
    // 注意：同一内核在挂死的请求上直接 seek 会被拖进永久缓冲（实测），
    // 所以回退必须走重建（全新连接）并从最后可播位置恢复，保住会话。
    if (isBuf && _bufferingSince != null) {
      final bufSecs = now.difference(_bufferingSince!).inSeconds;
      if (!_castReinitDone && bufSecs >= 30) {
        if (duration > Duration.zero &&
            !_seekFallbackUsed &&
            _lastGoodPosMs >= 0 &&
            (posMs - _lastGoodPosMs).abs() > 5000) {
          _seekFallbackUsed = true;
          _triggerCastRecovery(resumePosMs: _lastGoodPosMs);
          return;
        }
        _triggerCastRecovery();
        return;
      }
      if (_castReinitDone && bufSecs >= 20) {
        stopCastAndRestore();
        return;
      }
    }

    if (_state != PlayerState.playing) return;
    // 正在缓冲时不判 stall：缓冲时位置本就不推进，已有上面的缓冲超时处理
    if (isBuf) return;

    // 有声无画：位置时钟照走但视频尺寸长时间为 0
    if (noVideo) {
      _noVideoSince ??= now;
      final nvSecs = now.difference(_noVideoSince!).inSeconds;
      if (!_castReinitDone && nvSecs >= 8) {
        _triggerCastRecovery();
      } else if (_castReinitDone && nvSecs >= 15) {
        stopCastAndRestore();
      }
    } else {
      _noVideoSince = null;
    }

    // stall：位置不推进（非缓冲）
    if (posMs != _watchPosMs) {
      _watchPosMs = posMs;
      _watchAdvanceAt = now;
      _stallNudged = false;
      // 持续播放中的位置推进 = 该位置确认可播，记录为软回退锚点；
      // 宽限期内的位置跳变（seek 落点）不算可播证据
      if (!isBuf && !inSeekGrace && v.isPlaying) {
        _lastGoodPosMs = posMs;
        _seekFallbackUsed = false;
      }
      return;
    }
    _watchAdvanceAt ??= now;
    final stalledMs = now.difference(_watchAdvanceAt!).inMilliseconds;
    // seek 后宽限期：长视频缓冲慢，期间不检查卡顿
    if (_seekGraceUntil != null && now.isBefore(_seekGraceUntil!)) return;
    if (!_castReinitDone) {
      if (!_stallNudged && stalledMs >= 12000) {
        _stallNudged = true;
        vc.play().catchError((_) {});
      } else if (_stallNudged && stalledMs >= 25000) {
        _triggerCastRecovery();
      }
    } else if (stalledMs >= 20000) {
      // 重建后观察期位置仍不推进：流真断了（如直播间关播）
      stopCastAndRestore();
    }
  }

  /// 触发投屏自愈重建（整场投屏只允许一次）。
  /// [resumePosMs] 非空时用指定位置作为重建后的恢复点——用于 seek 停滞
  /// 软回退：CDN 挂死了目标位置的 Range 请求，恢复到那里必然再次挂死，
  /// 改从最后确认可播的位置恢复。
  void _triggerCastRecovery({int? resumePosMs}) {
    if (_castReinitDone) return;
    _castReinitDone = true;
    _recoverCastPlayback(resumePosMs: resumePosMs);
  }

  /// 投屏流卡死的最终自愈：销毁内核、用同一 URL 重新拉流。
  /// 点播等内核 ready 后从上次位置续播，直播从头缓冲。
  /// [resumePosMs] 见 _triggerCastRecovery。
  Future<void> _recoverCastPlayback({int? resumePosMs}) async {
    final ch = _currentChannel;
    if (ch == null) return;
    final savedPos = resumePosMs != null
        ? Duration(milliseconds: resumePosMs)
        : _videoController?.value.position ?? Duration.zero;
    final isLive = duration <= Duration.zero;
    CastLog.write(
        'cast RECOVERY triggered savedPos=${savedPos.inSeconds}s isLive=$isLive fallback=${resumePosMs != null}');
    await _playCurrentSource();
    // 代际守卫：上面的 await 期间用户可能已断开投屏、恢复了原频道，
    // 甚至投了新片。若续体继续执行，会把【旧片卡死时记下的进度】
    // seek 到新播放器上（还绕过了节流），新片被 seek 到错误位置
    // 甚至超出片长——表现为换片后起播异常/有声无画。
    // 用控制器实例身份判定（比代际号更准：init 超时原地重拉会让
    // 代际号再 +1，但仍是本次重建自己的控制器）
    final mine = _videoController;
    if (mine == null || !_isCasting || _currentChannel != ch) {
      CastLog.write('cast RECOVERY aborted: superseded by new play');
      return;
    }
    bool stale() =>
        !_isCasting ||
        _currentChannel != ch ||
        !identical(_videoController, mine);
    if (!isLive && savedPos > const Duration(seconds: 2)) {
      // 等内核真正开始播放再 seek：
      // 仅 isInitialized && !isBuffering 不够——init 完成后有极短的
      // 非缓冲窗口，此时 seek 会挂死内核（新流在断点处永久缓冲）。
      // 要求位置已实际推进（>0.3s）且在播放中，最多等 10 秒。
      var ready = false;
      for (var i = 0; i < 20; i++) {
        if (stale()) {
          CastLog.write('cast RECOVERY aborted during ready-wait');
          return;
        }
        final nv = mine.value;
        if (nv.isInitialized &&
            !nv.isBuffering &&
            nv.isPlaying &&
            nv.position.inMilliseconds > 300) {
          ready = true;
          break;
        }
        await Future.delayed(const Duration(milliseconds: 500));
      }
      if (ready) {
        if (stale()) return; // seek 前最后确认，等待期间被新播放取代则放弃
        CastLog.write('cast RECOVERY resume seek ${savedPos.inSeconds}s');
        try {
          await mine.seekTo(savedPos);
          CastLog.write(
              'cast RECOVERY seek done pos=${mine.value.position.inSeconds}s');
        } catch (e) {
          CastLog.write('cast RECOVERY seek FAILED: $e');
        }
      } else {
        CastLog.write('cast RECOVERY ready timeout (10s), keeping from start');
      }
      // 10 秒都没正常起播：宁可从头播放，也不 seek 进可能挂死的断点
    }
    // 重置观察计时，给新流一个干净的开始（不动 _castReinitCount）。
    // 否则 _watchAdvanceAt/_bufferingSince 仍是重建前的旧时间，
    // 新流正常缓冲会被立即误判
    if (stale()) return; // 已被新播放取代：新播放自己有干净的计时，不覆盖
    _watchPosMs = -1;
    _watchAdvanceAt = null;
    _stallNudged = false;
    _bufferingSince = null;
    _noVideoSince = null;
  }

  /// 获取当前播放节目信息
  NowPlayingInfo getNowPlayingInfo() {
    if (_currentChannel == null) return NowPlayingInfo.empty;
    final cur = currentProgram;
    final next = nextProgram;
    return NowPlayingInfo(
      channelName: _currentChannel!.name,
      programTitle: cur?.title ?? '',
      nextProgramTitle: next?.title,
      programStartTime: cur?.startTime,
      programEndTime: cur?.endTime,
    );
  }

  // ==================== 频道收藏（场景制） ====================

  /// 切换频道收藏状态，返回切换后是否为已收藏。
  /// 已收藏（任一场景）→ 彻底取消；未收藏 → 加入当前场景。
  Future<bool> toggleFavoriteChannel(String channelId) async {
    await SceneFavorites.ensure();
    bool now;
    if (SceneFavorites.contains(channelId)) {
      await SceneFavorites.removeFromAll(channelId);
      now = false;
    } else {
      await SceneFavorites.add(SceneFavorites.activeScene, channelId);
      now = true;
    }
    notifyListeners();
    return now;
  }

  // ==================== 场景管理（设置中心调用） ====================

  Future<void> createScene(String name) async {
    await SceneFavorites.ensure();
    await SceneFavorites.createScene(name);
    notifyListeners();
  }

  Future<void> renameScene(String oldName, String newName) async {
    await SceneFavorites.ensure();
    await SceneFavorites.renameScene(oldName, newName);
    notifyListeners();
  }

  Future<void> deleteScene(String name) async {
    await SceneFavorites.ensure();
    await SceneFavorites.deleteScene(name);
    notifyListeners();
  }

  Future<void> setChannelAlias(String channelId, String? alias) async {
    await ChannelAlias.ensure();
    await ChannelAlias.setAlias(channelId, alias);
    notifyListeners();
  }

  // ==================== 电台录音（方案 12.3） ====================

  bool get isRadioRecording => RadioRecorder.isRecording;
  ValueNotifier<Duration> get radioRecElapsed => RadioRecorder.elapsed;

  /// 开始/停止录音。开始失败时弹原因；成功落盘后弹保存路径。
  Future<void> toggleRadioRecord() async {
    if (RadioRecorder.isRecording) {
      _reservationRecActive = false;
      _reservationRecordTimer?.cancel();
      _reservationRecordTimer = null;
      final path = await RadioRecorder.stop();
      notifyListeners();
      if (path != null) {
        OsdBus.show('录音已保存：${path.split(RegExp(r'[\\/]')).last}',
            icon: Icons.check_circle_outline);
      }
      return;
    }
    final ch = _currentChannel;
    if (ch == null || !ch.isRadio || kIsWeb) return;
    final err = await RadioRecorder.start(
      url: ch.streamUrl,
      name: ChannelAlias.displayName(ch),
      userAgent: ch.userAgent,
      referer: ch.httpReferer,
    );
    notifyListeners();
    switch (err) {
      case null:
        OsdBus.show('开始录音（原始流直存，不转码）', icon: Icons.fiber_manual_record);
      case 'busy':
        break;
      case 'hls':
        OsdBus.show('该台是 DASH/M3U 列表，暂不支持录音',
            icon: Icons.warning_amber_rounded);
      default:
        OsdBus.show('录音启动失败（流不可直连）', icon: Icons.error_outline);
    }
  }

  // ==================== 预约 ====================

  /// 切换节目预约状态
  Future<bool> toggleReservation(EpgProgram program) async {
    // 防御：已结束或正在直播的节目不允许预约（UI 已拦，
    // 此处兜底避免任何残留调用写入无效预约）
    if (program.isPast || program.isNowPlaying) return false;
    // 找到对应频道，记录：时间、节目名、频道名、播放地址（全部备用源）、
    // 台标、EPG 标识。到点后直接用记录的地址播放，避免按名称反查跳错台。
    // 注意：预约只能用「精确匹配」的频道，匹配不到时以当前频道兜底
    // （EPG 面板展示的就是当前频道的节目单），绝不能用名称模糊匹配，
    // 否则像 "CCTV" 这样的短名会错误命中列表里第一个 CCTV 频道。
    final channel = _findChannelExact(program) ?? _currentChannel;
    final r = ProgramReservation(
      id: 'res_${program.channelId}_${program.startTime.millisecondsSinceEpoch}',
      channelId: channel?.id ?? program.channelId,
      channelName: channel?.name ?? '',
      programTitle: program.title,
      startTime: program.startTime,
      endTime: program.endTime,
      autoSwitch: true,
      autoRecord: false,
      createdAt: DateTime.now(),
      streamUrls: channel?.streamUrls ?? const [],
      logoUrl: channel?.logoUrl ?? '',
      tvgId: channel?.tvgId ?? '',
      tvgName: channel?.tvgName ?? program.channelId,
    );
    final result = await reservationManager.toggleReservation(r);
    notifyListeners();
    return result;
  }

  /// 根据 EPG 节目反查对应频道（tvgId 精确匹配，其次名称模糊匹配）
  Channel? findChannelForProgram(EpgProgram program) {
    final exact = _findChannelExact(program);
    if (exact != null) return exact;
    // 精确匹配不到时才做名称模糊匹配（供点击节目条目播放等
    // 容错场景使用；预约存地址不可用这条路径，以免存错台）
    final lowerId = program.channelId.toLowerCase();
    for (final cat in _categories) {
      for (final ch in cat.channels) {
        final name = ch.name.toLowerCase();
        if (name.contains(lowerId) || lowerId.contains(name)) return ch;
      }
    }
    return null;
  }

  /// 仅用精确条件匹配频道：tvgId → tvgName → 规范化后的频道名。
  /// 用于预约等「不允许匹配错误」的场景。
  Channel? _findChannelExact(EpgProgram program) {
    final lowerId = program.channelId.toLowerCase();
    // 1) tvg-id 精确匹配
    for (final cat in _categories) {
      for (final ch in cat.channels) {
        if (ch.tvgId.isNotEmpty && ch.tvgId == program.channelId) return ch;
      }
    }
    // 2) tvg-name 精确匹配
    for (final cat in _categories) {
      for (final ch in cat.channels) {
        if (ch.tvgName.isNotEmpty && ch.tvgName.toLowerCase() == lowerId) {
          return ch;
        }
      }
    }
    // 3) 频道名规范化后精确匹配（忽略大小写/空格/连字符差异，
    //    如 CCTV-1 / cctv1 / "CCTV 1"）
    String norm(String s) =>
        s.toLowerCase().replaceAll(RegExp(r'[\s\-_]+'), '');
    final target = norm(program.channelId);
    if (target.isNotEmpty) {
      for (final cat in _categories) {
        for (final ch in cat.channels) {
          if (norm(ch.name) == target) return ch;
        }
      }
    }
    return null;
  }

  /// 检查节目是否已预约。
  /// 频道解析必须与 [toggleReservation] 完全一致
  /// （精确匹配不到时兜底当前频道）：否则无 tvg-id 的频道会
  /// 「预约时存频道UUID、查询时用XMLTV-id」导致图标不亮、
  /// 第二次按 OK 仍提示"已预约"。
  bool isProgramReserved(EpgProgram program) {
    final channel = _findChannelExact(program) ?? _currentChannel;
    final cid = channel?.id ?? program.channelId;
    // 带节目名一起匹配：同一频道相邻节目开始时间接近时，只按时间
    // 匹配会让预约一行、旁边一行跟着亮（用户实测）
    return reservationManager
        .isReserved(cid, program.startTime, programTitle: program.title);
  }

  // ==================== 录制与截图（fvp/MDK 原生，桌面端） ====================

  /// 开始录制当前画面到固定文件夹，返回是否成功。
  /// 普通频道走内核原生录制（mpv stream-record / MDK record）；网页频道
  /// 优先录解码后的画面（MediaRecorder），拿不到再试直连流；
  /// 投屏走流级录制（CastStreamRecorder，直接下载原始媒体字节）。
  Future<bool> startRecording() async {
    if (_isRecording) {
      _lastError = '录制失败：已在录制中';
      return false;
    }
    // 网页频道：先录页面里解码后的视频（captureStream + MediaRecorder）。
    // 桌面 WebView2 与安卓 WebView 都支持；这样 DRM/AES 加密的流也能录，
    // 因为录的是已经解码出来的画面，而不是原始加密字节。
    if (_webPageActive) {
      final jsOk = await _startWebRecording();
      if (jsOk) return true;
      // 页面里找不到视频（跨域 iframe 等）才退回「直连流」录制；
      // 那条路只接未加密的 FLV/直连 mp4，加密流会被拒绝（见方法注释）
      final directOk = await _startWebStreamRecording();
      // 两条路都不行：这个网页频道确实拿不到画面，隐藏截图/录制入口
      if (!directOk) _markWebCaptureUnsupported();
      return directOk;
    }
    // 诊断：逐个判定失败原因。投屏 URL 与普通频道不同（非 HLS 走本地
    // 代理、HLS 直连），失败点必须精确到分支才能定位，不能笼统返回 false。
    if (_currentChannel == null) {
      _lastError = '录制失败：当前无频道';
      CastLog.write('record start failed: no current channel');
      return false;
    }
    if (!canCapture) {
      _lastError = '录制失败：当前平台不支持';
      return false;
    }
    if (_isRecording) {
      _lastError = '录制失败：已在录制中';
      return false;
    }
    // 投屏：流级录制，不依赖内核。
    // 投屏源多为 HLS 分片 + 鉴权 CDN，内核的 stream-record/record 对这类
    // 流不写数据（实测白录）；这里直接下载原始媒体字节，产物无 UI、原声。
    if (_isCasting) {
      final urls = _currentChannel!.streamUrls;
      final idx =
          (_sourceIndex >= 0 && _sourceIndex < urls.length) ? _sourceIndex : 0;
      // 必须用频道里的原始 URL，不能用 CastStreamProxy 包过的 127.0.0.1
      final castUrl = urls.isEmpty ? '' : urls[idx];
      if (castUrl.isNotEmpty) {
        // 点播时长用于直连流限速：按总长度/时长估算码率，避免满速抢带宽
        final vc0 = _videoController;
        final durationSec =
            vc0 == null ? 0.0 : vc0.value.duration.inMilliseconds / 1000.0;
        final err = await CastStreamRecorder.start(
          url: castUrl,
          name: _currentChannel!.name,
          userAgent: _currentChannel!.userAgent,
          referer: _currentChannel!.httpReferer,
          durationSeconds: durationSec,
          throttle: !_settings.castRecordFullSpeed,
        );
        if (err == null) {
          CastStreamRecorder.onFinished = _onCastRecorderFinished;
          // 极端情况：流已瞬间结束（空流），别把界面卡在「REC」
          if (!CastStreamRecorder.isRecording) {
            CastStreamRecorder.onFinished = null;
            _lastError = '投屏流已结束，未录到数据';
            return false;
          }
          _usingCastRecorder = true;
          _isRecording = true;
          _recordPath = CastStreamRecorder.filePath;
          CastLog.write('record start cast path=$_recordPath');
          notifyListeners();
          return true;
        }
        _lastError = _castRecordError(err);
        CastLog.write('record start cast FAILED: $err -> kernel');
        OsdBus.show(_lastError!, icon: Icons.videocam_off);
        // 加密 HLS 内核同样解不了，没必要再回退
        if (err == 'encrypted') return false;
      }
    }
    final vc = _videoController;
    if (vc == null) {
      _lastError = '录制失败：播放器未就绪';
      CastLog.write('record start failed: videoController is null '
          '(casting=$_isCasting state=$_state)');
      return false;
    }
    if (!vc.value.isInitialized) {
      _lastError = '录制失败：播放器未初始化完成';
      CastLog.write('record start failed: not initialized '
          '(casting=$_isCasting state=$_state)');
      return false;
    }
    try {
      _recordPath = await captureService.buildFilePath(
          'recordings', _currentChannel!.name, 'mp4');
      final host = _currentChannel!.streamUrls.isNotEmpty
          ? (Uri.tryParse(_currentChannel!.streamUrls.first)?.host ?? '?')
          : '?';
      CastLog.write('record start: vc=${vc.runtimeType} '
          'casting=$_isCasting host=$host path=$_recordPath');
      // MDK 原生录制：按容器重新封装直播流，文件尾在 stop 时写入
      final ok = await vc.startRecord(_recordPath!);
      if (!ok) {
        _lastError = '当前内核不支持录制（内核：${vc.runtimeType}）';
        CastLog.write('record start failed: vc.startRecord returned false '
            '(vc=${vc.runtimeType} casting=$_isCasting)');
        _isRecording = false;
        notifyListeners();
        return false;
      }
      _isRecording = true;
      notifyListeners();
      return true;
    } catch (e) {
      _lastError = '录制启动失败: $e';
      CastLog.write('record start exception: $e');
      _isRecording = false;
      notifyListeners();
      return false;
    }
  }

  /// 停止录制，返回保存位置（安卓进相册时为相册 URI）
  Future<String?> stopRecording() async {
    if (!_isRecording) return null;
    // 手动停止：以后不再替这次录制做预约收尾
    _reservationRecActive = false;
    _reservationRecordTimer?.cancel();
    _reservationRecordTimer = null;
    // 流级录制与播放内核/网页态无关，必须先分流（网页频道也可能走它）
    if (_usingCastRecorder) {
      _usingCastRecorder = false;
      _isRecording = false;
      CastStreamRecorder.onFinished = null;
      final path = await CastStreamRecorder.stop();
      _recordPath = null;
      CastLog.write('rec stop cast path=$path');
      notifyListeners();
      return _publishToGallery(path, video: true);
    }
    if (_webPageActive) {
      final path = await _stopWebRecording();
      return _publishToGallery(path, video: true);
    }
    final vc = _videoController;
    try {
      if (vc != null) await vc.stopRecord();
      // 给编码器一点时间刷新文件尾
      await Future.delayed(const Duration(milliseconds: 800));
    } catch (_) {}
    final path = _recordPath;
    _isRecording = false;
    _recordPath = null;
    notifyListeners();
    return _publishToGallery(path, video: true);
  }

  /// 投屏流级录制自然结束（VOD 播完/断流/失败）回调。
  void _onCastRecorderFinished(String? error) {
    if (!_usingCastRecorder) return;
    _usingCastRecorder = false;
    _isRecording = false;
    _recordPath = null;
    notifyListeners();
    if (error != null) {
      _lastError = _castRecordError(error);
      CastLog.write('record cast auto-stop FAILED: $error');
      OsdBus.show(_lastError!, icon: Icons.videocam_off);
      return;
    }
    final path = CastStreamRecorder.lastPath;
    unawaited(() async {
      final saved = await _publishToGallery(path, video: true);
      OsdBus.show(
        saved == null
            ? '投屏录制已结束'
            : (_lastCaptureInGallery ? '录制已保存到相册' : '录制已保存: $saved'),
        icon: Icons.videocam,
      );
    }());
  }

  /// 安卓：截图/录制落盘后再搬进系统相册（失败保持原路径）。
  /// 返回给界面的「位置」：相册内为 MediaStore URI，其余平台为文件路径。
  Future<String?> _publishToGallery(String? path, {required bool video}) async {
    _lastCaptureInGallery = false;
    if (path == null || path.isEmpty) return null;
    if (!MediaCaptureService.isAndroid) return path;
    final uri = await captureService.publishToGallery(path, video: video);
    if (uri == null) return path;
    _lastCaptureInGallery = true;
    return uri;
  }

  /// 离开投屏/切换投屏/切台前收尾本轮录制（能保存就保存）。
  /// 不区分投屏流级录制还是内核录制，避免回退内核时留下半截文件。
  Future<void> _stopRecordingIfAny(String reason) async {
    if (!_isRecording) return;
    final path = await stopRecording();
    if (path != null) {
      CastLog.write('record saved reason=$reason path=$path');
      OsdBus.show(
        _lastCaptureInGallery ? '录制已保存到相册（$reason）' : '录制已保存（$reason）',
        icon: Icons.videocam,
      );
    }
  }

  /// 退出/关机前的统一收尾：先把录制落盘，再通知投屏发送端断开。
  ///
  /// 顺序不能反：先通知发送端会让它立即清 UI，而本地录制可能还在写
  /// 最后的分片/文件尾。这里用 [DlnaService.shutdownCastLink]（不补
  /// alive），因为设备马上要消失；投屏结束回直播走的是
  /// [stopCastAndRestore] 里的 kickCastClients（补 alive）。
  Future<void> finishForExit(String reason) async {
    if (_isRecording) {
      final path = await stopRecording();
      CastLog.write(
          'rec saved before exit reason=$reason path=${path ?? "-"}');
    }
    // 电台录音是独立的一路下载，不受 _isRecording 管理，单独收尾
    if (RadioRecorder.isRecording) {
      final path = await RadioRecorder.stop();
      CastLog.write(
          'radio rec saved before exit reason=$reason path=${path ?? "-"}');
    }
    // 无论当前是否在投屏都断开 DLNA：设备即将消失，要把 byebye 发出去
    // 并释放端口（等待投屏态的 _isCasting 已经是 false，不能只看它）
    await dlnaService.shutdownCastLink();
  }

  /// 投屏录制失败原因码 → 界面文案
  String _castRecordError(String code) {
    switch (code) {
      case 'encrypted':
        return '投屏流已加密（AES-128），暂不支持录制';
      case 'hls':
        return '投屏播放列表无法解析，暂不支持录制';
      case 'http':
        return '投屏流拉取失败，无法录制';
      case 'io':
        return '录制文件创建失败（磁盘不可写？）';
      case 'busy':
        return '已有录制在进行中';
      case 'platform':
        return '当前平台不支持投屏录制';
      default:
        return '投屏录制启动失败（$code）';
    }
  }

  // ---- 网页频道录制（MediaRecorder） ----

  /// 网页截图 JS：把正在播放的 <video> 帧画到 canvas 再导出 JPEG。
  /// 安卓的 WebView.draw() 抓不到硬件合成的视频层（截图出来是一块黑），
  /// 只能从视频元素本身取帧；DRM/跨域污染 canvas 时返回空串，交给上层
  /// 回退到 WebView 截图。
  static const _webShotJs = r'''
(function(){
  try {
    function allVideos(root){
      var out = Array.prototype.slice.call(root.querySelectorAll('video'));
      var frames = root.querySelectorAll('iframe');
      for (var i=0;i<frames.length;i++){
        try { var d = frames[i].contentDocument;
              if (d) out = out.concat(allVideos(d)); } catch(e) {}
      }
      return out;
    }
    var vs = allVideos(document), target = null, best = 0;
    for (var i=0;i<vs.length;i++){
      var v = vs[i];
      if (!v.videoWidth || !v.videoHeight) continue;
      var r = v.getBoundingClientRect();
      var area = Math.max(0, r.width) * Math.max(0, r.height);
      if (v.paused || v.ended) area = area * 0.5;
      if (area > best) { best = area; target = v; }
    }
    if (!target) return '';
    var w = target.videoWidth, h = target.videoHeight;
    // 限制到 1280 宽、0.85 质量：安卓 evaluateJavascript 结果走 Binder
    // （约 1MB 上限），1080p 全质量 base64 可能直接超限拿不回来
    var maxW = 1280;
    if (w > maxW) { h = Math.round(h * maxW / w); w = maxW; }
    var cv = document.createElement('canvas');
    cv.width = w; cv.height = h;
    cv.getContext('2d').drawImage(target, 0, 0, w, h);
    return cv.toDataURL('image/jpeg', 0.85);
  } catch(e) { return ''; }
})();
''';

  /// 开始网页录制 JS：捕获正在播放的 video 流并启动 MediaRecorder。
  /// 分块（base64）经 omRecChunk 回传，结束经 omRecEnd 通知。
  static const _webRecStartJs = r'''
(function(){
  try {
    if (window.__omRec) return 'busy';
    function allVideos(root){
      var out = Array.prototype.slice.call(root.querySelectorAll('video'));
      var frames = root.querySelectorAll('iframe');
      for (var i=0;i<frames.length;i++){
        try { var d = frames[i].contentDocument;
              if (d) out = out.concat(allVideos(d)); } catch(e) {}
      }
      return out;
    }
    var vs = allVideos(document);
    // 录制目标 = 主视频（可见面积最大）；优先选在播的，隐藏预览/
    // 广告播放器不参与，避免录到错误画面
    function areaOf(v){
      try {
        var r = v.getBoundingClientRect();
        return (r.width >= 80 && r.height >= 60) ? r.width * r.height : 0;
      } catch(e) { return 0; }
    }
    var target = null, bestA = 0;
    for (var i=0;i<vs.length;i++){
      if (vs[i].paused || vs[i].ended || vs[i].readyState < 2) continue;
      var a = areaOf(vs[i]);
      if (a > bestA) { bestA = a; target = vs[i]; }
    }
    if (!target) {
      bestA = 0;
      for (var j=0;j<vs.length;j++){
        var a2 = areaOf(vs[j]);
        if (a2 > bestA) { bestA = a2; target = vs[j]; }
      }
    }
    if (!target) return 'novideo';
    // 优先用 video.captureStream（原画质、带音轨）；安卓 WebView 上它可能
    // 不存在，或者返回一条没有视频轨的空流——这时改用 canvas 定时抓帧
    // 再 captureStream（能录，代价是没有音轨）。用户实测安卓录出来 0 秒
    // 就是踩了前一种情况。
    var capture = target.captureStream || target.mozCaptureStream;
    var stream = null;
    if (capture) {
      try {
        stream = capture.call(target);
        var vt = (stream && stream.getVideoTracks) ? stream.getVideoTracks() : [];
        if (!vt || vt.length === 0) stream = null;
      } catch(e) { stream = null; }
    }
    if (!stream) {
      var cw = target.videoWidth || 1280;
      var ch = target.videoHeight || 720;
      // 超过 1080p 按比例缩到 1080p：手机 canvas 逐帧拷贝 + 软件编码
      // 扛不住更高分辨率，硬录 4K 会严重掉帧
      var maxSide = Math.max(cw, ch);
      if (maxSide > 1920) {
        var k = 1920 / maxSide;
        cw = Math.round(cw * k);
        ch = Math.round(ch * k);
      }
      var cv = document.createElement('canvas');
      cv.width = cw; cv.height = ch;
      var ctx = cv.getContext('2d', { alpha: false });
      window.__omRecCanvas = cv;
      function drawFrame(){
        try { ctx.drawImage(target, 0, 0, cw, ch); } catch(e) {}
      }
      // 优先 requestVideoFrameCallback：只在真有新帧时画一次，帧率跟源
      // 一致且不空转；不支持时退回 33ms（30fps）定时器。旧的 40ms 定时器
      // + 25fps 在安卓上就是用户看到的「缓慢卡顿」。
      window.__omRecRafOn = true;
      if (target.requestVideoFrameCallback) {
        var tick = function(){
          if (!window.__omRecRafOn) return;
          drawFrame();
          target.requestVideoFrameCallback(tick);
        };
        target.requestVideoFrameCallback(tick);
      } else {
        window.__omRecTimer = setInterval(drawFrame, 33);
      }
      drawFrame();
      try { stream = cv.captureStream ? cv.captureStream(30) : null; } catch(e) { stream = null; }
    }
    if (!stream) return 'nocapture';
    var vw = target.videoWidth || 1280;
    var vh = target.videoHeight || 720;
    // 码率按分辨率给。MediaRecorder 默认只给 ~2.5Mbps，1080p 会糊成
    // 马赛克，编码器为了追不上还会主动丢帧（用户反馈的「卡顿」）。
    var vbps = Math.max(2500000,
        Math.min(10000000, Math.round(vw * vh * 3)));
    var mime = '';
    // 优先 mp4（与 fvp 原生录制格式一致），WebView2/Edge 支持 H.264；
    // 安卓 WebView 一般只支持 WebM：先试 VP8（硬件编码支持最广），
    // VP9 软件编码在 1080p 下会掉帧，放后面
    var cands = [
      'video/mp4;codecs=avc1.42E01E,mp4a.40.2',
      'video/mp4',
      'video/webm;codecs=vp8,opus',
      'video/webm;codecs=vp8',
      'video/webm;codecs=vp9,opus',
      'video/webm'
    ];
    for (var m=0;m<cands.length;m++){
      try { if (MediaRecorder.isTypeSupported(cands[m])) { mime = cands[m]; break; } } catch(e){}
    }
    // isTypeSupported 说支持、构造时仍可能抛（WebView2 的 mp4 录制就
    // 有过「声明支持但 new MediaRecorder 直接抛 NotSupportedError」），
    // 逐个候选兜底，最后再退回默认构造
    var rec = null;
    var tries = mime ? [mime] : cands;
    for (var t=0;t<tries.length && !rec;t++){
      try {
        rec = new MediaRecorder(stream, {
          mimeType: tries[t],
          videoBitsPerSecond: vbps,
          audioBitsPerSecond: 128000
        });
        mime = tries[t];
      } catch(e) { rec = null; }
    }
    if (!rec) {
      try {
        rec = new MediaRecorder(stream, { videoBitsPerSecond: vbps });
        mime = '';
      } catch(e) { return 'err'; }
    }
    window.__omRec = rec;
    window.__omRecChain = Promise.resolve();
    rec.ondataavailable = function(e){
      if (!e.data || !e.data.size) return;
      var blob = e.data;
      window.__omRecChain = window.__omRecChain.then(function(){
        return new Promise(function(resolve){
          var fr = new FileReader();
          fr.onload = function(){
            try {
              var s = (fr.result || '').toString();
              var i = s.indexOf('base64,');
              if (i >= 0) {
                window.flutter_inappwebview.callHandler('omRecChunk', s.substring(i+7));
              }
            } catch(err) {}
            resolve();
          };
          fr.onerror = function(){ resolve(); };
          fr.readAsDataURL(blob);
        });
      });
    };
    rec.start(2000);
    var ext = (mime && mime.indexOf('mp4') >= 0) ? 'mp4' : 'webm';
    return 'ok:' + ext;
  } catch(e) { return 'err'; }
})();
''';

  /// 停止网页录制 JS：停止 MediaRecorder，所有分块回传完成后
  /// 发 omRecEnd 通知 Dart 收尾。
  static const _webRecStopJs = r'''
(function(){
  try {
    var rec = window.__omRec;
    if (!rec) return 'none';
    window.__omRec = null;
    // canvas 抓帧兜底：停录时收掉定时器/帧回调
    window.__omRecRafOn = false;
    if (window.__omRecTimer) {
      try { clearInterval(window.__omRecTimer); } catch(e) {}
      window.__omRecTimer = null;
    }
    window.__omRecCanvas = null;
    rec.onstop = function(){
      var chain = window.__omRecChain || Promise.resolve();
      chain.then(function(){
        try { window.flutter_inappwebview.callHandler('omRecEnd', 1); } catch(e) {}
      });
    };
    rec.stop();
    return 'ok';
  } catch(e) {
    try { window.flutter_inappwebview.callHandler('omRecEnd', 1); } catch(_) {}
    return 'err';
  }
})();
''';

  /// 网页频道「直连流」录制兜底：页面里拿不到视频时才走这里。
  ///
  /// 只接**未加密**的 HTTP-FLV 与直连 mp4/mp3。HLS/DASH 一律不接：
  /// 这类源大量带 AES-128 / SAMPLE-AES / DRM（央视频、咪咕等），
  /// 原始字节是密文，不解码直接落盘就是一堆没法播的数据——用户反馈
  /// 「嗅探到的是加密的，不录解码后的画面没有意义」。能解码的常规情况
  /// 已经由 [_startWebRecording] 覆盖。
  Future<bool> _startWebStreamRecording() async {
    final t = _sniffTarget;
    if (t == null || t.url.isEmpty || CastStreamRecorder.isRecording) {
      return false;
    }
    final kind = _sniffKindOf(t.url);
    if (kind != 'flv' && kind != 'direct') {
      CastLog.write('web rec direct skipped: $kind may be encrypted');
      return false;
    }
    if (kind == 'flv') {
      final playable = await checkSniffedStreamPlayable(
        url: t.url,
        kind: 'flv',
        referer: t.referer,
        userAgent: t.ua,
      );
      if (!playable) return false;
    }
    final err = await CastStreamRecorder.start(
      url: t.url,
      name: _currentChannel?.name ?? 'web',
      userAgent: t.ua,
      referer: t.referer,
      subDir: 'recordings',
      throttle: !_settings.castRecordFullSpeed,
    );
    if (err != null) {
      CastLog.write('web rec direct failed: $err -> mediarecorder');
      return false;
    }
    CastStreamRecorder.onFinished = _onCastRecorderFinished;
    if (!CastStreamRecorder.isRecording) {
      CastStreamRecorder.onFinished = null;
      return false;
    }
    _usingCastRecorder = true;
    _isRecording = true;
    _recordPath = CastStreamRecorder.filePath;
    CastLog.write('web rec direct path=$_recordPath kind=$kind');
    notifyListeners();
    return true;
  }

  /// 嗅探流类型（给 [checkSniffedStreamPlayable] 用）
  static String? _sniffKindOf(String url) {
    final u = url.toLowerCase();
    if (u.contains('.m3u8') || u.contains('.m3u')) return 'hls';
    if (u.contains('.mpd')) return 'dash';
    if (u.contains('.flv')) return 'flv';
    final p = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    if (p.endsWith('.m3u8')) return 'hls';
    if (p.endsWith('.mpd')) return 'dash';
    if (p.endsWith('.flv')) return 'flv';
    // 无后缀的直连 mp4/mp3 也能录（直连下载），其它类型先不猜
    if (p.endsWith('.mp4') || p.endsWith('.m4a') || p.endsWith('.mp3')) {
      return 'direct';
    }
    return null;
  }

  /// 网页录制启动（网页频道录制主路径，桌面/安卓通用）
  Future<bool> _startWebRecording() async {
    final eval = _webEval;
    if (eval == null || _isRecording) return false;
    try {
      _webRecBytes = 0;
      _webRecStarting = true;
      _pendingWebChunks.clear();
      final r = await eval(_webRecStartJs);
      final rs = r?.toString() ?? '';
      if (!rs.startsWith('ok')) {
        _webRecStarting = false;
        _lastError = rs == 'novideo' ? '网页中未找到可录制的视频' : '网页不支持视频录制';
        return false;
      }
      // JS 返回实际容器格式（mp4 优先，回退 webm）
      final ext = rs.substring(3) == 'mp4' ? 'mp4' : 'webm';
      _recordPath = await captureService.buildFilePath(
          'recordings', _currentChannel?.name ?? 'web', ext);
      _webRecDone = Completer<void>();
      _isRecording = true;
      // JS 起录后第一批分片可能比 buildFilePath 先到：一次性补写成一段，
      // 避免开头 1-2 秒丢帧（分块单独 await 还可能打乱先后顺序）
      _webRecStarting = false;
      if (_pendingWebChunks.isNotEmpty) {
        final bytes = BytesBuilder(copy: false);
        for (final b64 in _pendingWebChunks) {
          try {
            bytes.add(base64Decode(b64));
          } catch (_) {}
        }
        _pendingWebChunks.clear();
        final data = bytes.takeBytes();
        if (data.isNotEmpty) {
          await captureService.appendBytes(_recordPath!, data);
          _webRecBytes += data.length;
        }
      }
      notifyListeners();
      return true;
    } catch (e) {
      _webRecStarting = false;
      _pendingWebChunks.clear();
      _lastError = '网页录制启动失败: $e';
      _recordPath = null;
      return false;
    }
  }

  /// 网页录制停止：通知网页停止 MediaRecorder，等末尾分块全部落盘
  Future<String?> _stopWebRecording() async {
    final eval = _webEval;
    final done = _webRecDone;
    try {
      await eval?.call(_webRecStopJs);
      if (done != null) {
        await done.future.timeout(const Duration(seconds: 5), onTimeout: () {});
      }
    } catch (_) {}
    final path = _webRecBytes > 0 ? _recordPath : null;
    // 0 字节文件没有意义（用户看到的「0 秒录像」），顺手删掉，
    // 界面上按「未捕获到视频数据」提示
    if (path == null && _recordPath != null) {
      await captureService.deleteFile(_recordPath!);
    }
    _isRecording = false;
    _recordPath = null;
    _webRecDone = null;
    _webRecBytes = 0;
    _webRecStarting = false;
    _pendingWebChunks.clear();
    notifyListeners();
    return path;
  }

  /// JS bridge 回传的录制分块（base64），追加写入录制文件
  Future<void> appendWebRecordingChunk(String b64) async {
    if (b64.isEmpty) return;
    final path = _recordPath;
    if (path == null) {
      // 起录阶段路径还没就绪：先缓存（见 _startWebRecording）
      if (_webRecStarting) _pendingWebChunks.add(b64);
      return;
    }
    if (!_isRecording) return;
    try {
      final bytes = base64Decode(b64);
      await captureService.appendBytes(path, bytes);
      _webRecBytes += bytes.length;
      notifyListeners();
    } catch (_) {}
  }

  /// JS bridge 通知录制流已结束（最后分块已回传）
  void finishWebRecording() {
    if (_webRecDone != null && !_webRecDone!.isCompleted) {
      _webRecDone!.complete();
    }
  }

  /// 网页频道探测到拿不到画面：隐藏截图/录制入口（换台/刷新网页复位）
  void _markWebCaptureUnsupported() {
    if (_webCaptureUnsupported) return;
    _webCaptureUnsupported = true;
    CastLog.write('web capture unsupported: ${_currentChannel?.name ?? '-'}');
    notifyListeners();
  }

  /// 截取当前视频帧保存为 PNG（固定文件夹）。
  /// 网页频道走 WebView 截图桥，返回的就是 PNG 字节，直接落盘。
  Future<String?> takeScreenshot() async {
    if (_webPageActive) {
      // 1) 先从 <video> 元素取帧（安卓上这是唯一能拿到画面的方式：
      //    WebView.draw() 抓不到硬件视频层，截出来是全黑）
      try {
        final r = await _webEval?.call(_webShotJs);
        final s = r?.toString() ?? '';
        final i = s.indexOf('base64,');
        if (i > 0) {
          final bytes = base64Decode(s.substring(i + 7));
          if (bytes.isNotEmpty) {
            final name = _currentChannel?.name ?? 'web_screenshot';
            final path =
                await captureService.buildFilePath('screenshots', name, 'jpg');
            await captureService.saveBytes(path, bytes);
            return _publishToGallery(path, video: false);
          }
        }
      } catch (_) {}
      // 2) 安卓不再退回 WebView.draw()：它抓不到硬件视频层，只会得到
      //    一张黑图（用户实测），干脆判定这个频道不可截图、隐藏入口
      if (MediaCaptureService.isAndroid) {
        _markWebCaptureUnsupported();
        return null;
      }
      // 桌面回退 WebView2 截图（合成层取图，含视频画面）
      final shot = _webScreenshot;
      if (shot == null) {
        _markWebCaptureUnsupported();
        return null;
      }
      try {
        final bytes = await shot();
        if (bytes == null || bytes.isEmpty) {
          _markWebCaptureUnsupported();
          return null;
        }
        final name = _currentChannel?.name ?? 'web_screenshot';
        final path =
            await captureService.buildFilePath('screenshots', name, 'png');
        await captureService.saveBytes(path, Uint8List.fromList(bytes));
        return _publishToGallery(path, video: false);
      } catch (e) {
        _lastError = '网页截图失败: $e';
        return null;
      }
    }
    final vc = _videoController;
    if (vc == null || !vc.value.isInitialized) return null;
    try {
      // MDK 原生截帧（fvp snapshot）返回 PNG 字节
      final png = await vc.snapshotPng();
      if (png == null || png.isEmpty) return null;
      final name = _currentChannel?.name ?? 'screenshot';
      final path =
          await captureService.buildFilePath('screenshots', name, 'png');
      await captureService.saveBytes(path, png);
      return _publishToGallery(path, video: false);
    } catch (e) {
      _lastError = '截图失败: $e';
      return null;
    }
  }

  // ==================== 播放列表/EPG 源管理（代理方法） ====================

  Future<void> addPlaylist(PlaylistSource source) async {
    await sourceManager.addPlaylist(source);
    // 首个播放列表自动选中并加载频道，让左侧列表立即可读
    if (sourceManager.currentPlaylistId == null) {
      await selectPlaylist(source.id);
      // 解析结果是 0 频道：盒子生态里很常见——地址其实是影视点播分发页，
      // 或直播配置已下架。明确告知，别让用户以为卡住了
      final total = _categories.fold<int>(0, (a, c) => a + c.channels.length);
      if (total == 0) {
        OsdBus.show('该地址没有解析到直播频道（影视点播站或已失效的源）',
            icon: Icons.warning_amber_rounded);
      }
    } else {
      notifyListeners();
    }
  }

  // ==================== 我的电台（在线目录） ====================

  // ---------- 左侧「电台」标签用的目录（跨源，不影响当前源） ----------

  List<ChannelCategory> _radioCategories = const [];
  bool _radioCatalogLoaded = false;

  /// 内置精选 + 我的电台；未加载完时为空，抽屉会显示加载态
  List<ChannelCategory> get radioCategories => _radioCategories;

  bool get radioCatalogLoaded => _radioCatalogLoaded;

  /// 当前电视源的频道（给「电视伴音」自动匹配用）——
  /// 用电视域（已剔除纯电台分组），电台台不该参与伴音匹配
  List<Channel> get _tvSourceChannels =>
      [for (final c in categories) ...c.channels];

  Future<void> ensureRadioCatalog() async {
    if (_radioCatalogLoaded) return;
    try {
      _radioCategories = await RadioCatalog.all(tvChannels: _tvSourceChannels);
      _radioCatalogLoaded = true;
    } catch (e) {
      debugPrint('[RadioCatalog] load failed: $e');
      _radioCatalogLoaded = true;
    }
    notifyListeners();
  }

  /// 「我的电台」增删后只重建自己那一段，不重读安装包
  void _refreshRadioCatalog() {
    final rebuilt = RadioCatalog.rebuildIfLoaded(tvChannels: _tvSourceChannels);
    if (rebuilt == null) return;
    _radioCategories = rebuilt;
  }

  /// 整表重读电台目录（内置清单更新 / 设置页「刷新」）：
  /// 与电视当前源完全无关，不碰 _categories
  Future<void> reloadRadioCatalog() async {
    _radioCatalogLoaded = false;
    await ensureRadioCatalog();
  }

  bool isStationSaved(String stationId) => RadioLibrary.contains(stationId);

  /// 把在线目录里的电台加进「我的电台」
  Future<void> addRadioStation(RadioStation station) async {
    final added = await RadioLibrary.add(station);
    if (!added) return;
    await _afterRadioLibraryChanged();
    debugPrint('[Radio] added ${station.name}');
  }

  Future<void> removeRadioStation(String stationId) async {
    final removed = await RadioLibrary.remove(stationId);
    if (!removed) return;
    await _afterRadioLibraryChanged();
  }

  /// 库变化后：补源条目、必要时重载电台目录
  ///
  /// 只动电台域：电台目录与电视当前源互不相干，这里绝不 refreshChannels
  Future<void> _afterRadioLibraryChanged() async {
    // 最后一个台被删：把「我的电台」源一并收回，源列表里不留空条目
    if (RadioLibrary.isEmpty) {
      await sourceManager.removePlaylist(PlaylistSource.radioLibraryId);
      _refreshRadioCatalog();
      notifyListeners();
      return;
    }
    await sourceManager.ensureRadioLibrarySource();
    _refreshRadioCatalog();
    notifyListeners();
  }

  /// 恢复被删除的内置电台源（只重建电台目录，不碰电视当前源）
  Future<void> restoreBuiltinRadio() async {
    await sourceManager.restoreBuiltinRadio();
    RadioCatalog.invalidate();
    await reloadRadioCatalog();
  }

  bool get builtinRadioRemoved => sourceManager.builtinRadioRemoved;

  Future<void> removePlaylist(String id) async {
    await sourceManager.removePlaylist(id);
    if (sourceManager.currentPlaylistId == null) {
      _categories = [];
    }
    notifyListeners();
  }

  /// 编辑播放列表（名称/地址/类型）；当前源地址变化时重新加载频道
  Future<void> editPlaylist(PlaylistSource source) async {
    final idx = sourceManager.playlists.indexWhere((p) => p.id == source.id);
    final urlChanged =
        idx >= 0 && sourceManager.playlists[idx].url != source.url;
    await sourceManager.updatePlaylist(source);
    if (urlChanged && sourceManager.currentPlaylistId == source.id) {
      await refreshChannels();
    } else {
      notifyListeners();
    }
  }

  Future<void> selectPlaylist(String? id) async {
    // 电台源不是「电视当前源」的一种：电台页签里点它只刷电台目录，
    // 不许动电视清单（以前这里会 refreshChannels，电视那栏直接清空）
    if (PlaylistSource.isRadioSourceId(id)) {
      await reloadRadioCatalog();
      notifyListeners();
      return;
    }
    await sourceManager.selectPlaylist(id);
    if (id != null) {
      await refreshChannels();
    } else {
      _categories = [];
      notifyListeners();
    }
  }

  Future<void> addEpg(EpgSource source) async {
    await sourceManager.addEpg(source);
    // 首个 EPG 源自动选中并加载节目单
    if (sourceManager.currentEpgId == null) {
      await selectEpg(source.id);
    } else {
      notifyListeners();
    }
  }

  Future<void> removeEpg(String id) async {
    await sourceManager.removeEpg(id);
    notifyListeners();
  }

  /// 编辑 EPG（名称/地址）；当前源地址变化时重新加载节目单
  Future<void> editEpg(EpgSource source) async {
    final idx = sourceManager.epgs.indexWhere((e) => e.id == source.id);
    final urlChanged = idx >= 0 && sourceManager.epgs[idx].url != source.url;
    await sourceManager.updateEpg(source);
    if (urlChanged && sourceManager.currentEpgId == source.id) {
      await refreshEpg();
    } else {
      notifyListeners();
    }
  }

  Future<void> selectEpg(String? id) async {
    await sourceManager.selectEpg(id);
    if (id != null) {
      await refreshEpg();
    } else {
      notifyListeners();
    }
  }

  // ==================== 内置节目单（央视网） ====================

  /// 手动抓一次内置节目单（设置页 / 网页管理端共用）。
  ///
  /// 抓的是「今天 + 明天」两天，成功后让当前源重新解析；失败只提示，
  /// 保留旧节目单，界面不会突然空掉。
  Future<void> updateBuiltinEpg() async {
    final (ok, msg) = await BuiltinEpg.refresh(force: true);
    OsdBus.show(msg, icon: ok ? Icons.check_circle : Icons.error_outline);
    if (ok) {
      await sourceManager.invalidateEpgCache(BuiltinEpg.sourceId);
      if (sourceManager.currentEpg?.url == BuiltinEpg.localUrl) {
        await refreshEpg();
      }
    }
    notifyListeners();
  }

  /// 恢复被删掉的内置节目单
  Future<void> restoreBuiltinEpg() async {
    await sourceManager.restoreBuiltinEpg();
    notifyListeners();
  }

  // ==================== NumLock 状态守护（Windows runner 层实现） ====================
  // Flutter Windows 引擎在窗口初始化时会把 NumLock 意外同步为关闭。
  // 该修复必须在原生 runner 的 UI 线程做（Dart FFI 线程没有消息队列，
  // GetKeyState 恒返回 0 会误判并主动翻转，反而把 NumLock 关掉）：
  // CI 构建时由 .github/workflows/build.yml 向 windows/runner/main.cpp
  // 注入「启动保存状态 + 15 秒定时器恢复」代码，见 Patch Windows runner 步骤。

  Future<void> _disposeVideoController() async {
    // 先尝试释放上一轮 dispose 挂起的孤儿实例
    _retryOrphanDispose();
    final c = _videoController;
    if (c != null) {
      final closure = _videoListenerClosure;
      _videoListenerClosure = null;
      _videoController = null;
      if (closure != null) {
        try {
          c.removeListener(closure);
        } catch (_) {}
      }
      // 先摘监听再释放：内核 release 自身幂等；超时仅意味着底层仍在
      // 释放，绝不重复调用
      //
      // 兜底静音：pause 在个别机器上会卡住/超时，一旦 release 也被挂起，
      // 旧实例的音频会和新台叠在一起（电台 → 直播时最明显，用户听到「直播
      // 在播、后面还有电台声」）。这里先把音量归零：异步调用、不等结果、
      // 失败也无害，但能保证最坏情况下旧实例已经没声。
      try {
        c.setVolume(0);
      } catch (_) {}
      // 释放前先 pause：release 在个别机器上会卡住/超时，这里以前直接
      // 放弃该实例，但它的音频仍在响——切到网页直播就变成「网页声 +
      // 后台电台声」两路叠音（用户实测）。先 pause 把声音掐掉，后面
      // release 超时也不影响听感。
      try {
        await c.pause().timeout(const Duration(seconds: 2));
      } catch (_) {}
      try {
        await c.release().timeout(const Duration(seconds: 5));
      } on TimeoutException {
        // 底层释放仍在进行：不再登记重试，直接放弃该实例
      } catch (_) {
        // 明确失败（非超时）：登记孤儿，下次播放前再释放一次
        _orphanControllers.add(c);
      }
    }
  }

  /// dispose 明确失败的控制器：不阻塞当前流程，后续单次重试释放。
  /// release 自身幂等（_disposed 守卫），重复调用不会重复释放 native
  final Set<OmiVideoBackend> _orphanControllers = <OmiVideoBackend>{};

  void _retryOrphanDispose() {
    if (_orphanControllers.isEmpty) return;
    final list = List<OmiVideoBackend>.from(_orphanControllers);
    _orphanControllers.clear();
    for (final c in list) {
      c
          .release()
          .timeout(const Duration(seconds: 8))
          .then((_) {}, onError: (_) {});
    }
  }

  // ==================== 换台预读（↑/↓ 停留期间提前握手） ====================
  // 用户语义：按 ↑/↓ 只是「把下一个台的地址读进来」，画面仍是当前台；
  // 停顿超过换台停留时间才真正切流。
  //
  // 【重要】这里**只做 DNS + TCP 连接**，绝不向流地址发 HTTP 请求：
  // 上一版用 GET 预读，很多直播服务器是单会话/带 token 的，同一地址
  // 被第二次请求会踢掉当前这条连接 —— 用户实测「一按上下键当前台就
  // 断流卡住」，看着像立刻换台。只连端口不请求 URL，既能预热 DNS/TCP，
  // 又完全不影响正在播的流。同一地址只预读一次，长按连刷不重复建连。

  String? _preconnectUrl;

  Future<void> preconnectChannel(Channel channel) async {
    if (channel.isWebPage || channel.streamUrls.isEmpty) return;
    final url = channel.streamUrls.first;
    if (url == _preconnectUrl) return;
    _preconnectUrl = url;
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return;
    final secure = uri.scheme == 'https' || uri.scheme == 'wss';
    final port = uri.hasPort
        ? uri.port
        : (secure ? 443 : (uri.scheme == 'rtsp' ? 554 : 80));
    unawaited(warmHost(uri.host, port));
  }

  /// App 是否在后台（后台电台的 UI/通知策略会用到）
  bool _appBackgrounded = false;

  /// 用户自己按的暂停。用来区分「用户暂停」和「系统抢音频焦点导致
  /// 底层暂停」（连蓝牙音箱、来电报、别的 App 出声），后者回前台自动续播。
  bool _userPaused = false;
  bool _systemPaused = false;

  /// 系统抢焦点（连蓝牙音箱/来电/别的 App 出声）把内核暂停后，音频输出
  /// 已经和「新路由」脱钩了：原地 `play()` 会「状态在播、就是没声音」，
  /// 只有重建内核（=用户说的重新选台）才恢复。标记到下一次恢复时用
  /// 重载代替原地续播（待办：电台专属，视频重载会丢进度）。
  bool _audioRebuildNeeded = false;

  /// 上一次内核上报的播放态，用于在监听回调里识别"外部暂停"
  bool _lastVideoIsPlaying = false;

  /// 现在是否处于后台。
  ///
  /// 不只看 AppLifecycleListener 标记：某些系统/通知栏交互下 onHide
  /// 不一定及时到，直接问 WidgetsBinding 的当前生命周期兜底
  bool get _isBackgroundNow {
    if (_appBackgrounded) return true;
    final s = WidgetsBinding.instance.lifecycleState;
    return s == AppLifecycleState.paused || s == AppLifecycleState.hidden;
  }

  AppLifecycleListener? _lifecycleListener;

  /// 切后台/回前台：只记录状态。
  /// MDK 没有「摘视频轨」能力；电台本身是纯音频，视频台后台走画中画，
  /// 都不需要额外处理。
  void _onAppHidden() {
    _appBackgrounded = true;
  }

  void _onAppShown() {
    _appBackgrounded = false;
    // 回前台重新同步常亮（电视端待机画面不能被系统压暗）
    _syncWakelock();
    // 后台期间被系统抢焦点暂停（连蓝牙音箱等）：回前台直接续播，
    // 不重载——连接还活着，重载只会让用户多等一次缓冲
    if (_systemPaused) {
      _systemPaused = false;
      // 音频焦点被抢（蓝牙音箱连上）后的暂停：原地续播会没有声音，
      // 必须重建内核（与用户按「播放」走同一条修复路径）
      final ch = _currentChannel;
      if (_audioRebuildNeeded && ch != null && ch.isRadio) {
        _audioRebuildNeeded = false;
        OsdBus.show('正在恢复声音', icon: Icons.volume_up);
        unawaited(_autoReloadCurrent());
        notifyListeners();
        return;
      }
      final vc = _videoController;
      if (vc != null && vc.value.isInitialized && !vc.value.isPlaying) {
        _state = PlayerState.playing;
        _userPaused = false;
        notifyListeners();
        unawaited(vc.play().catchError((_) {}));
      }
    }
    // 立刻刷一次：后台切台改的是 Dart 侧状态，回前台第一帧就该是新台
    // （不刷的话个别机型会先贴一帧旧界面再跳）
    notifyListeners();
  }

  void dispose() {
    RadioLyrics.instance.removeListener(_onRadioLyricsChanged);
    _lifecycleListener?.dispose();
    _lifecycleListener = null;
    _audioRouteTimer?.cancel();
    _audioRouteTimer = null;
    _tickTimer?.cancel();
    _epgDayTimer?.cancel();
    _bootMinTimer?.cancel();
    _castRestoreTimer?.cancel();
    _castEndedTimer?.cancel();
    _castWaitTimer?.cancel();
    _autoRetryTimer?.cancel();
    _reservationRecordTimer?.cancel();
    _reservationRecordTimer = null;
    _softErrTimer?.cancel();
    _sleepTimer?.cancel();
    _sleepTickTimer?.cancel();
    _resetWebRecording();
    _stopIcyReader();
    if (RadioRecorder.isRecording) {
      unawaited(RadioRecorder.stop());
    }
    if (_usingCastRecorder) {
      CastStreamRecorder.onFinished = null;
      unawaited(CastStreamRecorder.stop());
    }
    if (_isRecording && _videoController != null) {
      unawaited(_videoController!.stopRecord());
    }
    _disposeVideoController();
    unawaited(RadioHlsProxy.stop());
    WakelockPlus.disable();
    // 兜底：正常退出路径（shutdownForExit / prepareForExit）已经 await 过
    // 完整断开（含 150ms 发包窗口）。走到 dispose 时进程即将销毁，
    // 这里只能再发一次、不等待，能发出去算赚到（v2.3.67）。
    unawaited(dlnaService.shutdownCastLink());
    remoteAdminService.stop();
    unawaited(audioStop());
    reservationManager.dispose();
    // 退出前把未落盘的设置补写掉（去抖窗口内被杀会丢设置）
    unawaited(flushSettings());
    _settingsSaveTimer?.cancel();
    clockVisible.dispose();
    settingsNotifier.dispose();
    sleepCountdown.dispose();
    tvModeNotifier.dispose();
    super.dispose();
  }
}

/// 预检通过的网页嗅探媒体流（控制面板网页/内置来回切换时复用，
/// 避免重新嗅探）
class _SniffTarget {
  final String url;
  final String referer;
  final String ua;
  _SniffTarget({
    required this.url,
    required this.referer,
    required this.ua,
  });
}
