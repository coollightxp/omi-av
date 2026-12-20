import 'dart:async';
import 'package:file_picker/file_picker.dart';
import 'dart:io' show File, FileStat, Platform;
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/material.dart' as dialog show showDialog;
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:window_manager/window_manager.dart';

import '../core/theme/app_colors.dart';
import '../models/channel.dart';
import '../models/epg_source.dart';
import 'radio_search_dialog.dart';
import '../models/player_settings.dart';
import '../models/playlist_source.dart';
import '../services/osd_bus.dart';
import '../services/radio_lyrics.dart';
import '../services/pip.dart' show notifGranted, requestNotif, openNotifSettings;
import '../services/builtin_epg.dart';
import '../services/player_controller.dart';

import '../services/source_manager.dart';
import '../services/channel_blacklist.dart';
import '../services/channel_alias.dart';
import '../services/scene_favorites.dart';
import '../services/radio_recorder.dart';
import '../services/recording_share.dart';
import '../services/cast_log.dart';
import '../services/radio_library.dart';
import '../services/radio_catalog.dart';
import '../services/stream_probe.dart';
import '../services/web_diag.dart';
import 'ime_safe_text_field.dart';

import 'scaled_panel.dart';

export 'ime_safe_text_field.dart' show ImeSafeTextField;

/// 设置卡片之上是否压着「下一级卡片」（编辑、确认、诊断、文件选择、
/// 在线电台搜索……）。
///
/// 播放页订阅它：为 true 时把设置卡片淡出，屏幕上任何时候只有一张卡片
/// 亮着；下一级被返回/取消/关掉后自动淡回来。以前两张卡片（加半透明
/// 遮罩）叠在一起，透出来的内容混成一片，看着很乱。
final ValueNotifier<bool> settingsChildOpen = ValueNotifier<bool>(false);

/// 设置里弹下一级卡片一律走这里：弹出前先把设置卡片让开，
/// 关闭（含取消、返回、点遮罩、Esc）后恢复。
///
/// 十几处调用点逐个改是唯一可靠的办法——漏一个就会出现
/// 「两张卡片同时亮」，正是用户看到的"画面乱"。
Future<T?> showChildDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  Color? barrierColor,
  String? barrierLabel,
  bool useRootNavigator = true,
  RouteSettings? routeSettings,
  Offset? anchorPoint,
}) async {
  settingsChildOpen.value = true;
  try {
    return await dialog.showDialog<T>(
      context: context,
      builder: builder,
      barrierDismissible: barrierDismissible,
      barrierColor: barrierColor,
      barrierLabel: barrierLabel,
      useRootNavigator: useRootNavigator,
      routeSettings: routeSettings,
      anchorPoint: anchorPoint,
    );
  } finally {
    settingsChildOpen.value = false;
  }
}

typedef _ImeSafeTextField = ImeSafeTextField;

/// 选择本地文件。
/// Windows 上主窗口默认置顶（全屏时强制置顶），而 file_picker 的系统
/// 文件对话框（IFileDialog）不会自动成为置顶窗口，会被压在主窗口
/// 后面、任务栏也只闪图标。弹出前临时取消置顶，对话框关闭后恢复。
Future<PlatformFile?> _pickLocalFileWithTopmostFix() async {
  bool wasTopmost = false;
  try {
    wasTopmost = await windowManager.isAlwaysOnTop();
    if (wasTopmost) {
      await windowManager.setAlwaysOnTop(false);
      // 等窗口管理器应用完层级变更，避免对话框仍被盖住
      await Future<void>.delayed(const Duration(milliseconds: 80));
    }
  } catch (_) {
    wasTopmost = false;
  }
  try {
    return await FilePicker.pickFile(type: FileType.any);
  } finally {
    if (wasTopmost) {
      try {
        await windowManager.setAlwaysOnTop(true);
      } catch (_) {}
    }
  }
}

/// 设置面板 - 从底部弹出的设置菜单
/// 包含三个标签页：播放列表、EPG、播放器设置
class SettingsPanel extends StatefulWidget {
  final bool isOpen;
  final VoidCallback onClose;

  const SettingsPanel({
    super.key,
    required this.isOpen,
    required this.onClose,
  });

  @override
  State<SettingsPanel> createState() => _SettingsPanelState();
}

/// 歌词偏移显示：0 → 「0 秒」，正 = 延后、负 = 提前（与 ←/→ 方向一致）
String _fmtLyricsOffset(int ms) {
  if (ms == 0) return '0 秒';
  final sec = (ms.abs() / 1000).toStringAsFixed(0);
  if (ms == 0) return '0 秒';
  return '${ms > 0 ? '延后' : '提前'} $sec 秒';
}

/// 微调实时回显：按**当前偏移**算出的那一句歌词。
///
/// 为什么需要它：设置面板是从底部滑上来的全屏页，调的时候歌词块被盖住，
/// 而"整体平移"在视觉上只有跨过一行才看得出来——用户点了几下发现画面没
/// 变化，就会以为没生效。这里直接回显"现在会亮哪一句"，点一次 1 秒就能
/// 看出句子变了，生效与否一目了然。
class _LyricsOffsetPreview extends StatefulWidget {
  const _LyricsOffsetPreview({required this.controller});

  final PlayerController controller;

  @override
  State<_LyricsOffsetPreview> createState() => _LyricsOffsetPreviewState();
}

class _LyricsOffsetPreviewState extends State<_LyricsOffsetPreview> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = RadioLyrics.instance;
    final doc = l.doc;
    // 没时间轴 / 中途进台那首没有锚点：这时候微调本来就不参与运算，
    // 必须说清楚，否则用户会一直加一直没反应
    if (doc == null || !doc.synced || !l.hasAnchor) {
      return const Text(
        '当前这首没有可用的时间基准（无同步歌词，或进台第一首），'
        '微调对它不生效',
        style: TextStyle(color: Color(0xFFFFB74D), fontSize: 12),
      );
    }
    final i = l.indexAt(widget.controller.position);
    final text = (i >= 0 && i < doc.lines.length)
        ? doc.lines[i].text.trim()
        : '（前奏 / 间奏）';
    return Row(
      children: [
        const Icon(Icons.subtitles_outlined,
            size: 13, color: Color(0xFF7FD3A0)),
        const SizedBox(width: 5),
        Expanded(
          child: Text(
            '立即生效 · 当前句：$text',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Color(0xFF7FD3A0), fontSize: 12),
          ),
        ),
      ],
    );
  }
}

class _SettingsPanelState extends State<SettingsPanel>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;

  /// 顶部页签的焦点节点：上下键可以落到这里，左右键在这里切页签
  final FocusNode _navFocus = FocusNode(debugLabel: 'settingsTabBar');

  /// 设置内容根节点：判断当前焦点是否已在面板内
  final GlobalKey _panelKey = GlobalKey();

  /// 面板根焦点节点：上下键在这里统一处理。它自己不取焦点、不参与遍历，
  /// 只是包住全部内容，让按键一定能先在面板内处理掉（不依赖
  /// HardwareKeyboard 处理器顺序）
  final FocusNode _panelFocusNode = FocusNode(
    debugLabel: 'settingsPanelRoot',
    skipTraversal: true,
    canRequestFocus: false,
  );

  /// 设置变化的独立订阅（不再依赖 PlayerController.notifyListeners，
  /// 否则每次拨开关都会重建整个播放树，正在播时就是"卡一下"）
  PlayerController? _settingsOwner;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final c = context.read<PlayerController>();
    if (!identical(c, _settingsOwner)) {
      _settingsOwner?.settingsNotifier.removeListener(_onSettingsChanged);
      _settingsOwner = c;
      c.settingsNotifier.addListener(_onSettingsChanged);
    }
  }

  void _onSettingsChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 6, vsync: this);
    // 只构建当前页签内容，切页时需要重建
    _tabController.addListener(_onTabIndexChanged);
    // 上下方向键统一由面板自己接管（见 _onVerticalKey）
    HardwareKeyboard.instance.addHandler(_onVerticalKey);
    // 下一级卡片开合时只改本卡片透明度（不重建整棵树）
    settingsChildOpen.addListener(_onChildOpenChanged);
    // 安卓端：开始采样剪贴板（粘贴按钮弹出历史供选择）
    if (_showPasteButton) _ClipHistory.ensureWatching();
  }

  @override
  void dispose() {
    settingsChildOpen.removeListener(_onChildOpenChanged);
    _settingsOwner?.settingsNotifier.removeListener(_onSettingsChanged);
    HardwareKeyboard.instance.removeHandler(_onVerticalKey);
    _tabController.removeListener(_onTabIndexChanged);
    _navFocus.dispose();
    _panelFocusNode.dispose();
    _tabController.dispose();
    super.dispose();
  }

  /// 下一级卡片开/合：只要重画本卡片（改的是 AnimatedOpacity 的终值）
  void _onChildOpenChanged() {
    if (mounted) setState(() {});
  }

  int _lastTabIndex = 0;

  /// 打开设置时的初始定位（用户反馈：以前进来焦点不知所踪，要乱按
  /// 好几下才摸到左栏）。现在打开即三件事：
  /// ① 分类回到第一个「直播源」；② 焦点直接落在左栏分类上——
  /// 上/下键立刻就能循环切分类，OK / 右键才进右栏，与两区模型一致；
  /// ③ post-frame 再取焦点，等首帧把面板布局出来，避免焦点被
  /// 动画中途的树吃掉。关闭时不做任何事，焦点自然还给播放页。
  @override
  void didUpdateWidget(covariant SettingsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.isOpen && widget.isOpen) {
      if (_tabController.index != 0) _tabController.index = 0;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.isOpen) _navFocus.requestFocus();
      });
    }
  }

  void _onTabIndexChanged() {
    if (_tabController.index == _lastTabIndex) return;
    _lastTabIndex = _tabController.index;
    if (mounted) setState(() {});
  }

  /// 当前页签内容（只构建选中的那一页，避免隐藏页的控件进入焦点遍历）
  Widget _tabPage(int index) {
    switch (index) {
      case 1:
        return _RadioSourcesTab();
      case 2:
        return _EpgTab();
      case 3:
        return _PlayerSettingsTab();
      case 4:
        return _SystemSettingsTab();
      case 5:
        return _HelpTab();
      default:
        return _PlaylistTab();
    }
  }

  /// 遥控器/键盘导航（用户定义的逻辑）：
  /// - 左栏分类（整栏只有 _navFocus 一个停靠点）：上下**循环**切分类，
  ///   OK / 右键进右栏内容区；
  /// - 右栏内容：上下**循环**走控件，互不越区；左右归控件（滑块/分段
  ///   选择），调到最左再按左才退回左栏（见 _onPanelKeyEvent）。
  ///
  /// 关键取舍：上下永远不跨区——跨区只走左右。这样遥控器用户按上下
  /// 不会突然"跳上去"，也不会在输入框里被困住（输入框不做停靠点）。
  bool _onVerticalKey(KeyEvent event) {
    if (!widget.isOpen) return false;
    // 设置里弹出对话框（编辑源、二维码等）时放行：焦点属于对话框，
    // 不能把焦点抢回设置面板
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    return _handleVertical(event);
  }

  /// 面板根焦点上的按键：与上面的全局处理器共用同一套逻辑，
  /// 保证焦点在面板内时按键一定先在这里被吃掉
  KeyEventResult _onPanelKeyEvent(FocusNode node, KeyEvent event) {
    if (!widget.isOpen) return KeyEventResult.ignored;
    // 上面压着下一级卡片（编辑/确认/扫码…）时，按键归那张卡片。
    // 设置面板只是淡出，仍在树里；不挡的话上下键会把焦点送到
    // 看不见的行尾按钮上，OK 一按就执行了（安卓实测：切台时
    // 弹出「节目单已是最新」，其实就是这条路径）
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) {
      return KeyEventResult.ignored;
    }
    if (_handleVertical(event)) return KeyEventResult.handled;
    // 宽屏双栏：内容区按左 = 回分类栏（遥控器用户左右双向都能走）
    if (event is KeyDownEvent || event is KeyRepeatEvent) {
      if (event.logicalKey == LogicalKeyboardKey.arrowLeft &&
          !_navFocus.hasFocus &&
          // 输入框里按左是移光标，不能把焦点抢回分类栏
          !_focusInEditableText &&
          _stopIndexOf(_contentStops(), FocusManager.instance.primaryFocus) >=
              0) {
        _navFocus.requestFocus();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  bool get _focusInEditableText =>
      FocusManager.instance.primaryFocus?.context
          ?.findAncestorWidgetOfExactType<EditableText>() !=
      null;

  /// 内容区所有可聚焦节点的树顺序（不含分类栏）。
  ///
  /// 两条规则，都是为了"上下键一格一格按视觉顺序走"：
  /// 1. **输入框也要算停靠点**：直播源的名称/地址、分组过滤这些都必须
  ///    能按到（用户反馈：一路往下跳，输入框被整个跳过）；
  /// 2. **只留最外层**：SwitchListTile / Slider / InkWell 内部还会再建
  ///    焦点节点，不去重就会出现同一行停两次、顺序看起来乱蹦。
  List<FocusNode> _contentStops() {
    final all = <FocusNode>[];
    for (final n in _panelFocusNode.traversalDescendants) {
      if (n == _navFocus) continue;
      if (!n.canRequestFocus || n.context == null) continue;
      all.add(n);
    }
    final keep = <FocusNode>[];
    for (final n in all) {
      var p = n.parent;
      var nested = false;
      while (p != null) {
        if (keep.contains(p)) {
          nested = true;
          break;
        }
        p = p.parent;
      }
      if (!nested) keep.add(n);
    }
    return keep;
  }

  /// 当前焦点在 [stops] 里的位置：焦点可能落在某个停靠点的**子节点**上
  /// （输入框内的 EditableText、按钮内部的 InkWell 焦点等），
  /// 这时要沿祖先链找最近的那个停靠点，否则会误判成"不在列表里"
  /// 而把头/尾当成目标——表现就是跳得很乱。
  int _stopIndexOf(List<FocusNode> stops, FocusNode? from) {
    var cur = from;
    while (cur != null) {
      final i = stops.indexOf(cur);
      if (i >= 0) return i;
      cur = cur.parent;
    }
    return -1;
  }

  /// 上下键在设置里移动焦点：
  ///
  /// 两区模型（用户定义的遥控器逻辑）：
  /// - 左栏分类：上下在 6 个分类间**循环**；OK / 右键进入右栏内容区；
  /// - 右栏内容：上下在控件间**循环**（到底再按下回最上，到顶再按上回
  ///   最下）；左右留给控件自己（滑块/分段选择），没有左右语义或已调到
  ///   最左时按左，一路退回左栏分类（见 _onPanelKeyEvent）。
  ///
  /// 不再有「到顶按上跳回分类栏」——用户明确要求上下只在页内循环，
  /// 只有左右才在两区之间跳。
  bool _handleVertical(KeyEvent event) {
    if (!widget.isOpen) return false;
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return false;
    final key = event.logicalKey;
    final isUp = key == LogicalKeyboardKey.arrowUp;
    if (!isUp && key != LogicalKeyboardKey.arrowDown) return false;

    // 输入法正在组词：上下键归输入法（中文候选词），面板不许抢
    if (_imeComposing) return false;

    // 分类栏持有焦点：上下循环切换分类
    if (_navFocus.hasFocus) {
      final n = _tabController.length;
      if (n <= 1) return true;
      _tabController.index = (_tabController.index + (isUp ? -1 : 1) + n) % n;
      return true;
    }

    final stops = _contentStops();
    if (stops.isEmpty) {
      _navFocus.requestFocus();
      return true;
    }
    final idx = _stopIndexOf(stops, FocusManager.instance.primaryFocus);
    if (idx < 0) {
      // 焦点确实不在面板里（刚打开）：从内容区第一项开始
      stops.first.requestFocus();
      _scrollFocusedIntoView();
      return true;
    }
    // 循环：越过最后一格回第一格，越过第一格回最后一格
    final target = (idx + (isUp ? -1 : 1) + stops.length) % stops.length;
    stops[target].requestFocus();
    _scrollFocusedIntoView();
    return true;
  }

  /// 输入法是否正在组词（组词期间上下键要留给候选词）
  bool get _imeComposing {
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null) return false;
    final et = ctx.findAncestorWidgetOfExactType<EditableText>();
    if (et == null) return false;
    final c = et.controller.value.composing;
    return c.isValid && !c.isCollapsed;
  }

  /// 把当前焦点滚到可视区（设置内容是可滚动的长列表）。
  /// 焦点变更在微任务里生效，下一帧再取 primaryFocus。
  /// 从分类栏进入内容区：聚焦右栏第一个可聚焦控件
  void _focusFirstContent() {
    final stops = _contentStops();
    if (stops.isEmpty) return;
    stops.first.requestFocus();
    _scrollFocusedIntoView();
  }

  void _scrollFocusedIntoView() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final target = FocusManager.instance.primaryFocus?.context;
      if (target == null || !target.mounted) return;
      Scrollable.ensureVisible(
        target,
        duration: const Duration(milliseconds: 120),
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    // 面板常驻挂载（靠位移+透明度收放），**关闭时必须把整棵子树移出
    // 焦点树**：否则里面的输入框/行尾按钮还能持有焦点。安卓实测后果：
    // ① 切台时输入法自己蹦出来（隐藏输入框仍连着输入连接）；
    // ② OK 被设置里「立即更新节目单」吃掉，弹「节目单已是最新」。
    // 光判 isOpen 不接按键不够——焦点留在里面时，激活走的是焦点树，
    // 不经过按键分发。
    //
    // 注意包装顺序：AnimatedPositioned 必须是 Stack 的**直接子级**
    // （定位靠 Stack 的 parent data），ExcludeFocus/IgnorePointer 只能
    // 套在它里面——v2.1.43 把它们包在了外面，定位失效，滑下去的面板
    // 露在屏幕上成了一层灰罩（2.1.43 实测）。
    return AnimatedPositioned(
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeInOutCubic,
      bottom: widget.isOpen ? 0 : -MediaQuery.of(context).size.height,
      left: 0,
      right: 0,
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 200),
        // 上面压了下一级卡片（编辑/确认/诊断/扫码…）就先淡出，
        // 屏幕上只亮一张卡片；关掉下一级自动淡回来
        opacity: widget.isOpen && !settingsChildOpen.value ? 1.0 : 0.0,
        // 关闭时整棵子树退出焦点树 + 不响应指针（详见 build 开头注释）
        child: IgnorePointer(
          ignoring: !widget.isOpen,
          child: ExcludeFocus(
            excluding: !widget.isOpen,
            child: ScaledPanel(
          alignment: Alignment.bottomCenter,
          scale: panelScaleOf(context) * windowFitScaleOf(context),
          // 限宽居中：设置面板不再通栏铺满，宽屏下保持 760 逻辑像素以内
          child: Align(
            alignment: Alignment.bottomCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              // RepaintBoundary + 不透明底色：局部重绘漏洞的兜底
              child: RepaintBoundary(
                // 鼠标右键 = 返回上一级（与遥控器返回、Esc 同一语义）。
                // 播放页那层全屏右键监听在设置打开时是摘掉的（否则会盖在
                // 卡片上面、把输入框的全选/复制菜单也一起吞掉），所以这
                // 里必须在卡片自身上接住。卡片里的输入框自带右键处理，
                // 命中输入框时由它赢下手势竞技场，右键仍是系统菜单。
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onSecondaryTapUp: (_) => widget.onClose(),
                  child: Material(
                    color: AppColors.overlaySolid,
                    elevation: 28,
                    shape: const RoundedRectangleBorder(
                      borderRadius:
                          BorderRadius.vertical(top: Radius.circular(16)),
                      side: BorderSide(color: AppColors.stroke),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: SafeArea(
                      top: false,
                      child: Builder(builder: (context) {
                        // 横屏手机等矮屏（高度<500）时面板几乎占满全高，避免太短无法操作
                        final screenH = MediaQuery.of(context).size.height;
                        return SizedBox(
                          key: _panelKey,
                          height: screenH * (screenH < 500 ? 0.95 : 0.7),
                          // 焦点遍历圈定在设置面板内（按控件树顺序上下走）：
                          // 否则方向键会穿到播放页底部面板的按钮上
                          child: FocusTraversalGroup(
                            policy: WidgetOrderTraversalPolicy(),
                            child: Focus(
                              focusNode: _panelFocusNode,
                              onKeyEvent: _onPanelKeyEvent,
                              child: Column(
                                children: [
                                  // 顶部拖拽条 + 标题
                                  Container(
                                    padding: const EdgeInsets.only(
                                        top: 10, bottom: 8),
                                    child: Column(
                                      children: [
                                        Container(
                                          width: 40,
                                          height: 4,
                                          decoration: BoxDecoration(
                                            color: Colors.white30,
                                            borderRadius:
                                                BorderRadius.circular(2),
                                          ),
                                        ),
                                        const SizedBox(height: 10),
                                        Row(
                                          children: [
                                            const SizedBox(width: 16),
                                            const Text(
                                              '设置',
                                              style: TextStyle(
                                                color: Colors.white,
                                                fontSize: 18,
                                                fontWeight: FontWeight.bold,
                                              ),
                                            ),
                                            const Spacer(),
                                            // 关闭按钮只给鼠标用（遥控器用 Esc 关闭），
                                            // 不参与焦点遍历，保证内容区往上走落到页签栏
                                            ExcludeFocus(
                                              child: IconButton(
                                                icon: const Icon(Icons.close,
                                                    color: Colors.white70),
                                                onPressed: widget.onClose,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                  const Divider(
                                      color: AppColors.divider, height: 1),
                                  // 双栏设置中心（方案 4.1）：宽屏 = 左栏分类 + 右栏内容；
                                  // 手机窄屏 = 左栏折成顶部横滑胶囊，其余不变
                                  Expanded(
                                    child:
                                        LayoutBuilder(builder: (context, box) {
                                      final narrow = box.maxWidth < 620;
                                      final nav = _SettingsNav(
                                        index: _tabController.index,
                                        axis: narrow
                                            ? Axis.horizontal
                                            : Axis.vertical,
                                        focusNode: _navFocus,
                                        onChanged: (i) {
                                          if (i == _tabController.index) return;
                                          _tabController.index = i;
                                        },
                                        onEnterContent: _focusFirstContent,
                                      );
                                      final content =
                                          _tabPage(_tabController.index);
                                      if (narrow) {
                                        return Column(
                                          children: [
                                            nav,
                                            const Divider(
                                                color: AppColors.divider,
                                                height: 1),
                                            Expanded(child: content),
                                          ],
                                        );
                                      }
                                      return Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          nav,
                                          const VerticalDivider(
                                              width: 1,
                                              color: AppColors.divider),
                                          Expanded(child: content),
                                        ],
                                      );
                                    }),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      }),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
          ),
        ),
      ),
    );
  }
}

/// 设置中心左侧分类栏。
///
/// 宽屏竖排在左（图标 + 文字，选中项高亮胶囊），手机窄屏折成顶部
/// 横滑胶囊。整栏只占一个焦点停靠点：上下（窄屏左右）改分类，
/// 反方向键进入内容区——比让 5 个分类各自参与焦点遍历更好预测，
/// 内容区上下移动也不会被分类项打断。
class _SettingsNav extends StatelessWidget {
  const _SettingsNav({
    required this.index,
    required this.axis,
    required this.focusNode,
    required this.onChanged,
    required this.onEnterContent,
  });

  final int index;
  final Axis axis;
  final FocusNode focusNode;
  final ValueChanged<int> onChanged;
  final VoidCallback onEnterContent;

  static const List<(IconData, String)> _items = [
    (Icons.playlist_play, '直播源'),
    (Icons.podcasts, '在线电台'),
    (Icons.calendar_view_week, 'EPG'),
    (Icons.tune, '播放器'),
    (Icons.settings_suggest, '系统'),
    (Icons.help_outline, '说明'),
  ];

  bool get _vertical => axis == Axis.vertical;

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final k = event.logicalKey;
    final prev =
        _vertical ? LogicalKeyboardKey.arrowUp : LogicalKeyboardKey.arrowLeft;
    final next = _vertical
        ? LogicalKeyboardKey.arrowDown
        : LogicalKeyboardKey.arrowRight;
    final enter = _vertical
        ? LogicalKeyboardKey.arrowRight
        : LogicalKeyboardKey.arrowDown;

    // 上下（窄屏为左右）在分类间循环：最后一个再往下回第一个，
    // 第一个再往上回最后一个
    if (k == prev) {
      onChanged((index - 1 + _items.length) % _items.length);
      return KeyEventResult.handled;
    }
    // 宽屏左栏在最左侧：向左没有去处，吞掉，避免焦点穿出设置面板
    if (_vertical && k == LogicalKeyboardKey.arrowLeft) {
      return KeyEventResult.handled;
    }
    if (k == next) {
      onChanged((index + 1) % _items.length);
      return KeyEventResult.handled;
    }
    if (k == enter ||
        k == LogicalKeyboardKey.enter ||
        k == LogicalKeyboardKey.select ||
        k == LogicalKeyboardKey.gameButtonA ||
        k == LogicalKeyboardKey.space) {
      onEnterContent();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final list = _vertical
        ? ListView.builder(
            padding: const EdgeInsets.fromLTRB(10, 12, 10, 12),
            itemCount: _items.length,
            itemBuilder: (context, i) => _item(i, vertical: true),
          )
        : SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                for (int i = 0; i < _items.length; i++) ...[
                  if (i > 0) const SizedBox(width: 8),
                  _item(i, vertical: false),
                ],
              ],
            ),
          );

    return Focus(
      focusNode: focusNode,
      onKeyEvent: _onKey,
      child: ListenableBuilder(
        listenable: focusNode,
        builder: (context, child) => Container(
          width: _vertical ? 156 : null,
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.18),
            // 焦点在分类栏时给外框：遥控器用户能看清焦点上来了，
            // 此时用上下（或窄屏左右）切分类
            border: focusNode.hasFocus
                ? Border.all(color: Colors.white70, width: 1)
                : null,
          ),
          child: child,
        ),
        child: list,
      ),
    );
  }

  Widget _item(int i, {required bool vertical}) {
    final selected = i == index;
    final (icon, label) = _items[i];
    return Padding(
      padding: EdgeInsets.only(bottom: vertical ? 4 : 0),
      child: Material(
        color: selected
            ? AppColors.accent.withValues(alpha: 0.18)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        // 分类项不参与焦点遍历：整栏只有外层 _navFocus 一个停靠点，
        // 上下键不会在分类项之间落焦点框（否则会出现「分类高亮 +
        // 焦点框」两套视觉同时跳）。鼠标点击不受影响
        child: ExcludeFocus(
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => onChanged(i),
            child: Container(
              padding: EdgeInsets.symmetric(
                horizontal: vertical ? 12 : 14,
                vertical: vertical ? 11 : 8,
              ),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: selected ? AppColors.accent : Colors.transparent,
                  width: 1,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    icon,
                    size: 18,
                    color: selected ? AppColors.accent : Colors.white54,
                  ),
                  if (vertical)
                    const SizedBox(width: 10)
                  else
                    const SizedBox(width: 6),
                  Text(
                    label,
                    style: TextStyle(
                      color: selected ? Colors.white : Colors.white60,
                      fontSize: vertical ? 14 : 13,
                      fontWeight:
                          selected ? FontWeight.w600 : FontWeight.normal,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ==================== 播放列表管理标签页 ====================

/// 「网络地址 / 本地文件」两段开关（遥控器版）。
///
/// 不用 SegmentedButton：它内部把每个段都建成焦点节点，遥控器要按
/// 好几下才落得进去，而且左右是「移焦点」不是「改选中」，用户按完
/// 不知道到底选了哪个（对号跟着焦点还是跟着选中也说不清）。
///
/// 这里整排只占**一个**焦点停靠点：
/// - 左右 = 直接切换选中（选中态和对号永远一致，不再飘）
/// - OK = 确认并把焦点送到「列表名称」
/// - 上下 = 交给设置面板统一走位（本组件不拦）
class _TypeSwitch extends StatefulWidget {
  const _TypeSwitch({
    required this.value,
    required this.onChanged,
    required this.onConfirm,
  });

  final PlaylistSourceType value;
  final ValueChanged<PlaylistSourceType> onChanged;
  final VoidCallback onConfirm;

  @override
  State<_TypeSwitch> createState() => _TypeSwitchState();
}

class _TypeSwitchState extends State<_TypeSwitch> {
  final FocusNode _node = FocusNode(debugLabel: 'playlistTypeSwitch');

  static const _items = [
    (PlaylistSourceType.url, '网络地址', Icons.cloud_outlined),
    (PlaylistSourceType.local, '本地文件', Icons.folder_outlined),
  ];

  @override
  void initState() {
    super.initState();
    // 焦点进出要重画外框
    _node.addListener(() {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _node.dispose();
    super.dispose();
  }

  int get _index => _items.indexWhere((e) => e.$1 == widget.value);

  void _move(int d) {
    final n = _items.length;
    final i = ((_index < 0 ? 0 : _index) + d) % n;
    widget.onChanged(_items[(i + n) % n].$1);
    _node.requestFocus();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final k = event.logicalKey;
    if (k == LogicalKeyboardKey.arrowLeft) {
      // 已经在第一项（网络地址）上：左键交还给设置面板 → 回左栏分类，
      // 与"任何列表往左都回分类栏"一致
      if (_index <= 0) return KeyEventResult.ignored;
      _move(-1);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowRight) {
      _move(1);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.select ||
        k == LogicalKeyboardKey.enter ||
        k == LogicalKeyboardKey.numpadEnter ||
        k == LogicalKeyboardKey.gameButtonA ||
        k == LogicalKeyboardKey.space) {
      widget.onConfirm();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final focused = _node.hasFocus;
    return Focus(
      focusNode: _node,
      onKeyEvent: _onKey,
      child: Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.03),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: focused ? Colors.white : AppColors.stroke,
            width: focused ? 1.6 : 1,
          ),
        ),
        child: Row(
          children: [
            for (final (value, label, icon) in _items)
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    widget.onChanged(value);
                    _node.requestFocus();
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(vertical: 9),
                    decoration: BoxDecoration(
                      color: value == widget.value
                          ? AppColors.accent.withValues(alpha: 0.20)
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          icon,
                          size: 16,
                          color: value == widget.value
                              ? AppColors.accent
                              : AppColors.textSecondary,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          label,
                          style: TextStyle(
                            color: value == widget.value
                                ? Colors.white
                                : AppColors.textSecondary,
                            fontSize: 13,
                            fontWeight: value == widget.value
                                ? FontWeight.w600
                                : FontWeight.normal,
                          ),
                        ),
                        // 对号只跟选中走，不跟焦点走
                        if (value == widget.value) ...[
                          const SizedBox(width: 4),
                          const Icon(Icons.check,
                              size: 14, color: AppColors.accent),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _PlaylistTab extends StatefulWidget {
  @override
  State<_PlaylistTab> createState() => _PlaylistTabState();
}

class _PlaylistTabState extends State<_PlaylistTab> {
  final _nameController = TextEditingController();
  final _urlController = TextEditingController();
  final _groupFilterController = TextEditingController();
  PlaylistSourceType _type = PlaylistSourceType.url;
  bool _isLoading = false;

  /// 类型开关按 OK 后把焦点送到名称框（用户定的顺序）
  final FocusNode _nameFocus = FocusNode(debugLabel: 'playlistName');

  /// 底栏「立即检查更新」按钮：最后一行源按右直接落过去
  final FocusNode _updateCtaFocus = FocusNode(debugLabel: 'builtinUpdateCta');

  @override
  void dispose() {
    _nameFocus.dispose();
    _updateCtaFocus.dispose();
    _nameController.dispose();
    _urlController.dispose();
    _groupFilterController.dispose();
    _urlController.dispose();
    super.dispose();
  }

  Future<void> _pickLocalFile() async {
    // file_picker 12+ 新 API：FilePicker.pickFile 直接返回 PlatformFile?
    // 放开所有文件类型：直播源后缀五花八门（.m3u/.m3u8/.txt/.nzk/
    // .conf/.list/.php 甚至无后缀），加载时按内容自动识别格式
    final file = await _pickLocalFileWithTopmostFix();
    if (file?.path != null) {
      setState(() {
        _urlController.text = file!.path!;
        _type = PlaylistSourceType.local;
      });
    }
  }

  Future<void> _addPlaylist() async {
    final name = _nameController.text.trim();
    final url = _urlController.text.trim();
    if (name.isEmpty || url.isEmpty) {
      OsdBus.show('请填写名称和地址', icon: Icons.warning_amber_rounded);
      return;
    }
    setState(() => _isLoading = true);
    // 格式存 unknown：加载时按文件/响应【内容】嗅探，后缀不可靠
    // （.php 可能是 M3U 也可能是 TVBox TXT，.nzk 实际是 TXT）
    const format = PlaylistFormat.unknown;
    final source = PlaylistSource(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      name: name,
      url: url,
      type: _type,
      format: format,
      addedAt: DateTime.now(),
      groupFilter: _groupFilterController.text.trim(),
    );
    await context.read<PlayerController>().addPlaylist(source);
    _nameController.clear();
    _urlController.clear();
    _groupFilterController.clear();
    setState(() => _isLoading = false);
  }

  /// 编辑已有播放列表（名称/地址/类型）。
  /// 遥控器导航走 RemoteEditDialog（上下换行/左右换项/OK 激活/返回只关本层）
  Future<void> _editPlaylist(PlaylistSource source) async {
    final nameCtl = TextEditingController(text: source.name);
    final urlCtl = TextEditingController(text: source.url);
    final filterCtl = TextEditingController(text: source.groupFilter);
    var type = source.type;
    if (!mounted) return;
    final result = await showChildDialog<PlaylistSource>(
      context: context,
      builder: (ctx) => RemoteEditDialog(
        title: '编辑播放列表',
        segments: const ['网络地址', '本地文件'],
        initialSeg: type == PlaylistSourceType.local ? 1 : 0,
        onSegChanged: (i) =>
            type = i == 1 ? PlaylistSourceType.local : PlaylistSourceType.url,
        fields: (seg) => [
          EditFieldSpec(controller: nameCtl, hint: '列表名称'),
          EditFieldSpec(
            controller: urlCtl,
            hint: seg == PlaylistSourceType.local.index ? '本地文件路径' : '直播源地址',
            suffix: seg == PlaylistSourceType.local.index
                ? () => IconButton(
                      icon: const Icon(Icons.folder_open,
                          color: Colors.blueAccent),
                      onPressed: () async {
                        final f = await _pickLocalFileWithTopmostFix();
                        if (f?.path != null) urlCtl.text = f!.path!;
                      },
                    )
                : null,
          ),
          EditFieldSpec(controller: filterCtl, hint: '分组过滤（可选）：只导入命中的分组，逗号分隔'),
        ],
        actions: [
          (
            '取消',
            () => Navigator.pop(ctx),
          ),
          (
            '保存',
            () {
              final name = nameCtl.text.trim();
              final url = urlCtl.text.trim();
              if (name.isEmpty || url.isEmpty) return;
              Navigator.pop(
                ctx,
                source.copyWith(
                  name: name,
                  url: url,
                  type: type,
                  groupFilter: filterCtl.text.trim(),
                ),
              );
            },
          ),
        ],
      ),
    );
    if (result != null && mounted) {
      await context.read<PlayerController>().editPlaylist(result);
    }
  }

  /// 复制播放列表地址到剪贴板
  Future<void> _copyPlaylist(PlaylistSource p) async {
    await Clipboard.setData(ClipboardData(text: p.url));
    if (!mounted) return;
    OsdBus.show('地址已复制', icon: Icons.copy);
  }

  /// 源诊断：把服务器响应摊开看（UA 分流 / 跳转 / 解析结果）
  Future<void> _diagnoseSource(PlaylistSource p) async {
    if (!mounted) return;
    final controller = context.read<PlayerController>();
    showChildDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF15171C),
        title: const Text('源诊断', style: TextStyle(color: Colors.white)),
        content: SizedBox(
          width: 520,
          height: 320,
          child: FutureBuilder<List<String>>(
            future: controller.sourceManager
                .diagnoseSource(p.url)
                .timeout(const Duration(seconds: 70)),
            builder: (ctx, snap) {
              if (snap.connectionState != ConnectionState.done) {
                return const Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      CircularProgressIndicator(strokeWidth: 2),
                      SizedBox(height: 14),
                      Text('正在用三种客户端标识逐个探测…',
                          style: TextStyle(color: Colors.white70)),
                    ],
                  ),
                );
              }
              if (snap.hasError) {
                return Text('诊断失败：${snap.error}',
                    style: const TextStyle(color: Colors.redAccent));
              }
              final lines = snap.data ?? const <String>[];
              return SingleChildScrollView(
                child: SelectableText(
                  lines.join('\n'),
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 12.5,
                    height: 1.6,
                    fontFamily: 'monospace',
                  ),
                ),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<PlayerController>(
      builder: (context, controller, _) {
        // 电台源（内置精选 / 我的电台）整页迁到「在线电台」页签，
        // 这里只管电视直播源——加源、选源、编辑、刷新、删除
        final playlists = controller.sourceManager.playlists;
        final tvPlaylists = playlists
            .where((p) => !_PlaylistTabState.isRadioPlaylist(p))
            .toList();
        // 整页 ListView：表单+列表一起滚动，横屏矮屏也不会溢出
        return ListView(
          padding: const EdgeInsets.only(bottom: 12),
          children: [
            // 添加表单
            Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: _TypeSwitch(
                          value: _type,
                          onChanged: (t) => setState(() => _type = t),
                          // OK 确认后直接把焦点送到「列表名称」：
                          // 用户定义的顺序是 类型 → 名称 → 地址 → 分组 → 添加
                          onConfirm: () => _nameFocus.requestFocus(),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  _ImeSafeTextField(
                    controller: _nameController,
                    focusNode: _nameFocus,
                    style: const TextStyle(color: Colors.white),
                    decoration: _inputDecoration('列表名称（如：我的电视）'),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: _ImeSafeTextField(
                          controller: _urlController,
                          style: const TextStyle(color: Colors.white),
                          decoration: _inputDecoration(
                              _type == PlaylistSourceType.url
                                  ? '直播源地址（M3U / TVBox TXT / PHP 等，自动识别）'
                                  : '本地文件路径（任意类型，自动识别）',
                              _urlController),
                        ),
                      ),
                      if (_type == PlaylistSourceType.local)
                        IconButton(
                          icon: const Icon(Icons.folder_open,
                              color: Colors.blueAccent),
                          onPressed: _pickLocalFile,
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  _ImeSafeTextField(
                    controller: _groupFilterController,
                    style: const TextStyle(color: Colors.white),
                    decoration:
                        _inputDecoration('分组过滤（可选）：只导入命中的分组，逗号分隔，如 央视,卫视'),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton.icon(
                      onPressed: _isLoading ? null : _addPlaylist,
                      icon: const Icon(Icons.add),
                      label: Text(_isLoading ? '添加中...' : '添加播放列表'),
                    ),
                  ),
                ],
              ),
            ),
            const Divider(color: Colors.white12),
            // 播放列表（仅电视直播源；电台源在「在线电台」页签）
            if (tvPlaylists.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 40),
                child: Center(
                  child: Text('暂无直播源，请添加',
                      style: TextStyle(color: Colors.white54)),
                ),
              )
            else
              ...List.generate(tvPlaylists.length, (index) {
                final p = tvPlaylists[index];
                final isCurrent =
                    controller.sourceManager.currentPlaylistId == p.id;
                return _SourceRow(
                  // 内置源在标题上带「内置」后缀，副标题说明内容范围，
                  // 让用户一眼看出这不是自己加的、删了还能恢复
                  title: p.isBuiltin && !p.name.contains('内置')
                      ? '${p.name} · 内置'
                      : p.name,
                  subtitle: p.url,
                  icon: p.type == PlaylistSourceType.url
                      ? Icons.cloud
                      : Icons.folder,
                  isCurrent: isCurrent,
                  // 行上按 OK = 选定该播放列表；左右键进入行尾按钮
                  onSelect:
                      isCurrent ? null : () => controller.selectPlaylist(p.id),
                  // 最后一行按右直接落到「立即检查更新」
                  onRightEdge: index == tvPlaylists.length - 1
                      ? () => _updateCtaFocus.requestFocus()
                      : null,
                  actions: [
                    // 内置源地址不是可编辑的字符串、也无需诊断：右键只留
                    // 「刷新 / 删除」两项（用户实测要求就是这个顺序）
                    if (!p.isBuiltin &&
                        p.type != PlaylistSourceType.radioLibrary)
                      _RowAction(Icons.edit, Colors.lightBlueAccent, '编辑',
                          () => _editPlaylist(p)),
                    if (!p.isBuiltin &&
                        p.type != PlaylistSourceType.radioLibrary)
                      _RowAction(Icons.copy, Colors.white60, '复制名称和地址',
                          () => _copyPlaylist(p)),
                    if (p.type == PlaylistSourceType.url && !p.isBuiltin)
                      _RowAction(Icons.network_check, Colors.tealAccent, '诊断地址',
                          () => _diagnoseSource(p)),
                    _RowAction(Icons.refresh, Colors.amber, '刷新',
                        () => controller.refreshChannels()),
                    // 内置源删不掉（删了也会被自动补回），不给删除按钮：
                    // 摆在那只会让用户以为能删（2026-11-14 用户点名）
                    if (!p.isBuiltin)
                      _RowAction(Icons.delete, Colors.redAccent, '删除',
                          () => controller.removePlaylist(p.id)),
                  ],
                );
              }),
            const Divider(height: 24, color: Colors.white12),
            _BuiltinUpdateSection(_BuiltinUpdateSection.cctv,
                ctaFocusNode: _updateCtaFocus),
          ],
        );
      },
    );
  }

  /// 电台类播放列表：内置精选 + 我的电台（RadioLibrary）
  static bool isRadioPlaylist(PlaylistSource p) =>
      p.id == PlaylistSource.builtinRadioId ||
      p.id == PlaylistSource.radioLibraryId;
}

/// 在线电台页签：内置精选 / 我的电台 管理 + Radio Browser 搜索入口。
/// 从「节目源」里拆出来——直播源与电台是两套心智，混在一页互相干扰
class _RadioSourcesTab extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    /// 管理区块统一收进折叠条：收起时不构建内容
    Widget _manageSection(
        {required IconData icon,
        required String title,
        required Widget child}) {
      return Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          leading: Icon(icon, size: 18, color: Colors.white54),
          title: Text(title,
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.bold)),
          iconColor: Colors.white54,
          collapsedIconColor: Colors.white54,
          tilePadding: const EdgeInsets.symmetric(horizontal: 12),
          childrenPadding: const EdgeInsets.only(bottom: 8),
          children: [child],
        ),
      );
    }

    return Consumer<PlayerController>(
      builder: (context, controller, _) {
        final playlists = controller.sourceManager.playlists;
        final radioPlaylists =
            playlists.where(_PlaylistTabState.isRadioPlaylist).toList();
        return ListView(
          padding: const EdgeInsets.only(bottom: 12),
          children: [
            // 搜索入口：搜到哪台就加到「我的电台」（方案 12.2 第 3 条）
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
              child: Row(
                children: [
                  const Icon(Icons.podcasts, size: 18, color: Colors.white54),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      '内置精选不可删（可整源移除）· 搜到的台进「我的电台」可随时删',
                      style: TextStyle(color: Colors.white54, fontSize: 12.5),
                    ),
                  ),
                  OutlinedButton.icon(
                    // 走本文件的包装：弹窗打开期间设置卡片先让开，
                    // 屏幕上只留一张卡片（以前两张叠着，底下透出来很乱）
                    onPressed: () => showChildDialog<void>(
                      context: context,
                      barrierColor: AppColors.scrim,
                      builder: (_) => const RadioSearchDialog(),
                    ),
                    icon: const Icon(Icons.travel_explore, size: 18),
                    label: const Text('在线电台'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      side: const BorderSide(color: AppColors.stroke),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 10),
                    ),
                  ),
                ],
              ),
            ),
            const Divider(color: Colors.white12),
            if (radioPlaylists.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 40),
                child: Center(
                  child: Text('暂无电台源，可用右上角「在线电台」搜索添加',
                      style: TextStyle(color: Colors.white54)),
                ),
              )
            else
              ...List.generate(radioPlaylists.length, (index) {
                final p = radioPlaylists[index];
                final isLibrary = p.id == PlaylistSource.radioLibraryId;
                return _SourceRow(
                  title: p.isBuiltin ? '${p.name} · 内置' : p.name,
                  subtitle: p.isBuiltin
                      ? '出厂自带 · 电视伴音 / 央广 / 省市台 / 音乐 / 故事 · '
                          '单台不可删，只能整源移除（之后可恢复）'
                      : '在线目录加入的电台 · 共 ${RadioLibrary.count} 个 · '
                          '单个移除/清空都在「在线电台」搜索页里',
                  icon: p.isBuiltin ? Icons.radio : Icons.podcasts,
                  // 电台源不参与「当前源」选择：内置精选随包自带不用选，
                  // 我的电台是自动并进电台目录的。以前这里能选，一选就把
                  // 电视直播源顶掉（电视那栏变空），两个域必须分开
                  isCurrent: false,
                  onSelect: () => OsdBus.show(
                    '电台源随包内置，无需选择（左侧「电台」标签直接可听）',
                    icon: Icons.radio,
                  ),
                  actions: [
                    // 刷新增只刷电台目录：电视清单不受影响
                    _RowAction(Icons.refresh, Colors.amber, '刷新电台目录',
                        () => controller.reloadRadioCatalog()),
                    // 内置精选不给「整源移除」：删掉还会留一条恢复入口，
                    // 多出来的只是误操作（用户要求内置的不显示删除）
                    if (!p.isBuiltin)
                      _RowAction(
                          Icons.delete,
                          Colors.redAccent,
                          isLibrary ? '清空我的电台' : '整源移除',
                          () => controller.removePlaylist(p.id)),
                  ],
                );
              }),
            // 内置电台被删过：给一条恢复入口（删了不是永久丢）
            if (controller.builtinRadioRemoved)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: _SourceRow(
                  title: '恢复内置电台精选',
                  subtitle: '重新加入出厂自带的电台源（60 个台）',
                  icon: Icons.restore,
                  isCurrent: false,
                  onSelect: () => controller.restoreBuiltinRadio(),
                  actions: const [],
                ),
              ),
            const Divider(height: 24, color: Colors.white12),
            // 内置电台清单更新区：与直播源页的「内置央视频道」同款
            _BuiltinUpdateSection(_BuiltinUpdateSection.radio),
            // ===== 方案 12.3 第一档：场景收藏 / 电台别名 / 录音库 =====
            // 默认收起：展开才构建列表，切到本页签首屏只画三行标题——
            // 以前这三块常驻展开，几十行控件 + 文件 stat 全量构建，
            // 是「切页签卡一两秒」的大头
            _manageSection(
                icon: Icons.star,
                title: '收藏场景管理',
                child: _SceneManageSection()),
            _manageSection(
                icon: Icons.label_outline,
                title: '电台别名',
                child: _AliasSection()),
            _manageSection(
                icon: Icons.graphic_eq,
                title: '录音库',
                child: _RecordingsSection()),
          ],
        );
      },
    );
  }
}

// ==================== 场景收藏管理（方案 12.3） ====================

/// 收藏从单列表升级为多场景分组：列表抽屉里每个场景一列，
/// 进入某场景后收藏动作就落到该场景。这里管场景的增删改名。
class _SceneManageSection extends StatefulWidget {
  const _SceneManageSection();

  @override
  State<_SceneManageSection> createState() => _SceneManageSectionState();
}

class _SceneManageSectionState extends State<_SceneManageSection> {
  InputDecoration _deco(String hint) => InputDecoration(
        isDense: true,
        hintText: hint,
        hintStyle: const TextStyle(color: Colors.white24, fontSize: 13),
        filled: true,
        fillColor: Colors.white.withValues(alpha: 0.05),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: Colors.white12),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: Colors.white12),
        ),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      );

  Future<void> _newScene() async {
    final ctl = TextEditingController();
    final name = await showChildDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新建收藏场景'),
        content: _ImeSafeTextField(
          controller: ctl,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: _deco('场景名，如：新闻 / 音乐 / 戏曲'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, ctl.text.trim()),
              child: const Text('创建')),
        ],
      ),
    );
    if (name == null || name.isEmpty || !mounted) return;
    await context.read<PlayerController>().createScene(name);
    OsdBus.show('已创建场景〈$name〉，到列表抽屉进入它再收藏', icon: Icons.star);
  }

  Future<void> _renameScene(String oldName) async {
    final ctl = TextEditingController(text: oldName);
    final name = await showChildDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('重命名场景：$oldName'),
        content: _ImeSafeTextField(
          controller: ctl,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: _deco('新场景名'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, ctl.text.trim()),
              child: const Text('保存')),
        ],
      ),
    );
    if (name == null || name.isEmpty || name == oldName || !mounted) return;
    await context.read<PlayerController>().renameScene(oldName, name);
  }

  Future<void> _deleteScene(String name) async {
    final ok = await showChildDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除场景〈$name〉？'),
        content: const Text('组内收藏会一并清除，频道本身不受影响。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child:
                  const Text('删除', style: TextStyle(color: Colors.redAccent))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await context.read<PlayerController>().deleteScene(name);
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<PlayerController>(builder: (context, controller, _) {
      final scenes = controller.sceneNames;
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 16, 12, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.collections_bookmark,
                    size: 18, color: Colors.white54),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text('场景收藏',
                      style: TextStyle(
                          color: Colors.white,
                          fontSize: 14,
                          fontWeight: FontWeight.bold)),
                ),
                OutlinedButton.icon(
                  onPressed: _newScene,
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('新建场景'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: AppColors.stroke),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            const Text(
              '列表抽屉里每个场景是一列；进入某场景后，收藏（星标/长按 OK）就落到该场景',
              style: TextStyle(color: Colors.white38, fontSize: 12),
            ),
            const SizedBox(height: 8),
            for (final scene in scenes)
              Container(
                margin: const EdgeInsets.only(bottom: 6),
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: scene == controller.activeSceneName
                      ? Colors.amber.withValues(alpha: 0.10)
                      : Colors.white.withValues(alpha: 0.04),
                  borderRadius: BorderRadius.circular(8),
                  border: scene == controller.activeSceneName
                      ? Border.all(color: Colors.amber.withValues(alpha: 0.45))
                      : null,
                ),
                child: Row(
                  children: [
                    Icon(
                      scene == controller.activeSceneName
                          ? Icons.star
                          : Icons.star_outline,
                      size: 15,
                      color: Colors.amber,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: scene == controller.activeSceneName
                            ? null
                            : () {
                                controller.setActiveScene(scene);
                                OsdBus.show('收藏落点已切到〈$scene〉',
                                    icon: Icons.star);
                                setState(() {});
                              },
                        child: Text(
                          '$scene · ${SceneFavorites.countIn(scene)} 个'
                          '${scene == controller.activeSceneName ? ' · 收藏落点' : ''}',
                          style: const TextStyle(
                              color: Color(0xDDFFFFFF), fontSize: 13),
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: '重命名',
                      icon: const Icon(Icons.edit_outlined,
                          size: 17, color: Colors.white54),
                      onPressed: () => _renameScene(scene),
                    ),
                    // 至少保留一个场景
                    if (scenes.length > 1)
                      IconButton(
                        tooltip: '删除场景',
                        icon: const Icon(Icons.delete_outline,
                            size: 17, color: Colors.redAccent),
                        onPressed: () => _deleteScene(scene),
                      ),
                  ],
                ),
              ),
          ],
        ),
      );
    });
  }
}

// ==================== 电台别名（方案 12.3） ====================

/// 个性化显示名：只改显示不动数据，列表/播放页/面板/通知栏统一生效。
class _AliasSection extends StatefulWidget {
  const _AliasSection();

  @override
  State<_AliasSection> createState() => _AliasSectionState();
}

class _AliasSectionState extends State<_AliasSection> {
  final _searchController = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  InputDecoration _deco(String hint) => InputDecoration(
        isDense: true,
        hintText: hint,
        hintStyle: const TextStyle(color: Colors.white24, fontSize: 13),
        filled: true,
        fillColor: Colors.white.withValues(alpha: 0.05),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: Colors.white12),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: Colors.white12),
        ),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      );

  Future<void> _editAlias(Channel ch) async {
    final controller = context.read<PlayerController>();
    final ctl = TextEditingController(text: ChannelAlias.aliasOf(ch.id) ?? '');
    final alias = await showChildDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('别名：${ch.name}'),
        content: _ImeSafeTextField(
          controller: ctl,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: _deco('显示名（清空 = 恢复原名）'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, ctl.text.trim()),
              child: const Text('保存')),
        ],
      ),
    );
    if (alias == null || !mounted) return;
    await controller.setChannelAlias(ch.id, alias);
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<PlayerController>(builder: (context, controller, _) {
      // 电台域全量频道：内置精选 + 我的电台 + 当前源里的电台
      final channels = <Channel>[];
      final seen = <String>{};
      for (final cat in controller.radioCategories) {
        for (final ch in cat.channels) {
          if (seen.add(ch.id)) channels.add(ch);
        }
      }
      channels.sort((a, b) => a.name.compareTo(b.name));
      final q = _query.trim().toLowerCase();
      final filtered = q.isEmpty
          ? channels
          : channels
              .where((ch) =>
                  ch.name.toLowerCase().contains(q) ||
                  (ChannelAlias.aliasOf(ch.id) ?? '').toLowerCase().contains(q))
              .toList();
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 16, 12, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.label_outline, size: 18, color: Colors.white54),
                SizedBox(width: 8),
                Expanded(
                  child: Text('电台别名',
                      style: TextStyle(
                          color: Colors.white,
                          fontSize: 14,
                          fontWeight: FontWeight.bold)),
                ),
              ],
            ),
            const SizedBox(height: 4),
            const Text(
              '给台起自己的名字，只改显示，随时恢复',
              style: TextStyle(color: Colors.white38, fontSize: 12),
            ),
            const SizedBox(height: 8),
            _ImeSafeTextField(
              controller: _searchController,
              onChanged: (v) => setState(() => _query = v),
              style: const TextStyle(color: Colors.white, fontSize: 13),
              decoration: _deco('搜索台名 / 别名'),
            ),
            const SizedBox(height: 6),
            ...filtered.take(50).map((ch) {
              final alias = ChannelAlias.aliasOf(ch.id);
              return Container(
                margin: const EdgeInsets.only(bottom: 6),
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.04),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            alias == null ? ch.name : '$alias（原：${ch.name}）',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: alias == null
                                  ? const Color(0xDDFFFFFF)
                                  : Colors.amberAccent,
                              fontSize: 13,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: alias == null ? '设置别名' : '修改别名',
                      icon: Icon(Icons.edit_outlined,
                          size: 17,
                          color: alias == null
                              ? Colors.white54
                              : Colors.amberAccent),
                      onPressed: () => _editAlias(ch),
                    ),
                  ],
                ),
              );
            }),
            if (filtered.length > 50)
              const Padding(
                padding: EdgeInsets.only(top: 4),
                child: Text('只显示前 50 个，输入关键字缩小范围',
                    style: TextStyle(color: Colors.white24, fontSize: 12)),
              ),
          ],
        ),
      );
    });
  }
}

// ==================== 录音库（方案 12.3） ====================

/// 边听边录的录音管理：列出/播放/删除录音文件。
class _RecordingsSection extends StatefulWidget {
  const _RecordingsSection();

  @override
  State<_RecordingsSection> createState() => _RecordingsSectionState();
}

class _RecordingsSectionState extends State<_RecordingsSection> {
  List<File> _files = const [];

  /// 当前保存目录（录音/录制共用，显示实际落盘位置）
  String _dir = '';

  /// 文件元数据缓存：一次批量 stat。以前每个文件挂一个 FutureBuilder，
  /// 每次面板重建（拨开关/切页签/播放状态变化）都重发一轮 stat IO，
  /// 录多了之后就是「切到这页签卡一两秒」的主因之一
  final Map<String, FileStat?> _statCache = {};

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    final dir = await RadioRecorder.saveDir();
    final files = await RadioRecorder.list();
    for (final f in files) {
      if (_statCache.containsKey(f.path)) continue;
      try {
        _statCache[f.path] = await f.stat();
      } catch (_) {
        _statCache[f.path] = null;
      }
    }
    // 只留现存文件的缓存
    _statCache.removeWhere((k, _) => files.every((f) => f.path != k));
    if (mounted) {
      setState(() {
        _files = files;
        _dir = dir;
      });
    }
  }

  /// 能否选目录：仅桌面端（安卓固定用应用文档目录，且无系统目录选择器）
  bool get _canPickDir =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS);

  /// 选保存目录。Windows 主窗口默认置顶，系统目录对话框会被压住，
  /// 所以与选文件同款：先临时取消置顶，选完恢复
  Future<void> _pickDir() async {
    bool wasTopmost = false;
    try {
      wasTopmost = await windowManager.isAlwaysOnTop();
      if (wasTopmost) {
        await windowManager.setAlwaysOnTop(false);
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
    } catch (_) {
      wasTopmost = false;
    }
    try {
      final dir = await FilePicker.getDirectoryPath(dialogTitle: '选择录音/录制保存目录');
      if (dir == null || dir.trim().isEmpty || !mounted) return;
      final c = context.read<PlayerController>();
      c.updateSettings(c.settings.copyWith(recordSaveDir: dir.trim()));
      await _refresh();
      OsdBus.show('保存目录已改为：$dir', icon: Icons.folder);
    } finally {
      if (wasTopmost) {
        try {
          await windowManager.setAlwaysOnTop(true);
        } catch (_) {}
      }
    }
  }

  void _resetDir() {
    final c = context.read<PlayerController>();
    c.updateSettings(c.settings.copyWith(recordSaveDir: ''));
    unawaited(_refresh());
  }

  Future<void> _play(File f) async {
    final controller = context.read<PlayerController>();
    final name = f.path.split(Platform.pathSeparator).last;
    await controller.playChannel(Channel(
      id: 'recording:${f.path}',
      name: name,
      streamUrls: [f.path],
      categoryId: '::recordings::',
      channelType: ChannelType.radio,
    ));
    OsdBus.show('正在播放录音：$name', icon: Icons.graphic_eq);
  }

  Future<void> _delete(File f) async {
    final ok = await showChildDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除录音？'),
        content: Text(f.path.split(Platform.pathSeparator).last),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child:
                  const Text('删除', style: TextStyle(color: Colors.redAccent))),
        ],
      ),
    );
    if (ok != true) return;
    await RadioRecorder.delete(f.path);
    await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<PlayerController>(builder: (context, controller, _) {
      final recording = controller.isRadioRecording;
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 16, 12, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.graphic_eq, size: 18, color: Colors.white54),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text('录音库',
                      style: TextStyle(
                          color: Colors.white,
                          fontSize: 14,
                          fontWeight: FontWeight.bold)),
                ),
                if (!kIsWeb &&
                    (defaultTargetPlatform == TargetPlatform.windows ||
                        defaultTargetPlatform == TargetPlatform.linux ||
                        defaultTargetPlatform == TargetPlatform.macOS))
                  OutlinedButton.icon(
                    onPressed: () => RadioRecorder.openFolder(),
                    icon: const Icon(Icons.folder_open, size: 16),
                    label: const Text('打开文件夹'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      side: const BorderSide(color: AppColors.stroke),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            const Text(
              '播放电台时点底部面板「录音」即边听边录（原始流直存，不转码）',
              style: TextStyle(color: Colors.white38, fontSize: 12),
            ),
            const SizedBox(height: 6),
            // 实际保存目录：换过目录后要能看见落在哪，否则「我的录音呢」
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: 2),
                  child: Icon(Icons.folder_outlined,
                      size: 14, color: Colors.white38),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _dir.isEmpty ? '保存到：正在读取…' : '保存到：$_dir',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: Colors.white54, fontSize: 11.5, height: 1.4),
                  ),
                ),
                if (_canPickDir)
                  TextButton(
                    onPressed: _pickDir,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 30),
                    ),
                    child: const Text('选择目录',
                        style: TextStyle(fontSize: 12)),
                  ),
                if (_canPickDir && controller.settings.recordSaveDir.isNotEmpty)
                  TextButton(
                    onPressed: _resetDir,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 30),
                    ),
                    child: const Text('恢复默认',
                        style: TextStyle(fontSize: 12)),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            if (recording)
              Container(
                margin: const EdgeInsets.only(bottom: 6),
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: Colors.red.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                      color: Colors.redAccent.withValues(alpha: 0.4)),
                ),
                child: const Row(
                  children: [
                    Icon(Icons.fiber_manual_record,
                        size: 14, color: Colors.redAccent),
                    SizedBox(width: 8),
                    Text('正在录音…（底部面板可停止）',
                        style:
                            TextStyle(color: Color(0xDDFFFFFF), fontSize: 13)),
                  ],
                ),
              ),
            if (_files.isEmpty && !recording)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Text('还没有录音',
                    style: TextStyle(color: Colors.white24, fontSize: 12.5)),
              )
            else
              ..._files.map((f) {
                final name = f.path.split(Platform.pathSeparator).last;
                final snapData = _statCache[f.path];
                final size = snapData?.size ?? 0;
                final modified = snapData?.modified;
                final when = modified == null
                    ? ''
                    : '${modified.year}-${modified.month.toString().padLeft(2, '0')}-${modified.day.toString().padLeft(2, '0')} '
                        '${modified.hour.toString().padLeft(2, '0')}:${modified.minute.toString().padLeft(2, '0')}';
                return Container(
                  margin: const EdgeInsets.only(bottom: 6),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.04),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    color: Color(0xDDFFFFFF), fontSize: 13)),
                            Text(
                              '${RadioRecorder.humanSize(size)}  $when',
                              style: const TextStyle(
                                  color: Colors.white38, fontSize: 11.5),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: '播放',
                        icon: const Icon(Icons.play_circle_outline,
                            size: 19, color: Colors.blueAccent),
                        onPressed: () => _play(f),
                      ),
                      IconButton(
                        tooltip: '分享',
                        icon: const Icon(Icons.ios_share,
                            size: 17, color: Color(0xCCFFFFFF)),
                        onPressed: () => RecordingShare.share(f.path, name),
                      ),
                      IconButton(
                        tooltip: '删除',
                        icon: const Icon(Icons.delete_outline,
                            size: 17, color: Colors.redAccent),
                        onPressed: () => _delete(f),
                      ),
                    ],
                  ),
                );
              }),
          ],
        ),
      );
    });
  }
}

// ==================== EPG 管理标签页 ====================

class _EpgTab extends StatefulWidget {
  @override
  State<_EpgTab> createState() => _EpgTabState();
}

class _EpgTabState extends State<_EpgTab> {
  final _nameController = TextEditingController();
  final _urlController = TextEditingController();
  bool _isLoading = false;

  @override
  void dispose() {
    _nameController.dispose();
    _urlController.dispose();
    super.dispose();
  }

  Future<void> _addEpg() async {
    final name = _nameController.text.trim();
    final url = _urlController.text.trim();
    if (name.isEmpty || url.isEmpty) {
      OsdBus.show('请填写名称和地址', icon: Icons.warning_amber_rounded);
      return;
    }
    setState(() => _isLoading = true);
    final source = EpgSource(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      name: name,
      url: url,
      addedAt: DateTime.now(),
    );
    await context.read<PlayerController>().addEpg(source);
    _nameController.clear();
    _urlController.clear();
    setState(() => _isLoading = false);
  }

  /// 编辑已有 EPG 源（名称/地址）。
  /// 遥控器导航走 RemoteEditDialog（上下换行/OK 激活/返回只关本层）
  Future<void> _editEpg(EpgSource source) async {
    final nameCtl = TextEditingController(text: source.name);
    final urlCtl = TextEditingController(text: source.url);
    if (!mounted) return;
    final result = await showChildDialog<EpgSource>(
      context: context,
      builder: (ctx) => RemoteEditDialog(
        title: '编辑 EPG',
        fields: (seg) => [
          EditFieldSpec(controller: nameCtl, hint: 'EPG 名称'),
          EditFieldSpec(controller: urlCtl, hint: 'XMLTV EPG 地址 URL'),
        ],
        actions: [
          (
            '取消',
            () => Navigator.pop(ctx),
          ),
          (
            '保存',
            () {
              final name = nameCtl.text.trim();
              final url = urlCtl.text.trim();
              if (name.isEmpty || url.isEmpty) return;
              Navigator.pop(ctx, source.copyWith(name: name, url: url));
            },
          ),
        ],
      ),
    );
    if (result != null && mounted) {
      await context.read<PlayerController>().editEpg(result);
    }
  }

  /// 复制 EPG 地址到剪贴板
  Future<void> _copyEpg(EpgSource e) async {
    await Clipboard.setData(ClipboardData(text: e.url));
    if (!mounted) return;
    OsdBus.show('地址已复制', icon: Icons.copy);
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<PlayerController>(
      builder: (context, controller, _) {
        final epgs = controller.sourceManager.epgs;
        // 整页 ListView：表单+列表一起滚动，横屏矮屏也不会溢出
        return ListView(
          padding: const EdgeInsets.only(bottom: 12),
          children: [
            Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                children: [
                  _ImeSafeTextField(
                    controller: _nameController,
                    style: const TextStyle(color: Colors.white),
                    decoration: _inputDecoration('EPG 名称（如：央视节目单）'),
                  ),
                  const SizedBox(height: 8),
                  _ImeSafeTextField(
                    controller: _urlController,
                    style: const TextStyle(color: Colors.white),
                    decoration:
                        _inputDecoration('XMLTV EPG 地址 URL', _urlController),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton.icon(
                      onPressed: _isLoading ? null : _addEpg,
                      icon: const Icon(Icons.add),
                      label: Text(_isLoading ? '添加中...' : '添加 EPG'),
                    ),
                  ),
                ],
              ),
            ),
            const Divider(color: Colors.white12),
            if (epgs.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 40),
                child: Center(
                  child: Text('暂无 EPG 源，请添加',
                      style: TextStyle(color: Colors.white54)),
                ),
              )
            else
              ...List.generate(epgs.length, (index) {
                final e = epgs[index];
                final isCurrent = controller.sourceManager.currentEpgId == e.id;
                // 内置节目单：地址是 local://（App 自己抓的），不给编辑/复制
                final builtin = e.url == BuiltinEpg.localUrl;
                return _SourceRow(
                  title: builtin && !e.name.contains('内置')
                      ? '${e.name} · 内置'
                      : e.name,
                  subtitle: builtin ? '每天从央视网 + 央视频官方接口获取，不走第三方 EPG 站点' : e.url,
                  icon: builtin ? Icons.live_tv : Icons.menu_book,
                  isCurrent: isCurrent,
                  onSelect: isCurrent ? null : () => controller.selectEpg(e.id),
                  actions: [
                    if (!builtin)
                      _RowAction(Icons.edit, Colors.lightBlueAccent, '编辑',
                          () => _editEpg(e)),
                    if (!builtin)
                      _RowAction(Icons.copy, Colors.white60, '复制名称和地址',
                          () => _copyEpg(e)),
                    _RowAction(
                        Icons.refresh,
                        Colors.amber,
                        builtin ? '立即更新节目单' : '刷新',
                        () => builtin
                            ? controller.updateBuiltinEpg()
                            : controller.refreshEpg()),
                    // 内置节目单是随包自带的，删了没意义
                    if (!builtin)
                      _RowAction(Icons.delete, Colors.redAccent, '删除',
                          () => controller.removeEpg(e.id)),
                  ],
                );
              }),
            // 内置央视节目单：自动刷新失败时日期会一直停在旧值，
            // 这里把上次成功更新时间、条数和失败原因摆出来
            const Divider(color: Colors.white12),
            const _BuiltinEpgStatus(),
          ],
        );
      },
    );
  }
}

// ==================== 播放器设置标签页 ====================

class _PlayerSettingsTab extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Consumer<PlayerController>(
      builder: (context, controller, _) {
        final s = controller.settings;
        return ListView(
          padding: const EdgeInsets.symmetric(vertical: 8),
          children: [
            _buildQualitySelector(controller),
            // 播放内核不提供切换：视频、投屏、电台统一走 MDK
            // （老机器/安卓兼容性、截图与录制都更好）；电台的歌名由
            // 自研 ICY 读取器补齐，对用户不可见。
            // 网页/内置切换按钮默认不占面板：很不常用，常驻反而挤占
            // 遥控器焦点路径；开关打开才在底部面板显示（用户要求）
            SwitchListTile(
              secondary: const Icon(Icons.language, color: Colors.white70),
              title: const Text('显示网页播放器切换按钮',
                  style: TextStyle(color: Colors.white, fontSize: 15)),
              subtitle: const Text('网页频道嗅探到直连流后，底部面板出现'
                  '「网页播放器播放/内置播放器播放」切换键',
                  style: TextStyle(color: Colors.white54, fontSize: 12)),
              value: s.showWebNativeToggle,
              onChanged: (v) =>
                  controller.updateSettings(s.copyWith(showWebNativeToggle: v)),
              activeColor: Colors.blueAccent,
            ),
            SwitchListTile(
              secondary: const Icon(Icons.skip_next, color: Colors.white70),
              title: const Text('自动播放下一频道',
                  style: TextStyle(color: Colors.white, fontSize: 15)),
              subtitle: const Text('当前节目结束后自动切换',
                  style: TextStyle(color: Colors.white54, fontSize: 12)),
              value: s.autoPlayNext,
              onChanged: (v) =>
                  controller.updateSettings(s.copyWith(autoPlayNext: v)),
              activeColor: Colors.blueAccent,
            ),
            SwitchListTile(
              secondary: const Icon(Icons.restore, color: Colors.white70),
              title: const Text('启动时恢复上次频道',
                  style: TextStyle(color: Colors.white, fontSize: 15)),
              subtitle: const Text('关闭后启动停在「请选择频道」，不发起任何网络请求',
                  style: TextStyle(color: Colors.white54, fontSize: 12)),
              value: s.resumeLastChannel,
              onChanged: (v) =>
                  controller.updateSettings(s.copyWith(resumeLastChannel: v)),
              activeColor: Colors.blueAccent,
            ),
            SwitchListTile(
              secondary: const Icon(Icons.fiber_manual_record,
                  color: Colors.white70),
              title: const Text('预约到点自动录音',
                  style: TextStyle(color: Colors.white, fontSize: 15)),
              subtitle: const Text('预约节目开始时自动切台并录制/录音，'
                  '节目结束自动保存；单条预约的「自动录制」仍各自有效',
                  style: TextStyle(color: Colors.white54, fontSize: 12)),
              value: s.reservationRecord,
              onChanged: (v) =>
                  controller.updateSettings(s.copyWith(reservationRecord: v)),
              activeColor: Colors.blueAccent,
            ),
            SwitchListTile(
              secondary: const Icon(Icons.speed, color: Colors.white70),
              title: const Text('投屏录制全速下载',
                  style: TextStyle(color: Colors.white, fontSize: 15)),
              subtitle: const Text('默认按源码率 1.5 倍限速（整片约 2/3 时长下完，'
                  '不抢播放带宽）；打开后满速下载，小宽带下可能卡播放',
                  style: TextStyle(color: Colors.white54, fontSize: 12)),
              value: s.castRecordFullSpeed,
              onChanged: (v) => controller
                  .updateSettings(s.copyWith(castRecordFullSpeed: v)),
              activeColor: Colors.blueAccent,
            ),
            // 换台跳过：关键词命中台名/分组名即跳过（列表里仍可见可点播）
            const _BlacklistRow(),
            _buildSlider(
              icon: Icons.touch_app,
              title: '手势灵敏度',
              value: s.gestureSensitivity,
              min: 0.5,
              max: 2.0,
              divisions: 15,
              label: '${s.gestureSensitivity.toStringAsFixed(1)}x',
              onChanged: (v) =>
                  controller.updateSettings(s.copyWith(gestureSensitivity: v)),
            ),
            _buildSlider(
              icon: Icons.timer,
              title: '面板自动隐藏',
              value: s.autoHideDelay / 1000,
              min: 1.0,
              max: 10.0,
              divisions: 9,
              label: '${(s.autoHideDelay / 1000).toStringAsFixed(1)} 秒',
              onChanged: (v) => controller.updateSettings(
                  s.copyWith(autoHideDelay: (v * 1000).round())),
            ),
            _buildSlider(
              icon: Icons.slow_motion_video,
              title: '换台停留',
              value: s.tuneDwellMs / 1000,
              min: 0.5,
              max: 3.0,
              divisions: 10,
              label: '${(s.tuneDwellMs / 1000).toStringAsFixed(1)} 秒',
              onChanged: (v) => controller
                  .updateSettings(s.copyWith(tuneDwellMs: (v * 1000).round())),
              subtitleText: '连续按上下键时只更新左上角预览、继续播当前台，停顿够才真正切台',
            ),
            _buildSlider(
              icon: Icons.swap_horiz,
              title: '切源等待时间',
              value: s.sourceTimeoutSeconds.toDouble(),
              min: 5,
              max: 30,
              divisions: 5,
              label: '${s.sourceTimeoutSeconds} 秒',
              onChanged: (v) => controller
                  .updateSettings(s.copyWith(sourceTimeoutSeconds: v.round())),
              subtitleText: '起播超过该时间未成功，自动尝试下一个源',
            ),
            // 播放缓冲：分段选择 5/10/20/30 秒（换台时由 MDK 后端应用）
            ListTile(
              leading:
                  const Icon(Icons.slow_motion_video, color: Colors.white70),
              title: const Text('播放缓冲'),
              subtitle: const Text('弱网或直播卡顿可调大，换台后生效'),
              trailing: SegmentedButton<int>(
                showSelectedIcon: false,
                style: const ButtonStyle(
                  visualDensity: VisualDensity.compact,
                ),
                segments: const [5, 10, 20, 30]
                    .map((v) => ButtonSegment(value: v, label: Text('$v 秒')))
                    .toList(),
                selected: {s.bufferSeconds},
                onSelectionChanged: (sel) => controller
                    .updateSettings(s.copyWith(bufferSeconds: sel.first)),
              ),
            ),
            _buildUiScaleTile(context, controller, s),
            const SizedBox(height: 16),
          ],
        );
      },
    );
  }

  /// 字体缩放：自动按分辨率适配 + 手动滑块
  Widget _buildUiScaleTile(
      BuildContext context, PlayerController controller, PlayerSettings s) {
    final mq = MediaQuery.of(context);
    final physicalW = mq.size.width * mq.devicePixelRatio;
    final autoScale = (physicalW / 1920.0).clamp(1.0, 3.0);
    final scale = s.uiScaleAuto ? autoScale : s.uiScale;
    return Column(
      children: [
        SwitchListTile(
          secondary: const Icon(Icons.screen_rotation, color: Colors.white70),
          title: const Text('字体大小自动适配',
              style: TextStyle(color: Colors.white, fontSize: 15)),
          subtitle: Text(
            '按屏幕分辨率自动缩放（当前屏幕：${physicalW.round()} 像素，自动 ${autoScale.toStringAsFixed(2)}x）',
            style: const TextStyle(color: Colors.white54, fontSize: 12),
          ),
          value: s.uiScaleAuto,
          onChanged: (v) =>
              controller.updateSettings(s.copyWith(uiScaleAuto: v)),
          activeColor: Colors.blueAccent,
        ),
        ListTile(
          leading: Icon(Icons.format_size,
              color: s.uiScaleAuto ? Colors.white24 : Colors.white70),
          title: Text('手动字体缩放',
              style: TextStyle(
                  color: s.uiScaleAuto ? Colors.white38 : Colors.white,
                  fontSize: 15)),
          enabled: !s.uiScaleAuto,
          subtitle: _NavSlider(
            // 自动模式下展示当前生效值但禁止拖动
            value: scale.clamp(0.8, 3.0).toDouble(),
            min: 0.8,
            max: 3.0,
            divisions: 22,
            label: '${scale.toStringAsFixed(1)}x',
            onChanged: s.uiScaleAuto
                ? null
                : (v) => controller.updateSettings(s.copyWith(uiScale: v)),
          ),
        ),
      ],
    );
  }

  Widget _buildQualitySelector(PlayerController controller) {
    return ExpansionTile(
      leading: const Icon(Icons.hd, color: Colors.white70),
      title: const Text('视频画质',
          style: TextStyle(color: Colors.white, fontSize: 15)),
      subtitle: Text(controller.settings.preferredQuality.label,
          style: const TextStyle(color: Colors.white54, fontSize: 12)),
      iconColor: Colors.white70,
      collapsedIconColor: Colors.white70,
      children: VideoQuality.values.map((q) {
        return RadioListTile<VideoQuality>(
          value: q,
          groupValue: controller.settings.preferredQuality,
          onChanged: (v) {
            if (v != null) {
              controller.updateSettings(
                  controller.settings.copyWith(preferredQuality: v));
            }
          },
          title: Text(q.label,
              style: const TextStyle(color: Colors.white70, fontSize: 14)),
          activeColor: Colors.blueAccent,
        );
      }).toList(),
    );
  }

  Widget _buildSlider({
    required IconData icon,
    required String title,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required String label,
    required ValueChanged<double> onChanged,
    String? subtitleText,
  }) {
    final clamped = value.clamp(min, max);
    return ListTile(
      leading: Icon(icon, color: Colors.white70),
      title: Text(title,
          style: const TextStyle(color: Colors.white, fontSize: 15)),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (subtitleText != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: Text(subtitleText,
                  style: const TextStyle(color: Colors.white54, fontSize: 12)),
            ),
          _NavSlider(
            value: clamped.toDouble(),
            min: min,
            max: max,
            divisions: divisions,
            label: label,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }
}

// ==================== 遥控器可用的滑块 ====================

/// 键盘/遥控器友好的滑块。
/// Flutter 自带的 Slider 会把上下方向键当成数值增减（并且它自己持有焦点，
/// 比外层更靠近焦点树），结果焦点落在滑块上就跳不出来、按上下还会改值。
/// 这里给滑块套一个自建焦点节点：内层 Slider 用 ExcludeFocus 排除出焦点树，
/// 左右键由外层自己调节数值，上下键回到外层（由设置面板统一做焦点移动）。
class _NavSlider extends StatefulWidget {
  const _NavSlider({
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.label,
    required this.onChanged,
  });

  final double value;
  final double min;
  final double max;
  final int divisions;
  final String label;
  final ValueChanged<double>? onChanged;

  @override
  State<_NavSlider> createState() => _NavSliderState();
}

class _NavSliderState extends State<_NavSlider> {
  final FocusNode _focusNode = FocusNode(debugLabel: 'settingsSlider');

  @override
  void initState() {
    super.initState();
    _focusNode.addListener(_onFocusChanged);
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChanged);
    _focusNode.dispose();
    super.dispose();
  }

  void _onFocusChanged() {
    if (mounted) setState(() {});
  }

  /// 一格（divisions 均分）的步长
  double get _step => widget.divisions > 0
      ? (widget.max - widget.min) / widget.divisions
      : 0.01;

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (widget.onChanged == null) return KeyEventResult.ignored;
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key != LogicalKeyboardKey.arrowLeft &&
        key != LogicalKeyboardKey.arrowRight) {
      return KeyEventResult.ignored;
    }
    final next =
        (widget.value + (key == LogicalKeyboardKey.arrowRight ? _step : -_step))
            .clamp(widget.min, widget.max)
            .toDouble();
    // 已经到头还继续按同方向：不吞掉按键，让它冒泡到设置面板——
    // 最左再按左 = 退回左侧分类栏（遥控器用户的"离开内容区"手势），
    // 否则滑块把左右键永远吃掉，焦点被困在这一行里
    if (next == widget.value) return KeyEventResult.ignored;
    widget.onChanged!(next);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onChanged != null;
    final focused = _focusNode.hasFocus;
    return Focus(
      focusNode: _focusNode,
      onKeyEvent: _onKey,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        decoration: focused
            ? BoxDecoration(
                border: Border.all(
                    color: enabled ? Colors.blueAccent : Colors.white38),
                borderRadius: BorderRadius.circular(8),
              )
            : null,
        child: ExcludeFocus(
          child: SliderTheme(
            data: SliderThemeData(
              activeTrackColor: Colors.blueAccent,
              inactiveTrackColor: Colors.white24,
              thumbColor: Colors.blueAccent,
              overlayColor: Colors.blueAccent.withOpacity(0.2),
              disabledActiveTrackColor: Colors.white24,
              disabledThumbColor: Colors.white38,
            ),
            child: Slider(
              value: widget.value,
              min: widget.min,
              max: widget.max,
              divisions: widget.divisions,
              label: widget.label,
              onChanged: widget.onChanged,
            ),
          ),
        ),
      ),
    );
  }
}

// ==================== 系统设置标签页 ====================

class _SystemSettingsTab extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Consumer<PlayerController>(
      builder: (context, controller, _) {
        final s = controller.settings;
        return ListView(
          padding: const EdgeInsets.symmetric(vertical: 8),
          children: [
            if (controller.isDesktop) ...[
              SwitchListTile(
                secondary: const Icon(Icons.push_pin, color: Colors.white70),
                title: const Text('窗口置顶',
                    style: TextStyle(color: Colors.white, fontSize: 15)),
                subtitle: const Text('窗口始终保持在最前，确保快捷键响应',
                    style: TextStyle(color: Colors.white54, fontSize: 12)),
                value: s.alwaysOnTop,
                onChanged: (v) =>
                    controller.updateSettings(s.copyWith(alwaysOnTop: v)),
                activeColor: Colors.blueAccent,
              ),
              if (defaultTargetPlatform == TargetPlatform.windows)
                SwitchListTile(
                  secondary: const Icon(Icons.dock, color: Colors.white70),
                  title: const Text('✕ 最小化到托盘',
                      style: TextStyle(color: Colors.white, fontSize: 15)),
                  subtitle: const Text(
                      '点关闭按钮时窗口缩到托盘继续播放，托盘图标左键恢复；'
                      '关着时 ✕ 直接退出。随时可用底部面板「后台播放」',
                      style: TextStyle(color: Colors.white54, fontSize: 12)),
                  value: s.closeToTray,
                  onChanged: (v) =>
                      controller.updateSettings(s.copyWith(closeToTray: v)),
                  activeColor: Colors.blueAccent,
                ),
              if (defaultTargetPlatform == TargetPlatform.windows)
                SwitchListTile(
                  secondary: const Icon(Icons.visibility_off_outlined,
                      color: Colors.white70),
                  title: const Text('摸鱼快捷键（F9）',
                      style: TextStyle(color: Colors.white, fontSize: 15)),
                  subtitle: const Text(
                      '拨这个开关不会隐藏窗口；启用后按 F9 静音并隐藏，'
                      '再按 F9（或左键托盘图标）回来，退出时还原静音状态',
                      style: TextStyle(color: Colors.white54, fontSize: 12)),
                  value: s.fishHotkey,
                  onChanged: (v) =>
                      controller.updateSettings(s.copyWith(fishHotkey: v)),
                  activeColor: Colors.blueAccent,
                ),
              // 安卓 13+：POST_NOTIFICATIONS 不给，电台前台服务的通知卡片
              // 会被系统整条吞掉（服务在跑、声音也在，但通知栏/锁屏什么都
              // 没有）。这行必须放在「桌面专属」块**外面**——之前误放在
              // isDesktop 里，安卓上永远渲染不到，等于没有入口
              SwitchListTile(
                secondary:
                    const Icon(Icons.power_settings_new, color: Colors.white70),
                title: const Text('开机启动',
                    style: TextStyle(color: Colors.white, fontSize: 15)),
                subtitle: const Text('开机后自动启动 Omi',
                    style: TextStyle(color: Colors.white54, fontSize: 12)),
                value: s.launchAtStartup,
                onChanged: (v) =>
                    controller.updateSettings(s.copyWith(launchAtStartup: v)),
                activeColor: Colors.blueAccent,
              ),
              SwitchListTile(
                secondary: const Icon(Icons.fullscreen, color: Colors.white70),
                title: const Text('启动全屏',
                    style: TextStyle(color: Colors.white, fontSize: 15)),
                subtitle: const Text('仅在程序启动时生效一次；启动后双击全屏/还原不受影响',
                    style: TextStyle(color: Colors.white54, fontSize: 12)),
                value: s.startFullscreen,
                onChanged: (v) =>
                    controller.updateSettings(s.copyWith(startFullscreen: v)),
                activeColor: Colors.blueAccent,
              ),
            ],
            // 安卓 13+ 通知权限：不属于桌面专属，放块外（安卓才渲染）
            if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android)
              const _NotifPermissionTile(),
            // 定时关闭不做在这里：它跟「退出/关机」同一类动作，入口统一
            // 收在退出卡片（长按返回键 / 遥控器退出键）的「定时关闭」里，
            // 两处并存只会让人不知道该信哪个
            // 开关状态由独立 clockVisible 驱动：切换只重建时钟，不触发
            // 整棵播放 Stack 重建（旧做法反复切换会灰屏）
            ValueListenableBuilder<bool>(
              valueListenable: controller.clockVisible,
              builder: (context, showClock, _) => SwitchListTile(
                secondary: const Icon(Icons.access_time, color: Colors.white70),
                title: const Text('显示时间',
                    style: TextStyle(color: Colors.white, fontSize: 15)),
                subtitle: const Text('右上角一直显示实时系统时间',
                    style: TextStyle(color: Colors.white54, fontSize: 12)),
                value: showClock,
                onChanged: controller.setShowClock,
                activeColor: Colors.blueAccent,
              ),
            ),
            // 电台歌词（待办 L）：开了之后播电台自动拿 ICY 曲名查歌词，
            // 查到就逐句滚动；没曲名的台不拉取、不显示
            ListTile(
              leading: Icon(Icons.lyrics_outlined,
                  color: s.lyricsEnabled
                      ? Colors.greenAccent
                      : Colors.white54),
              title: const Text('电台歌词显示',
                  style: TextStyle(color: Colors.white, fontSize: 15)),
              subtitle: const Text(
                '开启后，播电台时自动用曲目名查询歌词并逐句显示；'
                '查不到会提示「查无歌词」，不提供曲目信息的电台不拉取\n'
                '底部面板的「歌词」按钮可随时临时收起/再打开',
                style: TextStyle(color: Colors.white54, fontSize: 12),
              ),
              trailing: Switch(
                value: s.lyricsEnabled,
                onChanged: controller.setLyricsEnabled,
                activeColor: Colors.blueAccent,
              ),
            ),
            // 歌词时间微调（2026-11-18 定稿）：不做拖拽校准（歌词块占着
            // 右半边，拖动会跟音量手势打架），整体挪一点就够用。
            // 正 = 歌词延后（人声先到、歌词快了就调正）
            if (s.lyricsEnabled)
              ListTile(
                leading: const Icon(Icons.tune, color: Colors.white54),
                title: const Text('歌词时间微调',
                    style: TextStyle(color: Colors.white, fontSize: 15)),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      // 按「看到的现象」说，不按「快/慢」说：
                      // 方向与遥控器一致：左 = 回退（歌词延后），右 = 前进
                      '屏幕上已经唱过去了、声音还没到 → 按 ← 让歌词延后；'
                      '屏幕上还停在前一句、声音已经唱过去了 → 按 → 让歌词提前\n'
                      '1 秒/步，最多 ±120 秒 · 按台记住\n'
                      '电台播放时，点按遥控器 ← / → 就是这两个方向：连按只改提示，'
                      '松手约 1 秒后统一生效，不会一下一下地卡画面',
                      style: TextStyle(color: Colors.white54, fontSize: 12),
                    ),
                    const SizedBox(height: 4),
                    // 调的时候面板挡着歌词，看不见效果——这里直接回显
                    // 「按当前偏移会亮哪一句」，点一下就能看出有没有生效
                    _LyricsOffsetPreview(controller: controller),
                  ],
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: '歌词延后 1 秒（回退）',
                      onPressed: s.lyricsOffsetMs < 120000
                          ? () =>
                              controller.setLyricsOffset(s.lyricsOffsetMs + 1000)
                          : null,
                      icon: const Icon(Icons.arrow_back),
                      color: Colors.white70,
                    ),
                    SizedBox(
                      width: 88,
                      child: Text(
                        _fmtLyricsOffset(s.lyricsOffsetMs),
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                            color: Colors.white, fontSize: 13),
                      ),
                    ),
                    IconButton(
                      tooltip: '歌词提前 1 秒（前进）',
                      onPressed: s.lyricsOffsetMs > -120000
                          ? () =>
                              controller.setLyricsOffset(s.lyricsOffsetMs - 1000)
                          : null,
                      icon: const Icon(Icons.arrow_forward),
                      color: Colors.white70,
                    ),
                  ],
                ),
              ),
            // 歌词简繁转换（0 原文 / 1 简体 / 2 繁体）：很多词源只放
            // 繁体 LRC，转简体好认；喜欢繁体的也能把简体歌词转成繁体。
            // 只加工已查到的歌词文本，切换即时生效，不动词源请求。
            // 样式对齐「自动重试次数」的分段按钮
            if (s.lyricsEnabled)
              ListTile(
                leading: const Icon(Icons.translate, color: Colors.white54),
                title: const Text('歌词简繁转换',
                    style: TextStyle(color: Colors.white, fontSize: 15)),
                subtitle: const Text(
                  '很多词源只放繁体歌词，可以转成简体看；喜欢繁体的也能把简体歌词转成繁体\n'
                  '词组优先转换（OpenCC 词表随包发布），「头发」不会转成「頭發」；'
                  '改完立刻生效，不用等下一首',
                  style: TextStyle(color: Colors.white54, fontSize: 12),
                ),
                trailing: SegmentedButton<int>(
                  showSelectedIcon: false,
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                  ),
                  segments: const [
                    ButtonSegment(value: 0, label: Text('原文')),
                    ButtonSegment(value: 1, label: Text('简体')),
                    ButtonSegment(value: 2, label: Text('繁体')),
                  ],
                  selected: {s.lyricsVariant.clamp(0, 2)},
                  onSelectionChanged: (sel) =>
                      controller.setLyricsVariant(sel.first),
                ),
              ),
            // 网页直播支持：关闭后启动不加载 WebView2 运行时环境，
            // 网页频道（webview:// 源）不可用
            ListTile(
              leading: Icon(Icons.language,
                  color: s.webEnabled ? Colors.greenAccent : Colors.white54),
              title: const Text('网页直播支持',
                  style: TextStyle(color: Colors.white, fontSize: 15)),
              subtitle: Text(
                s.webEnabled
                    ? '已开启：支持 webview:// 网页直播源\n关闭后重启不再加载 WebView2（不支持的系统可避免出错）'
                    : '已关闭：启动不加载 WebView2 运行时，网页直播源不可用；重新开启后恢复',
                style: const TextStyle(color: Colors.white54, fontSize: 12),
              ),
              trailing: Switch(
                value: s.webEnabled,
                onChanged: (v) =>
                    controller.updateSettings(s.copyWith(webEnabled: v)),
                activeColor: Colors.blueAccent,
              ),
            ),
            // 网页渲染兼容模式：老盒子（Android 9 / 32 位定制固件）
            // 混合合成会整块黑屏，切到传统视图绕过
            ListTile(
              leading: Icon(Icons.bug_report_outlined,
                  color: s.webLegacyRender
                      ? Colors.orangeAccent
                      : Colors.white54),
              title: const Text('网页渲染兼容模式',
                  style: TextStyle(color: Colors.white, fontSize: 15)),
              subtitle: Text(
                s.webLegacyRender
                    ? '已开启：传统视图。网页直播黑屏时用这个；切换后需重新进入频道生效'
                    : '已关闭：混合合成（默认，性能更好）。网页直播整块黑屏时打开试试',
                style: const TextStyle(color: Colors.white54, fontSize: 12),
              ),
              trailing: Switch(
                value: s.webLegacyRender,
                onChanged: (v) =>
                    controller.updateSettings(s.copyWith(webLegacyRender: v)),
                activeColor: Colors.blueAccent,
              ),
            ),
            // 网页硬件加速（仅 Android 生效）：老设备/驱动异常时关掉，
            // 用软件渲染绕过画面撕裂/绿屏/黑块
            ListTile(
              leading: Icon(Icons.memory,
                  color: s.webHardwareAcceleration
                      ? Colors.white54
                      : Colors.orangeAccent),
              title: const Text('网页硬件加速',
                  style: TextStyle(color: Colors.white, fontSize: 15)),
              subtitle: Text(
                s.webHardwareAcceleration
                    ? '已开启（默认，性能更好，仅 Android 生效）。网页画面撕裂/绿屏/黑块时可关掉试试'
                    : '已关闭：软件渲染（仅 Android 生效）。切换后需重新进入频道',
                style: const TextStyle(color: Colors.white54, fontSize: 12),
              ),
              trailing: Switch(
                value: s.webHardwareAcceleration,
                onChanged: (v) => controller.updateSettings(
                    s.copyWith(webHardwareAcceleration: v)),
                activeColor: Colors.blueAccent,
              ),
            ),
            // 失败自动重载：网页卡死重载 + 直播流播放失败自动重试，共用次数
            ListTile(
              leading: Icon(Icons.refresh,
                  color:
                      s.autoReloadStall ? Colors.greenAccent : Colors.white54),
              title: const Text('失败自动重载',
                  style: TextStyle(color: Colors.white, fontSize: 15)),
              subtitle: const Text(
                '已开启：网页频道卡死（24 秒不推进）自动重载；'
                '直播流播放失败自动重试当前频道\n'
                '次数用尽仍失败会提示「链接失效」，手动切台或点重试后重新计数',
                style: TextStyle(color: Colors.white54, fontSize: 12),
              ),
              trailing: Switch(
                value: s.autoReloadStall,
                onChanged: (v) =>
                    controller.updateSettings(s.copyWith(autoReloadStall: v)),
                activeColor: Colors.blueAccent,
              ),
            ),
            // 自动重载/重试次数：3/5/10 次
            ListTile(
              leading: Icon(Icons.repeat,
                  color: s.autoReloadStall ? Colors.white70 : Colors.white24),
              enabled: s.autoReloadStall,
              title: Text('自动重试次数',
                  style: TextStyle(
                      color: s.autoReloadStall ? Colors.white : Colors.white38,
                      fontSize: 15)),
              subtitle: Text('每个频道连续失败达到次数后判定链接失效',
                  style: TextStyle(
                      color:
                          s.autoReloadStall ? Colors.white54 : Colors.white24,
                      fontSize: 12)),
              trailing: SegmentedButton<int>(
                showSelectedIcon: false,
                style: const ButtonStyle(
                  visualDensity: VisualDensity.compact,
                ),
                segments: const [3, 5, 10]
                    .map((v) => ButtonSegment(value: v, label: Text('$v 次')))
                    .toList(),
                selected: {s.retryTimes},
                onSelectionChanged: s.autoReloadStall
                    ? (sel) => controller
                        .updateSettings(s.copyWith(retryTimes: sel.first))
                    : null,
              ),
            ),
            // DLNA 投屏接收状态 + 开关
            ListTile(
              leading: Icon(Icons.cast,
                  color: controller.dlnaRunning
                      ? Colors.greenAccent
                      : Colors.redAccent),
              title: const Text('DLNA 投屏接收',
                  style: TextStyle(color: Colors.white, fontSize: 15)),
              subtitle: Text(
                controller.dlnaRunning
                    ? '已开启：${controller.dlnaName}\n${controller.dlnaEndpoint}\n手机需与本机同一局域网，防火墙需放行本程序；若同时开着 OMPlayer 等其它接收端，请先关闭（1900 组播端口同一时间只有先启动的程序收得到手机扫描）'
                    : '未开启：${controller.dlnaName.startsWith('接收服务启动失败') ? controller.dlnaName : '服务已停止或端口被占用；检查防火墙是否放行本程序'}',
                style: const TextStyle(color: Colors.white54, fontSize: 12),
              ),
              trailing: Switch(
                value: s.dlnaEnabled,
                onChanged: (v) =>
                    controller.updateSettings(s.copyWith(dlnaEnabled: v)),
                activeColor: Colors.blueAccent,
              ),
            ),
            // 投屏点播播完后的处理：立即返回直播 / 等待连播 / 一直等待
            ListTile(
              leading: Icon(Icons.playlist_play,
                  color: s.dlnaEnabled ? Colors.white70 : Colors.white24),
              enabled: s.dlnaEnabled,
              title: Text('投屏结束后',
                  style: TextStyle(
                      color: s.dlnaEnabled ? Colors.white : Colors.white38,
                      fontSize: 15)),
              subtitle: Text(
                  '播完/发送端停止后先进「正在等待投屏」：'
                  '等待期间连播（下一集）可直接接上；'
                  '「一直等」则停在等待画面，直到新投屏或长按 OK 返回',
                  style: TextStyle(
                      color: s.dlnaEnabled ? Colors.white54 : Colors.white24,
                      fontSize: 12)),
              trailing: SegmentedButton<int>(
                showSelectedIcon: false,
                style: const ButtonStyle(
                  visualDensity: VisualDensity.compact,
                ),
                segments: const [
                  ButtonSegment(value: 0, label: Text('立即')),
                  ButtonSegment(value: 60, label: Text('1分')),
                  ButtonSegment(value: 300, label: Text('5分')),
                  ButtonSegment(value: 600, label: Text('10分')),
                  ButtonSegment(value: -1, label: Text('一直')),
                ],
                selected: {s.castEndWaitSeconds},
                onSelectionChanged: s.dlnaEnabled
                    ? (sel) => controller.updateSettings(
                        s.copyWith(castEndWaitSeconds: sel.first))
                    : null,
              ),
            ),
            // 局域网 Web 管理：手机扫码增删改直播源/EPG
            ListTile(
              leading: Icon(Icons.qr_code_2,
                  color: s.remoteAdminEnabled &&
                          controller.remoteAdminUrl.isNotEmpty
                      ? Colors.greenAccent
                      : Colors.white54),
              title: const Text('手机扫码管理',
                  style: TextStyle(color: Colors.white, fontSize: 15)),
              subtitle: Text(
                s.remoteAdminEnabled && controller.remoteAdminUrl.isNotEmpty
                    ? '已开启：手机连同一 Wi‑Fi，扫码即可编辑直播源和 EPG\n${controller.remoteAdminUrl}\n'
                        '手机打不开时，请在电脑防火墙提示中允许本程序联网'
                    : (s.remoteAdminEnabled
                        ? '服务启动中或当前平台不支持（端口 8963 起）'
                        : '关闭后局域网内无法通过手机管理'),
                style: const TextStyle(color: Colors.white54, fontSize: 12),
              ),
              trailing: Switch(
                value: s.remoteAdminEnabled,
                onChanged: (v) => controller
                    .updateSettings(s.copyWith(remoteAdminEnabled: v)),
                activeColor: Colors.blueAccent,
              ),
              onTap: controller.remoteAdminUrl.isEmpty
                  ? null
                  : () => showRemoteAdminQrDialog(
                      context, controller.remoteAdminUrl),
            ),
            // 网页频道诊断：复现「打不开/黑屏/串台」后导出日志发给开发者
            ListTile(
              leading:
                  const Icon(Icons.bug_report_outlined, color: Colors.white70),
              title: const Text('导出网页诊断日志',
                  style: TextStyle(color: Colors.white, fontSize: 15)),
              subtitle: const Text('网页频道故障时使用：先打开故障频道复现一遍，再点这里导出',
                  style: TextStyle(color: Colors.white54, fontSize: 12)),
              onTap: () async {
                final p = await WebDiag.flush();
                if (p.isEmpty) {
                  OsdBus.show('暂无诊断日志：请先打开一次网页频道复现故障',
                      icon: Icons.bug_report_outlined);
                  return;
                }
                // 安卓上日志在应用私有目录，文件管理器根本进不去：
                // 直接调系统分享（发微信/邮件），否则用户拿不到文件
                if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
                  await RecordingShare.share(p, 'omi-web-diag.log');
                } else {
                  OsdBus.show('诊断日志已导出：$p',
                      icon: Icons.bug_report_outlined);
                }
              },
            ),
            // 播放/投屏日志：安卓同样在私有目录，这里一键分享出来
            ListTile(
              leading: const Icon(Icons.ios_share, color: Colors.white70),
              title: const Text('导出播放/投屏日志',
                  style: TextStyle(color: Colors.white, fontSize: 15)),
              subtitle: const Text('播放/投屏出问题时：先复现一遍，再点这里（安卓会弹出分享）',
                  style: TextStyle(color: Colors.white54, fontSize: 12)),
              onTap: () async {
                final p = await CastLog.path();
                if (p.isEmpty) {
                  OsdBus.show('日志不可用', icon: Icons.ios_share);
                  return;
                }
                final f = File(p);
                final ok = await f.exists() && await f.length() > 0;
                if (!ok) {
                  OsdBus.show('暂无日志：先播放/投屏复现一次',
                      icon: Icons.ios_share);
                  return;
                }
                if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
                  await RecordingShare.share(p, 'omi-dlna-cast.log');
                } else {
                  OsdBus.show('日志位置：$p', icon: Icons.ios_share);
                }
              },
            ),
            const SizedBox(height: 16),
          ],
        );
      },
    );
  }
}

// ==================== 说明标签页 ====================

/// 说明（参考 OMTV）：键盘/鼠标快捷键、遥控器操作、注意事项
class _HelpTab extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Consumer<PlayerController>(
      builder: (context, controller, _) {
        final desktop = controller.isDesktop;
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          children: [
            _helpSection('键盘快捷键'),
            _helpInfoCard([
              _helpRow('空格', '播放 / 暂停'),
              _helpRow('F / F11', '全屏切换'),
              _helpRow('M', '静音 / 恢复'),
              _helpRow('C', '频道列表'),
              _helpRow('E', '节目单'),
              _helpRow('S', '设置'),
              _helpRow('R', '录制（仅桌面端）'),
              _helpRow('PrtScr', '截图（仅桌面端）'),
              _helpRow('Alt+W / Ctrl+W', '手机扫码管理二维码'),
              _helpRow('↑ / ↓', '切换频道'),
              _helpRow('← / →', '切换播放源（点播时 ±60 秒快进/快退）'),
              _helpRow('数字键', '直接输入频道号'),
              _helpRow('⏯ / ⏮ / ⏭', '播放暂停 / 上一台 / 下一台'),
              _helpRow('返回 / Esc', '逐层关闭面板，最后弹出退出卡片；锁定时解锁'),
            ]),
            if (desktop) ...[
              _helpSection('鼠标操作'),
              _helpInfoCard([
                _helpRow('双击画面', '全屏 / 还原（小窗模式下为恢复窗口）'),
                _helpRow('鼠标移到屏幕左边缘', '打开频道列表'),
                _helpRow('鼠标移到屏幕右边缘', '打开节目单'),
                _helpRow('鼠标移到屏幕底部', '显示控制面板'),
                _helpRow('鼠标移到屏幕顶部', '呼出标题栏：置顶 / 锁定 / 最小化 / 最大化 / 关闭'),
                _helpRow('底部面板按钮', '静音、全屏、旋转、小窗、重载等可直接点'),
                _helpRow('右键', '相当于返回键，弹出退出卡片'),
                _helpRow('网页频道前台时', '右键被网页接管，可移到底部呼出控制面板后右键，或按 S 键'),
                _helpRow('退出卡片', '返回 / 锁定 / 设置 / 退出 / 关机'),
              ]),
              _helpSection('后台播放与摸鱼模式（Windows）'),
              _helpInfoCard([
                _helpRow('小窗播放', '悬浮置顶的小画面，边干别的边看'),
                _helpRow(
                    '后台播放',
                    '底部面板「后台」：窗口缩到托盘只听声，'
                        '托盘图标左键恢复'),
                _helpRow(
                    '摸鱼模式',
                    '托盘右键菜单：静音 + 隐藏窗口；'
                        '左键托盘图标一键恢复画面与音量'),
                _helpRow(
                    '✕ 最小化到托盘',
                    '设置 → 系统里打开后，'
                        '点关闭按钮不退出、缩到托盘继续播'),
              ]),
            ],
            _helpSection('遥控器'),
            _helpInfoCard([
              _helpRow('方向键 ↑ / ↓', '面板未开时切换频道；面板打开时在面板内移动'),
              _helpRow('方向键 ← / →', '面板未开时切换播放源；面板打开时移动高亮'),
              _helpRow('OK', '短按打开频道列表 / 长按呼出控制面板（面板打开时为确认）'),
              _helpRow('返回', '逐层关闭面板；锁定时解锁'),
              _helpRow('菜单键', '短按节目单 / 长按扫码管理'),
              _helpRow('数字键', '直接输入频道号跳转'),
            ]),
            _helpSection('注意事项'),
            _helpNotesCard([
              '直播源和 EPG 都在本设置里自行添加：可在「播放列表」添加多个 m3u / tvbox / 本地源，'
                  '在「EPG」添加多个 XMLTV 源，随时切换，不是固定源。',
              '网页频道（webview:// 源）依赖 WebView2 运行时。系统不支持时，'
                  '可在「系统」关闭「网页直播支持」，程序启动就不会加载 WebView2；'
                  '即使忘记关闭，检测不到运行时也只会提示不可用，不会崩溃或影响退出。',
              '直播流播放失败会自动重试当前频道，网页频道卡死（24 秒不推进）会自动重载；'
                  '重试次数在「系统」里可调（3/5/10 次），次数用尽会提示链接失效，'
                  '也可随时在底部面板点「重载频道」。',
              '锁定后按键与点击均被屏蔽，按返回键（或方向键 / OK / 菜单键）即可解锁。',
              '手机扫码管理需要手机与电脑连接同一 Wi-Fi，并在防火墙中允许本程序。',
              '台标优先使用源内 tvg-logo，没有则按台名匹配内置台标，仍没有时留空。',
              '底部面板的「网页播放器/内置播放器切换」按钮默认不显示（很少用、还占遥控器焦点），'
                  '需要时在「设置 → 播放器」打开「显示网页播放器切换按钮」。',
              '内置电台是直连音频流，上游随时可能下架：更新清单后会自动逐路检测，'
                  '连续两次不通的台从列表隐藏（清单里仍保留，之后每 12 小时复检，'
                  '恢复了就自动回来，不会永久撤掉）；'
                  '也可在「设置 → 节目源 → 内置电台精选」点「检测可用性」手动重测，'
                  '或关掉「隐藏检测为不可用的台」让它们照常显示。',
            ]),
          ],
        );
      },
    );
  }
}

Widget _helpSection(String title) {
  return Padding(
    padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
    child: Text(
      title,
      style: const TextStyle(
        color: Colors.blueAccent,
        fontSize: 13,
        fontWeight: FontWeight.w600,
        letterSpacing: 1,
      ),
    ),
  );
}

Widget _helpInfoCard(List<Widget> children) {
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
    decoration: BoxDecoration(
      color: Colors.white.withOpacity(0.04),
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: Colors.white12),
    ),
    child: Column(children: children),
  );
}

Widget _helpRow(String key, String desc) {
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 150,
          child: Text(
            key,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        Expanded(
          child: Text(desc,
              style: const TextStyle(color: Colors.white60, fontSize: 13)),
        ),
      ],
    ),
  );
}

/// 注意事项：逐条小圆点列表
Widget _helpNotesCard(List<String> notes) {
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
    decoration: BoxDecoration(
      color: Colors.white.withOpacity(0.04),
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: Colors.white12),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < notes.length; i++)
          Padding(
            padding: EdgeInsets.only(bottom: i == notes.length - 1 ? 0 : 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Padding(
                  padding: EdgeInsets.only(top: 5, right: 8),
                  child: Icon(Icons.circle, size: 5, color: Colors.blueAccent),
                ),
                Expanded(
                  child: Text(notes[i],
                      style: const TextStyle(
                          color: Colors.white70, fontSize: 13, height: 1.45)),
                ),
              ],
            ),
          ),
      ],
    ),
  );
}

// ==================== 源条目行（播放列表 / EPG 共用） ====================

/// 行尾操作按钮
class _RowAction {
  const _RowAction(this.icon, this.color, this.tooltip, this.onPressed);

  final IconData icon;
  final Color color;
  final String tooltip;
  final VoidCallback onPressed;
}

/// 源条目行。遥控器交互：
/// - 上下键：设置面板统一做行间移动（本行只占一个焦点节点，
///   行尾按钮不参与焦点遍历，所以不会停在按钮上出不来）
/// - 左右键：在「整行（选定）」与行尾各按钮之间切换
/// - OK：整行＝选定该源；按钮上＝执行该按钮
class _SourceRow extends StatefulWidget {
  const _SourceRow({
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.isCurrent,
    required this.onSelect,
    required this.actions,
    this.onRightEdge,
  });

  final String title;
  final String subtitle;
  final IconData icon;
  final bool isCurrent;

  /// null＝已是当前源，选定无效果
  final VoidCallback? onSelect;
  final List<_RowAction> actions;

  /// 行尾最后一个按钮上再按右的去处（目前只有最后一行用到：
  /// 直接落到「立即检查更新」，不用再按一下下键）
  final VoidCallback? onRightEdge;

  @override
  State<_SourceRow> createState() => _SourceRowState();
}

class _SourceRowState extends State<_SourceRow> {
  final FocusNode _rowNode = FocusNode(debugLabel: 'settingsSourceRow');
  late final List<FocusNode> _actionNodes = List<FocusNode>.generate(
    widget.actions.length,
    (i) => FocusNode(debugLabel: 'settingsSourceRowAction$i'),
  );

  /// 0＝整行（选定），1..n＝第 n 个行尾按钮
  int _index = 0;

  @override
  void initState() {
    super.initState();
    _rowNode.addListener(_onFocusChanged);
    for (final n in _actionNodes) {
      n.addListener(_onFocusChanged);
    }
  }

  @override
  void dispose() {
    _rowNode.removeListener(_onFocusChanged);
    for (final n in _actionNodes) {
      n.removeListener(_onFocusChanged);
      n.dispose();
    }
    _rowNode.dispose();
    super.dispose();
  }

  void _onFocusChanged() {
    if (!mounted) return;
    final i = _actionNodes.indexWhere((n) => n.hasFocus);
    setState(() => _index = i < 0 ? 0 : i + 1);
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final k = event.logicalKey;
    if (k == LogicalKeyboardKey.arrowLeft ||
        k == LogicalKeyboardKey.arrowRight) {
      // 列表行处在最左（整行）时，左键不再是"到头停住"，而是交还给
      // 设置面板 → 直接退回左栏分类（用户要求：任何列表往左都回分类）
      if (k == LogicalKeyboardKey.arrowLeft && _index == 0) {
        return KeyEventResult.ignored;
      }
      // 最后一个行内按钮上再按右：交出去（落「立即检查更新」）
      if (k == LogicalKeyboardKey.arrowRight &&
          _index == widget.actions.length &&
          widget.actions.isNotEmpty &&
          widget.onRightEdge != null) {
        widget.onRightEdge!();
        return KeyEventResult.handled;
      }
      final target =
          (k == LogicalKeyboardKey.arrowLeft ? _index - 1 : _index + 1)
              .clamp(0, widget.actions.length)
              .toInt();
      setState(() => _index = target);
      if (target == 0) {
        _rowNode.requestFocus();
      } else {
        _actionNodes[target - 1].requestFocus();
      }
      return KeyEventResult.handled;
    }
    // 整行上按 OK/回车 = 选定该源（按钮上的 OK 由按钮自身处理）
    if (_index == 0 &&
        (k == LogicalKeyboardKey.select ||
            k == LogicalKeyboardKey.enter ||
            k == LogicalKeyboardKey.numpadEnter ||
            k == LogicalKeyboardKey.gameButtonA)) {
      widget.onSelect?.call();
      return KeyEventResult.handled;
    }
    // 上下键交给设置面板统一处理
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final focused = _rowNode.hasFocus || _index > 0;
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
      decoration: BoxDecoration(
        color: _rowNode.hasFocus ? Colors.white.withOpacity(0.04) : null,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: focused ? Colors.blueAccent : Colors.transparent,
          width: 1.5,
        ),
      ),
      child: Focus(
        focusNode: _rowNode,
        onKeyEvent: _onKey,
        child: Row(
          children: [
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onSelect,
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  child: Row(
                    children: [
                      Icon(
                        widget.icon,
                        size: 22,
                        color: widget.isCurrent
                            ? Colors.blueAccent
                            : Colors.white54,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              widget.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: widget.isCurrent
                                    ? Colors.blueAccent
                                    : Colors.white,
                                fontWeight: widget.isCurrent
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              ),
                            ),
                            Text(
                              widget.subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  color: Colors.white38, fontSize: 11),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            // 当前正在使用：蓝色对号（仅状态标识）
            if (widget.isCurrent)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 4),
                child: Icon(Icons.check_circle,
                    color: Colors.blueAccent, size: 20),
              ),
            // 行尾按钮：不参与上下遍历，只能用左右键在行内进入
            Focus(
              skipTraversal: true,
              descendantsAreTraversable: false,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < widget.actions.length; i++)
                    Container(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: _actionNodes[i].hasFocus
                              ? Colors.white70
                              : Colors.transparent,
                        ),
                      ),
                      child: IconButton(
                        focusNode: _actionNodes[i],
                        visualDensity: VisualDensity.compact,
                        iconSize: 20,
                        tooltip: widget.actions[i].tooltip,
                        icon: Icon(widget.actions[i].icon,
                            color: widget.actions[i].color),
                        onPressed: widget.actions[i].onPressed,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 4),
          ],
        ),
      ),
    );
  }
}

// ==================== 公共工具 ====================

/// 弹出局域网管理地址二维码（设置面板与底部控制面板遥控器入口共用）。
///
/// 白色圆角卡片 + 圆角模块二维码，URL 独立底色展示，
/// 「复制地址 / 关闭」两个按钮等高并排，遥控器返回键也可关闭。
Future<void> showRemoteAdminQrDialog(BuildContext context, String url) {
  return showChildDialog<void>(
    context: context,
    barrierColor: Colors.black.withOpacity(0.72),
    builder: (ctx) {
      // 手机（短边 < 600）整卡再收一档：150 的码在 411dp 宽的屏上占到
      // 36%，比标题还抢眼，用户连续两版反馈「还是太大」。112 只占约
      // 29%，码内容只是 http://ip:port 短地址、模块数少，20~30cm 内
      // 照样扫得动。中屏（电视盒）150、桌面 200
      final short = MediaQuery.of(ctx).size.shortestSide;
      final isPhone = short < 600;
      final double qrSize = isPhone ? 112 : (short < 760 ? 150 : 200);
      final double cardPad = isPhone ? 16 : 22;
      final double qrPad = isPhone ? 10 : 14;
      final double gap = isPhone ? 12 : 18;
      return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: EdgeInsets.symmetric(horizontal: isPhone ? 28 : 40),
      child: Container(
        constraints: BoxConstraints(maxWidth: isPhone ? 300 : 360),
        padding: EdgeInsets.fromLTRB(cardPad, cardPad, cardPad, isPhone ? 14 : 18),
        decoration: BoxDecoration(
          color: const Color(0xFFF7F8FA),
          borderRadius: BorderRadius.circular(isPhone ? 18 : 22),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('手机扫码管理',
                style: TextStyle(
                    color: const Color(0xFF11141B),
                    fontSize: isPhone ? 16 : 18,
                    fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            Text('手机与电脑连接同一 Wi‑Fi',
                style: TextStyle(
                    color: Colors.black45, fontSize: isPhone ? 11.5 : 13)),
            SizedBox(height: gap),
            // 二维码：白底圆角卡片内嵌圆角方块码，四周留白保证可识别
            Container(
              padding: EdgeInsets.all(qrPad),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(isPhone ? 13 : 16),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withOpacity(0.07),
                    blurRadius: 14,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: QrImageView(
                data: url,
                version: QrVersions.auto,
                size: qrSize,
                backgroundColor: Colors.white,
                padding: EdgeInsets.zero,
                eyeStyle: const QrEyeStyle(
                  eyeShape: QrEyeShape.square,
                  color: Color(0xFF141821),
                ),
                dataModuleStyle: const QrDataModuleStyle(
                  dataModuleShape: QrDataModuleShape.square,
                  color: Color(0xFF141821),
                ),
              ),
            ),
            SizedBox(height: isPhone ? 10 : 14),
            Container(
              width: double.infinity,
              padding: EdgeInsets.symmetric(
                  horizontal: 12, vertical: isPhone ? 6 : 8),
              decoration: BoxDecoration(
                color: const Color(0xFFECEEF2),
                borderRadius: BorderRadius.circular(9),
              ),
              child: SelectableText(
                url,
                textAlign: TextAlign.center,
                style: TextStyle(
                    color: const Color(0xFF333A47),
                    fontSize: isPhone ? 12.5 : 14,
                    fontWeight: FontWeight.w600),
              ),
            ),
            SizedBox(height: isPhone ? 12 : 18),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: url));
                      if (!ctx.mounted) return;
                      Navigator.pop(ctx);
                      OsdBus.show('地址已复制', icon: Icons.copy);
                    },
                    icon: Icon(Icons.copy, size: isPhone ? 16 : 18),
                    label: const Text('复制地址'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: const Color(0xFF333A47),
                      side: const BorderSide(color: Color(0xFFD2D7E0)),
                      padding: EdgeInsets.symmetric(vertical: isPhone ? 10 : 13),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(11)),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: ElevatedButton(
                    onPressed: () => Navigator.pop(ctx),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF2563EB),
                      foregroundColor: Colors.white,
                      elevation: 0,
                      padding: EdgeInsets.symmetric(vertical: isPhone ? 10 : 13),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(11)),
                    ),
                    child: const Text('关闭'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    },
  );
}

/// 是否显示地址输入框后缀的「剪贴板」按钮。
/// 仅安卓端需要：系统长按菜单在没有输入法（电视盒子/部分 ROM）时
/// 弹不出来，给一个常驻按钮。桌面端右键菜单够用，不加按钮。
bool get _showPasteButton =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

/// 应用内剪贴板历史：Flutter 读不到系统剪贴板历史，只能在前台
/// 周期性采样，记录最近复制过的文本，供粘贴按钮弹出选择
class _ClipHistory {
  static final List<String> items = <String>[];
  static Timer? _timer;
  static String? _last;

  static void ensureWatching() {
    if (_timer != null) return;
    _timer =
        Timer.periodic(const Duration(milliseconds: 1500), (_) => _sample());
    _sample();
  }

  static Future<void> _sample() async {
    try {
      final d = await Clipboard.getData(Clipboard.kTextPlain);
      final t = d?.text?.trim();
      if (t == null || t.isEmpty || t == _last) return;
      _last = t;
      items.remove(t);
      items.insert(0, t);
      if (items.length > 20) items.removeRange(20, items.length);
    } catch (_) {}
  }

  static Future<void> sampleNow() => _sample();
}

/// 地址输入框后缀的「剪贴板」按钮：弹出最近复制过的文本，点选后填入
class _PasteIconButton extends StatelessWidget {
  final TextEditingController controller;

  const _PasteIconButton(this.controller);

  Future<void> _open(BuildContext context) async {
    await _ClipHistory.sampleNow();
    final list = List<String>.from(_ClipHistory.items);
    if (list.isEmpty) {
      OsdBus.show('剪贴板是空的', icon: Icons.content_paste_off);
      return;
    }
    final picked = await showChildDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('从剪贴板选择'),
        content: SizedBox(
          width: 460,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 360),
            child: ListView.separated(
              shrinkWrap: true,
              itemCount: list.length,
              separatorBuilder: (_, __) =>
                  const Divider(color: Colors.white12, height: 1),
              itemBuilder: (_, i) => ListTile(
                dense: true,
                title: Text(
                  list[i],
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white),
                ),
                onTap: () => Navigator.pop(ctx, list[i]),
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
        ],
      ),
    );
    if (picked == null) return;
    controller.text = picked;
    controller.selection = TextSelection.collapsed(offset: picked.length);
    OsdBus.show('已粘贴', icon: Icons.content_paste);
  }

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: const Icon(Icons.content_paste, size: 20),
      tooltip: '剪贴板',
      color: Colors.white70,
      visualDensity: VisualDensity.compact,
      onPressed: () => _open(context),
    );
  }
}

/// 设置里的编辑弹窗（编辑播放列表 / 编辑 EPG）是否打开。
/// 播放页的全局按键处理据此放行：弹窗自己接管遥控器（含返回只关
/// 弹窗这一层，不再把底下的设置卡片一起关掉——2026-11-14 用户实测）
int _editDialogDepth = 0;
bool get settingsEditDialogOpen => _editDialogDepth > 0;

/// 编辑弹窗一行输入框的描述（由调用方按当前分段给）
class EditFieldSpec {
  const EditFieldSpec({
    required this.controller,
    required this.hint,
    this.suffix,
  });

  final TextEditingController controller;
  final String hint;

  /// 行尾附件（本地文件行的选文件按钮）；每次 build 重新求值
  final Widget? Function()? suffix;
}

/// 编辑弹窗的行导航游标：buildRow 用它画"当前行"的白框
class EditNavCursor {
  const EditNavCursor({
    required this.active,
    required this.btnIndex,
    this.fieldNode,
  });

  /// 遥控器光标停在这一行（且不在打字态）
  final bool active;

  /// 末行按钮排内游标（0=取消, 1=保存）
  final int btnIndex;

  /// 输入框行由弹窗创建并托管的焦点节点；OK 聚焦进入打字态
  final FocusNode? fieldNode;
}

/// 设置编辑弹窗通用骨架（编辑播放列表 / 编辑 EPG 共用）。
///
/// 遥控器操作顺序（用户定义，与设置页同一套心智）：
/// - **上下**：行间循环（分段开关 → 名称 → 地址 → 分组 → 取消/保存）
/// - **左右**：分段开关行直接切换；末行在 取消/保存 间切换；输入框行
///   聚焦后左右交给文本光标
/// - **OK**：输入框行=聚焦打字；分段行=确认进下一行；末行=执行按钮
/// - **返回**：打字态=退出打字回行导航；否则**只关本弹窗**
///
/// 按键走 HardwareKeyboard 通道（设置页/电台弹窗同款，实测在这台
/// 机器上可靠；Focus.onKeyEvent 通道实测收不到）。
class RemoteEditDialog extends StatefulWidget {
  const RemoteEditDialog({
    super.key,
    required this.title,
    required this.fields,
    required this.actions,
    this.segments,
    this.initialSeg = 0,
    this.onSegChanged,
  });

  final String title;

  /// 顶部分段开关（网络地址/本地文件）；为 null 则没有这一行
  final List<String>? segments;
  final int initialSeg;
  final ValueChanged<int>? onSegChanged;

  /// 输入框行：按当前分段给（分段切换时整列重建）
  final List<EditFieldSpec> Function(int seg) fields;

  /// 末行按钮（取消 / 保存）
  final List<(String, VoidCallback)> actions;

  @override
  State<RemoteEditDialog> createState() => _RemoteEditDialogState();
}

class _RemoteEditDialogState extends State<RemoteEditDialog> {
  late int _seg = widget.initialSeg;
  bool get _hasSeg => widget.segments != null && widget.segments!.isNotEmpty;

  /// 行数 = 分段行(0/1) + 输入框行们 + 末行按钮排
  int get _fieldRows => widget.fields(_seg).length;
  int get _rowCount => (_hasSeg ? 1 : 0) + _fieldRows + 1;
  int _row = 0;

  /// 末行按钮游标：默认落在「保存」上（保存是高频动作，取消有返回键兜底）
  int _btn = 1;

  final Map<int, FocusNode> _fieldNodes = {};

  FocusNode _node(int row) => _fieldNodes.putIfAbsent(
      row, () => FocusNode(debugLabel: 'editDlg:row$row'));

  @override
  void initState() {
    super.initState();
    _editDialogDepth++;
    HardwareKeyboard.instance.addHandler(_onHardwareKey);
  }

  @override
  void dispose() {
    _editDialogDepth--;
    HardwareKeyboard.instance.removeHandler(_onHardwareKey);
    for (final n in _fieldNodes.values) {
      n.dispose();
    }
    super.dispose();
  }

  bool _isField(int row) => row >= (_hasSeg ? 1 : 0) && row < _rowCount - 1;

  /// 是否正处于"往输入框里打字"的状态（鼠标点进输入框也算）
  bool get _typing {
    if (!_isField(_row)) return false;
    return _node(_row).hasFocus;
  }

  bool _onHardwareKey(KeyEvent event) {
    if (!mounted) return false;
    // 上层还有别的弹窗（比如从这里再弹文件选择器）：按键归它
    if (!(ModalRoute.of(context)?.isCurrent ?? false)) return false;
    final k = event.logicalKey;
    final isDown = event is KeyDownEvent;

    // 返回/菜单：打字态=退出打字回行导航；否则只关本弹窗
    if (k == LogicalKeyboardKey.escape ||
        k == LogicalKeyboardKey.goBack ||
        k == LogicalKeyboardKey.contextMenu) {
      if (!isDown) return true;
      if (_typing) {
        _node(_row).unfocus();
        setState(() {});
        return true;
      }
      Navigator.pop(context);
      return true;
    }

    // 打字态：OK/回车=提交回行导航；其余（字母、方向、组词）全给输入框
    if (_typing) {
      if (isDown &&
          (k == LogicalKeyboardKey.enter ||
              k == LogicalKeyboardKey.numpadEnter ||
              k == LogicalKeyboardKey.select ||
              k == LogicalKeyboardKey.gameButtonA)) {
        _node(_row).unfocus();
        setState(() => _row = (_row + 1) % _rowCount);
        return true;
      }
      return false;
    }

    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return false;

    if (k == LogicalKeyboardKey.arrowUp || k == LogicalKeyboardKey.arrowDown) {
      final d = k == LogicalKeyboardKey.arrowUp ? -1 : 1;
      setState(() => _row = (_row + d + _rowCount) % _rowCount);
      return true;
    }
    if (k == LogicalKeyboardKey.arrowLeft ||
        k == LogicalKeyboardKey.arrowRight) {
      final d = k == LogicalKeyboardKey.arrowLeft ? -1 : 1;
      final lastRow = _rowCount - 1;
      if (_hasSeg && _row == 0) {
        // 分段开关：左右直接切换（用户定义的"左右调最上边"）
        final n = widget.segments!.length;
        setState(() {
          _seg = (_seg + d + n) % n;
          _row = 0;
        });
        widget.onSegChanged?.call(_seg);
        return true;
      }
      if (_row == lastRow) {
        // 按钮排：左右换 取消/保存
        setState(() => _btn = (_btn + d + 2) % 2);
        return true;
      }
      return true; // 输入框行导航态：吞掉防穿透
    }
    if (k == LogicalKeyboardKey.select ||
        k == LogicalKeyboardKey.enter ||
        k == LogicalKeyboardKey.numpadEnter ||
        k == LogicalKeyboardKey.gameButtonA ||
        k == LogicalKeyboardKey.space) {
      if (!isDown) return true;
      if (_isField(_row)) {
        // OK 进输入框打字
        _node(_row).requestFocus();
        setState(() {});
        return true;
      }
      if (_hasSeg && _row == 0) {
        // 分段行 OK=确认，进下一行
        setState(() => _row = 1 % _rowCount);
        return true;
      }
      // 末行按钮排 OK=执行
      final acts = widget.actions;
      if (acts.isNotEmpty) {
        acts[_btn.clamp(0, acts.length - 1)].$2();
      }
      return true;
    }
    return false;
  }

  /// 当前行光标描边（导航态下白框标识停在哪一行）
  BoxDecoration _rowRing(bool active) => BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: active ? Colors.white : Colors.transparent,
          width: active ? 2 : 0,
        ),
      );

  @override
  Widget build(BuildContext context) {
    final fields = widget.fields(_seg);
    final lastRow = _rowCount - 1;
    final children = <Widget>[];

    var row = 0;
    if (_hasSeg) {
      final r = row;
      children.add(Container(
        decoration: _rowRing(_row == r),
        padding: const EdgeInsets.all(2),
        child: SegmentedButton<int>(
          segments: [
            for (var i = 0; i < widget.segments!.length; i++)
              ButtonSegment(value: i, label: Text(widget.segments![i])),
          ],
          selected: {_seg},
          onSelectionChanged: (s) {
            setState(() => _seg = s.first);
            widget.onSegChanged?.call(_seg);
          },
        ),
      ));
      row++;
    }

    for (var i = 0; i < fields.length; i++) {
      final spec = fields[i];
      final r = row;
      children.add(Container(
        decoration: _rowRing(_row == r),
        padding: const EdgeInsets.all(2),
        child: ImeSafeTextField(
          controller: spec.controller,
          focusNode: _node(r),
          style: const TextStyle(color: Colors.white),
          decoration: _inputDecoration(spec.hint)
              .copyWith(suffixIcon: spec.suffix?.call()),
        ),
      ));
      if (i < fields.length - 1) {
        children.add(const SizedBox(height: 8));
      }
      row++;
    }

    children.add(const SizedBox(height: 10));
    children.add(Container(
      decoration: _rowRing(_row == lastRow),
      padding: const EdgeInsets.all(2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          for (var i = 0; i < widget.actions.length; i++) ...[
            if (i > 0) const SizedBox(width: 8),
            _actionButton(widget.actions[i].$1, i, widget.actions[i].$2),
          ],
        ],
      ),
    ));

    return AlertDialog(
      backgroundColor: AppColors.overlaySolid,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: AppColors.stroke),
      ),
      title: Text(widget.title,
          style: const TextStyle(color: AppColors.textPrimary, fontSize: 16)),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: children,
        ),
      ),
    );
  }

  Widget _actionButton(String label, int index, VoidCallback onTap) {
    final focused = _row == _rowCount - 1 && _btn == index;
    final primary = index == 1; // 保存=主按钮
    return GestureDetector(
      onTap: () {
        setState(() {
          _row = _rowCount - 1;
          _btn = index;
        });
        onTap();
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 9),
        decoration: BoxDecoration(
          color: primary
              ? AppColors.accent.withValues(alpha: focused ? 0.30 : 0.18)
              : Colors.white.withValues(alpha: 0.04),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: focused
                ? Colors.white
                : (primary ? AppColors.accent : AppColors.stroke),
            width: focused ? 2 : 1,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: primary ? Colors.white : AppColors.textSecondary,
            fontSize: 13.5,
            fontWeight: primary ? FontWeight.w600 : FontWeight.normal,
          ),
        ),
      ),
    );
  }
}

InputDecoration _inputDecoration(String hint,
    [TextEditingController? pasteTarget]) {
  return InputDecoration(
    hintText: hint,
    hintStyle: const TextStyle(color: Colors.white38),
    filled: true,
    fillColor: Colors.white10,
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(8),
      borderSide: BorderSide.none,
    ),
    contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
    // 剪贴板按钮仅安卓端显示（桌面端用右键菜单）
    suffixIcon: (pasteTarget == null || !_showPasteButton)
        ? null
        : _PasteIconButton(pasteTarget),
  );
}

/// 换台跳过入口：自己管加载与刷新（关键词增删后要更新副标题）
class _BlacklistRow extends StatefulWidget {
  const _BlacklistRow();

  @override
  State<_BlacklistRow> createState() => _BlacklistRowState();
}

class _BlacklistRowState extends State<_BlacklistRow> {
  @override
  void initState() {
    super.initState();
    ChannelBlacklist.ensure().then((_) {
      if (mounted) setState(() {});
    });
  }

  Future<void> _open() async {
    await ChannelBlacklist.ensure();
    if (!mounted) return;
    await showChildDialog<void>(
      context: context,
      barrierColor: AppColors.scrim,
      builder: (_) => const _BlacklistDialog(),
    );
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final keys = ChannelBlacklist.keywords;
    return ListTile(
      leading: const Icon(Icons.block, color: Colors.white70),
      title: const Text('换台跳过',
          style: TextStyle(color: Colors.white, fontSize: 15)),
      subtitle: Text(
        keys.isEmpty
            ? '未设置：上下换台会依次停在每个频道'
            : '已跳过 ${keys.length} 个关键词：${keys.join('、')}',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(color: Colors.white54, fontSize: 12),
      ),
      trailing:
          const Icon(Icons.chevron_right, color: Colors.white38, size: 20),
      onTap: _open,
    );
  }
}

/// 换台跳过的关键词管理（方案 12.3 第一档）
class _BlacklistDialog extends StatefulWidget {
  const _BlacklistDialog();

  @override
  State<_BlacklistDialog> createState() => _BlacklistDialogState();
}

class _BlacklistDialogState extends State<_BlacklistDialog> {
  final TextEditingController _ctl = TextEditingController();

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    final k = _ctl.text.trim();
    if (k.isEmpty) return;
    await ChannelBlacklist.add(k);
    _ctl.clear();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final keys = ChannelBlacklist.keywords;
    return AlertDialog(
      backgroundColor: AppColors.overlay,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: AppColors.stroke),
      ),
      title: const Text('换台跳过',
          style: TextStyle(color: AppColors.textPrimary, fontSize: 16)),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '命中关键词的频道/电台，上下换台时自动跳过。'
              '列表里仍然可见，手动点播不受影响。',
              style: TextStyle(
                  color: AppColors.textTertiary, fontSize: 12, height: 1.5),
            ),
            const SizedBox(height: 12),
            if (keys.isEmpty)
              const Text('还没有屏蔽词',
                  style:
                      TextStyle(color: AppColors.textTertiary, fontSize: 12.5))
            else
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final k in keys)
                    Chip(
                      label: Text(k,
                          style: const TextStyle(
                              color: AppColors.textPrimary, fontSize: 12)),
                      backgroundColor: Colors.white.withValues(alpha: 0.06),
                      side: const BorderSide(color: AppColors.stroke),
                      deleteIconColor: AppColors.textTertiary,
                      onDeleted: () async {
                        await ChannelBlacklist.remove(k);
                        if (mounted) setState(() {});
                      },
                    ),
                ],
              ),
            const SizedBox(height: 14),
            _ImeSafeTextField(
              controller: _ctl,
              style:
                  const TextStyle(color: AppColors.textPrimary, fontSize: 13.5),
              onSubmitted: (_) => _add(),
              decoration: InputDecoration(
                hintText: '关键词，如「购物」「测试」「戏曲」',
                hintStyle: const TextStyle(
                    color: AppColors.textTertiary, fontSize: 12.5),
                isDense: true,
                filled: true,
                fillColor: Colors.white.withValues(alpha: 0.05),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(color: AppColors.stroke),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(color: AppColors.stroke),
                ),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.add_circle_outline,
                      size: 18, color: AppColors.textSecondary),
                  onPressed: _add,
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

class _BuiltinListConfig {
  final IconData icon;
  final String title;
  final String desc;
  final String sourceId;
  final Future<int> Function(SourceManager sm) loadDays;
  final Future<DateTime?> Function(SourceManager sm) loadAt;
  final Future<int> Function(SourceManager sm) loadCount;
  final Future<void> Function(SourceManager sm, int days) saveDays;
  final Future<(bool, String)> Function(SourceManager sm) update;
  final Future<void> Function(SourceManager sm)? restore;
  final String restoreLabel;

  /// 是否做「流可用性检测」：电台是直连流，会随上游下架失效；
  /// 央视频道走网页播放、页面地址长期有效，没有探流的概念
  final bool canProbe;
  const _BuiltinListConfig({
    required this.icon,
    required this.title,
    required this.desc,
    required this.sourceId,
    required this.loadDays,
    required this.loadAt,
    required this.loadCount,
    required this.saveDays,
    required this.update,
    this.restore,
    this.restoreLabel = '',
    this.canProbe = false,
  });
}

/// 内置节目单（EPG）更新状态。
///
/// 自动刷新是静默的：成功时日期会变，失败时日期一直停在旧值，
/// 用户分不清「没到期」和「一直失败」。这里显示上次成功更新时间、
/// 节目条数、最近一次失败原因，并提供手动更新入口。
class _BuiltinEpgStatus extends StatefulWidget {
  const _BuiltinEpgStatus();

  @override
  State<_BuiltinEpgStatus> createState() => _BuiltinEpgStatusState();
}

class _BuiltinEpgStatusState extends State<_BuiltinEpgStatus> {
  DateTime? _at;
  int _count = 0;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final at = await BuiltinEpg.fetchedAt();
    final count = await BuiltinEpg.programCount();
    if (!mounted) return;
    setState(() {
      _at = at;
      _count = count;
    });
  }

  String get _atText {
    final at = _at;
    if (at == null) return '从未更新（无内置节目单）';
    String two(int v) => v.toString().padLeft(2, '0');
    return '${at.year}-${two(at.month)}-${two(at.day)} '
        '${two(at.hour)}:${two(at.minute)}';
  }

  Future<void> _refresh() async {
    if (_busy) return;
    setState(() => _busy = true);
    // 走 controller：它会顺带让 EPG 缓存失效并重载当前节目单，
    // 只调 BuiltinEpg.refresh 会出现「缓存已更新、界面还是旧节目」
    await context.read<PlayerController>().updateBuiltinEpg();
    if (!mounted) return;
    setState(() => _busy = false);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.event_note, size: 16, color: Colors.white60),
              const SizedBox(width: 8),
              const Text('内置节目单',
                  style: TextStyle(
                      color: Colors.white,
                      fontSize: 14,
                      fontWeight: FontWeight.w600)),
              const Spacer(),
              Text('$_count 条节目',
                  style:
                      const TextStyle(color: Colors.white38, fontSize: 12)),
            ],
          ),
          const SizedBox(height: 6),
          const Text(
            '内置节目单（央视网今天+明天）每天到期自动刷新；'
            '只影响内置央视频道，不影响上面导入的其它 EPG 源。',
            style: TextStyle(
                color: Colors.white38, fontSize: 11.5, height: 1.5),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              const Text('节目单更新时间：',
                  style: TextStyle(color: Colors.white54, fontSize: 12.5)),
              Text(_atText,
                  style:
                      const TextStyle(color: Colors.white70, fontSize: 12.5)),
              const Spacer(),
              TextButton.icon(
                onPressed: _busy ? null : _refresh,
                icon: _busy
                    ? const SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.sync, size: 16),
                label: Text(_busy ? '更新中…' : '立即更新',
                    style: const TextStyle(fontSize: 12.5)),
              ),
            ],
          ),
          if ((BuiltinEpg.lastAutoUpdateError ?? '').isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              '上次自动更新失败：${BuiltinEpg.lastAutoUpdateError}',
              style: const TextStyle(
                  color: Color(0xFFFFB74D), fontSize: 11.5, height: 1.4),
            ),
          ],
        ],
      ),
    );
  }
}

/// 内置清单（央视频道 / 电台精选）· 更新区。
///
/// 网页型频道（webview://）的页面地址长期有效，会变的是「有哪些台」；
/// 电台同理。所以出厂清单支持远程更新：出厂 asset 兜底 → 到期后台拉
/// 远程 m3u → 存本地缓存。这里只做展示与手动触发，真正的定时在启动时跑。
class _BuiltinUpdateSection extends StatefulWidget {
  final _BuiltinListConfig config;

  /// 「立即检查更新」按钮的焦点节点：上一行列表按右直接落过来
  final FocusNode? ctaFocusNode;

  const _BuiltinUpdateSection(this.config, {this.ctaFocusNode});

  static final cctv = _BuiltinListConfig(
    icon: Icons.live_tv,
    title: '内置央视频道',
    desc: '央视网 + 央视频免费直播页，走内置网页播放，不解析流地址，'
        '不会因签名过期失效；站点改版或新增频道时更新清单即可。',
    sourceId: PlaylistSource.builtinCctvId,
    loadDays: (sm) => sm.getBuiltinCctvIntervalDays(),
    loadAt: (sm) => sm.getBuiltinCctvFetchedAt(),
    loadCount: (sm) => sm.builtinCctvChannelCount(),
    saveDays: (sm, d) => sm.setBuiltinCctvIntervalDays(d),
    update: (sm) => sm.updateBuiltinCctv(force: true),
    restore: (sm) => sm.restoreBuiltinCctv(),
    restoreLabel: '恢复「内置央视频道」源',
  );

  static final radio = _BuiltinListConfig(
    icon: Icons.radio,
    title: '内置电台精选',
    desc: '电视伴音 / 央广 / 省市台 / 音乐 / 故事，出厂 asset 兜底；'
        '电台频率调整或新增台时更新清单即可，正在收听会自动换用新清单。',
    sourceId: PlaylistSource.builtinRadioId,
    loadDays: (sm) => sm.getBuiltinRadioIntervalDays(),
    loadAt: (sm) => sm.getBuiltinRadioFetchedAt(),
    loadCount: (sm) => sm.builtinRadioStationCount(),
    saveDays: (sm, d) => sm.setBuiltinRadioIntervalDays(d),
    update: (sm) => sm.updateBuiltinRadio(force: true),
    canProbe: true,
  );

  @override
  State<_BuiltinUpdateSection> createState() => _BuiltinUpdateSectionState();
}

class _BuiltinUpdateSectionState extends State<_BuiltinUpdateSection> {
  int _days = 7;
  DateTime? _at;
  int _count = 0;
  bool _busy = false;
  // 流检测统计（仅 canProbe 的区块用）
  int _probeAlive = 0;
  int _probeDead = 0;
  int _probeUnknown = 0;
  DateTime? _probeAt;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final sm = context.read<PlayerController>().sourceManager;
    final cfg = widget.config;
    final days = await cfg.loadDays(sm);
    final at = await cfg.loadAt(sm);
    final count = await cfg.loadCount(sm);
    // 流检测统计：取全量（含已隐藏的台），否则隐藏后统计会假性全绿
    var alive = 0, dead = 0, unknown = 0;
    if (cfg.canProbe) {
      final cats = await RadioCatalog.builtinRawCategories();
      final chs = <Channel>[
        for (final c in cats) ...c.channels,
      ];
      (alive, dead, unknown) = StreamProbe.summarize(chs);
    }
    if (!mounted) return;
    setState(() {
      _days = days;
      _at = at;
      _count = count;
      _probeAlive = alive;
      _probeDead = dead;
      _probeUnknown = unknown;
      _probeAt = StreamProbe.lastProbedAt();
    });
  }

  String get _atText {
    final at = _at;
    if (at == null) return '从未更新（当前用出厂清单）';
    String two(int v) => v.toString().padLeft(2, '0');
    return '${at.year}-${two(at.month)}-${two(at.day)} '
        '${two(at.hour)}:${two(at.minute)}';
  }

  String get _probeAtText {
    final at = _probeAt;
    if (at == null) return '未检测';
    String two(int v) => v.toString().padLeft(2, '0');
    return '${at.year}-${two(at.month)}-${two(at.day)} '
        '${two(at.hour)}:${two(at.minute)}';
  }

  Future<void> _update() async {
    if (_busy) return;
    setState(() => _busy = true);
    final c = context.read<PlayerController>();
    final (ok, msg) = await widget.config.update(c.sourceManager);
    if (widget.config.sourceId == PlaylistSource.builtinRadioId) {
      // 手动更新同样刷新「上次失败原因」，成功后旧提示要消失
      SourceManager.lastRadioUpdateError = ok ? null : msg;
    }
    if (!mounted) return;
    setState(() => _busy = false);
    await _load();
    OsdBus.show(msg, icon: ok ? Icons.check_circle : Icons.error_outline);
    if (ok) {
      // 电台清单更新：只重建电台目录（它读的就是这份缓存）；
      // 电视源更新：当前正在用才重建电视列表
      if (widget.config.sourceId == PlaylistSource.builtinRadioId) {
        RadioCatalog.invalidate();
        await c.reloadRadioCatalog();
        // 新清单里的台都没探过：后台补一轮（不阻塞这里的「检查中」）
        unawaited(c.probeBuiltinStreamsAfterUpdate().then((_) {
          if (mounted) _load();
        }));
      } else if (c.sourceManager.currentPlaylistId == widget.config.sourceId) {
        await c.refreshChannels();
      }
    }
  }

  /// 手动检测：逐路探内置电台流，完成后按新结果重建列表
  Future<void> _probe() async {
    if (_busy) return;
    setState(() => _busy = true);
    final c = context.read<PlayerController>();
    final (n, alive, bad) = await c.probeBuiltinStreams(force: true);
    if (!mounted) return;
    setState(() => _busy = false);
    await _load();
    OsdBus.show(
      n == 0 ? '暂无可检测的频道' : '$n 路检测完成：$alive 可用，$bad 不可用',
      icon: Icons.network_check,
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<PlayerController>();
    final cfg = widget.config;
    final hasSource =
        c.sourceManager.playlists.any((p) => p.id == cfg.sourceId);
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(cfg.icon, size: 16, color: Colors.white60),
              const SizedBox(width: 8),
              Text(cfg.title,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 14,
                      fontWeight: FontWeight.w600)),
              const Spacer(),
              Text('$_count 个台',
                  style: const TextStyle(color: Colors.white38, fontSize: 12)),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            cfg.desc,
            style: const TextStyle(
                color: Colors.white38, fontSize: 11.5, height: 1.5),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              const Text('清单更新时间：',
                  style: TextStyle(color: Colors.white54, fontSize: 12.5)),
              Text(_atText,
                  style:
                      const TextStyle(color: Colors.white70, fontSize: 12.5)),
            ],
          ),
          // 自动更新失败原因：以前失败是静默的，用户只看到日期不动
          if (cfg.sourceId == PlaylistSource.builtinRadioId &&
              (SourceManager.lastRadioUpdateError ?? '').isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              '上次自动更新失败：${SourceManager.lastRadioUpdateError}',
              style: const TextStyle(
                  color: Color(0xFFFFB74D), fontSize: 11.5, height: 1.4),
            ),
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              const Text('自动检查：',
                  style: TextStyle(color: Colors.white54, fontSize: 12.5)),
              const SizedBox(width: 6),
              DropdownButton<int>(
                value: _days,
                dropdownColor: const Color(0xFF1B1D22),
                underline: const SizedBox.shrink(),
                style: const TextStyle(color: Colors.white, fontSize: 12.5),
                items: const [
                  DropdownMenuItem(value: 0, child: Text('关闭')),
                  DropdownMenuItem(value: 7, child: Text('每周')),
                  DropdownMenuItem(value: 30, child: Text('每月')),
                ],
                onChanged: (v) async {
                  if (v == null) return;
                  await cfg.saveDays(c.sourceManager, v);
                  if (!mounted) return;
                  setState(() => _days = v);
                },
              ),
              const Spacer(),
              TextButton.icon(
                focusNode: widget.ctaFocusNode,
                onPressed: _busy ? null : _update,
                icon: _busy
                    ? const SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.sync, size: 16),
                label: Text(_busy ? '检查中…' : '立即检查更新',
                    style: const TextStyle(fontSize: 12.5)),
              ),
            ],
          ),
          if (cfg.canProbe) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                const Text('隐藏检测为不可用的台',
                    style: TextStyle(color: Colors.white54, fontSize: 12.5)),
                const Spacer(),
                Switch(
                  value: c.hideUnavailableChannels,
                  activeColor: Colors.blueAccent,
                  onChanged: (v) => c.setHideUnavailableChannels(v),
                ),
              ],
            ),
            Text(
              '连续两次不通先从列表隐藏，清单里仍保留着；隐藏期间每 12 小时'
              '自动复检一次，哪天又能播了就自动回到列表，不会永久消失。'
              '上次检测：${_probeAt == null ? '未检测' : _probeAtText}'
              '（可用 $_probeAlive 路'
              '${_probeDead > 0 ? '，不可用 $_probeDead 路' : ''}'
              '${_probeUnknown > 0 ? '，待检测 $_probeUnknown 路' : ''}）',
              style: const TextStyle(
                  color: Colors.white38, fontSize: 11.5, height: 1.5),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _busy ? null : _probe,
                icon: const Icon(Icons.network_check, size: 16),
                label: const Text('检测可用性',
                    style: TextStyle(fontSize: 12.5)),
              ),
            ),
          ],
          if (!hasSource && cfg.restore != null)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () async {
                  await cfg.restore!(c.sourceManager);
                  if (!mounted) return;
                  await _load();
                },
                icon: const Icon(Icons.restore, size: 16),
                label: Text(cfg.restoreLabel,
                    style: const TextStyle(fontSize: 12.5)),
              ),
            ),
        ],
      ),
    );
  }
}

/// 安卓 13+ 通知权限状态行（设置 → 系统）。
///
/// 电台的后台控制全靠通知栏/锁屏那张卡片；POST_NOTIFICATIONS 没给，
/// 前台服务照跑但系统把通知吞掉，用户看到「后台播着、却没法切台」。
/// 这里把状态摆明，点一下先走系统申请框，被拒过就跳本应用通知设置。
class _NotifPermissionTile extends StatefulWidget {
  const _NotifPermissionTile();

  @override
  State<_NotifPermissionTile> createState() => _NotifPermissionTileState();
}

class _NotifPermissionTileState extends State<_NotifPermissionTile> {
  bool? _granted; // null = 查询中
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    final v = await notifGranted();
    if (mounted) setState(() => _granted = v);
  }

  Future<void> _ask() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      var ok = await notifGranted();
      if (!ok) ok = await requestNotif();
      // 系统框只弹一次；用户拒绝过之后只能去系统设置里手动开
      if (!ok) await openNotifSettings();
      await _refresh();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final granted = _granted;
    return ListTile(
      leading: Icon(
        granted == true
            ? Icons.notifications_active
            : Icons.notifications_off_outlined,
        color: granted == true ? Colors.greenAccent : Colors.orangeAccent,
      ),
      title: const Text('通知栏卡片权限',
          style: TextStyle(color: Colors.white, fontSize: 15)),
      subtitle: Text(
        granted == null
            ? '正在查询…'
            : granted
                ? '已开启：电台在后台时，通知栏与锁屏可以切台/暂停'
                : '未开启：安卓 13+ 必须授权，否则后台听电台看不到控制卡片',
        style: const TextStyle(color: Colors.white54, fontSize: 12),
      ),
      trailing: _busy
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : TextButton(
              onPressed: granted == true ? null : _ask,
              child: Text(granted == true ? '已开启' : '去开启'),
            ),
      onTap: granted == true ? null : _ask,
    );
  }
}
