import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/channel.dart';
import '../models/playlist_source.dart';
import '../core/theme/app_colors.dart';
import '../core/widgets/channel_badge.dart';
import '../services/osd_bus.dart';
import '../services/player_controller.dart';
import '../core/theme/app_typography.dart';
import 'radio_search_dialog.dart';
import 'scaled_panel.dart';

/// 左侧两级抽屉式频道面板
/// 第一级：频道分类列表
/// 第二级：选中分类下的频道列表
class LeftChannelDrawer extends StatefulWidget {
  final bool isOpen;
  final VoidCallback onClose;

  /// 鼠标悬停在面板上/移出面板（悬停期间不自动隐藏）
  final VoidCallback? onHoverEnter;
  final VoidCallback? onHoverExit;
  final VoidCallback? onHoverMove;

  /// 点击频道后回调（用于重置光标隐藏定时器等）
  final VoidCallback? onChannelTap;

  /// 空列表时「去设置添加」按钮回调
  final VoidCallback? onOpenSettings;

  /// 由播放页注入：OK 键此刻是否仍被物理按住。
  ///
  /// 电视盒子抬起边沿丢失时，抽屉「长按 OK 收藏」的 800ms 定时器到点
  /// 无法区分「还在按住（真长按 → 收藏）」还是「已松手但抬起没来
  /// （短按 → 播放）」。没有这个判据，点一下 OK 也会被当成长按收藏。
  final bool Function()? okStillHeld;

  const LeftChannelDrawer({
    super.key,
    required this.isOpen,
    required this.onClose,
    this.onHoverEnter,
    this.onHoverExit,
    this.onHoverMove,
    this.onChannelTap,
    this.onOpenSettings,
    this.okStillHeld,
  });

  @override
  State<LeftChannelDrawer> createState() => LeftChannelDrawerState();
}

class LeftChannelDrawerState extends State<LeftChannelDrawer> {
  /// 收藏场景虚拟分类 ID 前缀（不与真实源分类冲突）：
  /// 场景制收藏（方案 12.3）后每个场景一个 L1 条目，id = 前缀 + 场景名
  static const String _favCatPrefix = '::fav::';
  static bool _isFavCat(String id) => id.startsWith(_favCatPrefix);
  static String _sceneOfCat(String id) => id.substring(_favCatPrefix.length);

  /// 启动后首次打开抽屉的定位是否已完成。仅这一次允许「当前频道在
  /// 收藏夹就定位到收藏夹」（启动恢复场景）；此后用户在普通分类里
  /// 点击恰好被收藏的频道，列表不得自动跳到收藏夹
  bool _startupFavLocated = false;

  /// 0=电视 1=电台（电台标签的内容跨源：内置精选 + 我的电台）
  int _mediaTab = 0;

  /// 上次打开抽屉时正在播的频道 id：用于判断"要不要跟着当前播放切标签"
  String? _lastOpenChannelId;

  ChannelCategory? _selectedCategory;
  final ScrollController _categoryScroll = ScrollController();
  final ScrollController _channelScroll = ScrollController();

  /// 遥控器/键盘导航的当前选中索引（与鼠标点击的 isCurrent 播放中区分）
  int _kbCategoryIndex = 0;
  int _kbChannelIndex = 0;

  /// 焦点是否停在顶部「电视 / 电台」胶囊上。
  /// 分类列表按到最顶再按上即跳到这里；此时左/右/OK 切换两个标签，
  /// 按下回到分类列表（用户反馈：想切电台却上不去、跳不到顶上）
  bool _kbTabFocused = false;

  /// OK 长按收藏：按下边沿启动计时，800ms 内抬起=播放，超时=收藏/取消收藏
  Timer? _okLongTimer;
  bool _okLongFired = false;

  /// 第一级按 OK 进入分类后，要吃掉这一次按键的"抬起"边沿。
  ///
  /// 遥控器一次 OK = 按下 + 抬起两个事件。按下时还在分类列表，于是进入
  /// 下一级；抬起时 _selectedCategory 已经非空，事件落进第二级的
  /// 「短按抬起 = 播放」分支，结果刚进分类就把第一条频道播了
  /// （用户反馈：框选在顶上是对的，但直接就播放第一个了）。
  bool _swallowOkUp = false;

  /// 上次触发播放的时间，用于播放内核重建期间的防抖
  DateTime? _lastPlayAt;

  /// 频道条目的 GlobalKey，用于 ensureVisible 精准定位
  /// （替代固定 itemHeight 的手算，避免长频道名换行导致高度不一致）
  final Map<int, GlobalKey> _channelKeys = <int, GlobalKey>{};
  final Map<int, GlobalKey> _categoryKeys = <int, GlobalKey>{};

  /// 各频道「正在播」节目名缓存。EPG 匹配要遍历整张频道表，
  /// 列表滚动会反复构建条目，缓存 60 秒复用一次结果即可
  final Map<String, String> _nowTitleCache = <String, String>{};
  DateTime _nowTitleCacheAt = DateTime.now();

  /// 设计稿宽度（面板内容按此尺寸设计，缩放交给 ScaledPanel）
  static const double _designWidth = 320;

  @override
  void dispose() {
    _categoryScroll.dispose();
    _channelScroll.dispose();
    _okLongTimer?.cancel();
    super.dispose();
  }

  /// 当前标签下的分类源：电视=当前节目源，电台=内置精选+我的电台
  List<ChannelCategory> _catsOf(PlayerController controller) =>
      _mediaTab == 0 ? controller.categories : controller.radioCategories;

  /// 当前标签下的收藏（全部场景并集；电视/电台分开看，避免一列混两样）
  List<Channel> _favsOf(PlayerController controller) {
    final all = controller.buildFavoriteChannels();
    if (_mediaTab == 0) return all.where((e) => !e.isRadio).toList();
    return all.where((e) => e.isRadio).toList();
  }

  /// 各收藏场景的虚拟分类（电视/电台按标签过滤）。
  /// 非空场景都显示；当前场景（收藏落点）即使为空也显示，
  /// 否则新建的场景没有入口可进
  List<ChannelCategory> _favCatsOf(PlayerController controller) {
    final out = <ChannelCategory>[];
    for (final scene in controller.sceneNames) {
      final chans = controller
          .buildSceneChannels(scene)
          .where((e) => _mediaTab == 0 ? !e.isRadio : e.isRadio)
          .toList();
      if (chans.isEmpty && scene != controller.activeSceneName) continue;
      out.add(ChannelCategory(
          id: '$_favCatPrefix$scene', name: scene, channels: chans));
    }
    return out;
  }

  /// 第一级列表：收藏场景（非空的）排在最前，其后为真实分类
  List<ChannelCategory> _l1Categories(PlayerController controller) =>
      [..._favCatsOf(controller), ..._catsOf(controller)];

  /// 分类下实际展示的频道列表（收藏场景每次现算：收藏变化立即生效）
  List<Channel> _channelsOf(PlayerController controller, ChannelCategory cat) {
    if (!_isFavCat(cat.id)) return cat.channels;
    final scene = _sceneOfCat(cat.id);
    return controller
        .buildSceneChannels(scene)
        .where((e) => _mediaTab == 0 ? !e.isRadio : e.isRadio)
        .toList();
  }

  /// 收藏/取消收藏并提示（鼠标点星标或遥控器长按 OK）
  Future<void> _toggleFavorite(Channel ch) async {
    final c = context.read<PlayerController>();
    final nowFav = await c.toggleFavoriteChannel(ch.id);
    final scene = c.activeSceneName;
    final name = c.displayTitle(ch);
    OsdBus.show(
      nowFav ? '已收藏到〈$scene〉：$name' : '已取消收藏：$name',
      icon: Icons.star,
    );
  }

  /// 播放键盘高亮选中的频道（短按 OK / 抬起丢失兜底）。
  ///
  /// 抽出来复用：正常抬起在 [handleRemoteKey] 里播；电视端抬起丢失时，
  /// 长按收藏定时器到点发现已松手，也走这里播，避免「点一下 OK 变收藏」。
  void _playKeyboardChannel(PlayerController controller, List<Channel> channels) {
    // 播放内核重建期间防抖：连按 OK 只执行一次，避免频道乱跳
    if (_lastPlayAt != null &&
        DateTime.now().difference(_lastPlayAt!) <
            const Duration(milliseconds: 800)) {
      return;
    }
    // 索引边界检查：EPG/频道列表刷新可能导致数组长度变化
    final idx = _kbChannelIndex.clamp(0, channels.length - 1);
    _lastPlayAt = DateTime.now();
    final channel = channels[idx];
    controller.playChannel(channel);
    widget.onChannelTap?.call();
    widget.onClose();
  }

  /// 频道正在播出的节目名。命中缓存直接返回；空结果不缓存，
  /// 便于 EPG 异步加载完成后下一次构建即可显示
  String _nowTitleFor(PlayerController controller, Channel channel) {
    final now = DateTime.now();
    if (now.difference(_nowTitleCacheAt) > const Duration(seconds: 60)) {
      _nowTitleCache.clear();
      _nowTitleCacheAt = now;
    }
    final cached = _nowTitleCache[channel.id];
    if (cached != null) return cached;
    final title = controller.currentProgramTitleFor(channel);
    if (title.isNotEmpty) _nowTitleCache[channel.id] = title;
    return title;
  }

  @override
  void didUpdateWidget(covariant LeftChannelDrawer oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 打开时直接定位到当前播放频道所在分类，并滚动到当前频道
    if (!oldWidget.isOpen && widget.isOpen) {
      // 节目可能已切换，重新取「正在播」节目名
      _nowTitleCache.clear();
      _nowTitleCacheAt = DateTime.now();
      // 清空 GlobalKey 映射：切换分类/频道列表刷新后，
      // 旧索引的 key 可能已失效，需重建
      _channelKeys.clear();
      _categoryKeys.clear();
      final controller = context.read<PlayerController>();
      final cur = controller.currentChannel;
      // 跟着"正在播的那类"切标签；只在频道变了时切，
      // 否则用户手动翻到电台、关掉再开会又被拽回电视
      if (cur != null && cur.id != _lastOpenChannelId) {
        final wantTab = cur.isRadio ? 1 : 0;
        if (wantTab != _mediaTab) {
          _mediaTab = wantTab;
          _selectedCategory = null;
          _kbCategoryIndex = 0;
          _kbChannelIndex = 0;
        }
      }
      _lastOpenChannelId = cur?.id;
      // 每次打开都从分类列表开始，焦点不留在顶部标签行
      _kbTabFocused = false;
      final favs = _favsOf(controller);

      // 上次停留在收藏场景：场景仍非空时保持层级，
      // 框选对齐刚播放的收藏频道；收藏已清空才退回普通分类定位
      if (_selectedCategory != null &&
          _isFavCat(_selectedCategory!.id) &&
          favs.isNotEmpty) {
        _kbCategoryIndex = 0;
        final favIdx =
            cur == null ? -1 : favs.indexWhere((ch) => ch.id == cur.id);
        _kbChannelIndex = favIdx >= 0 ? favIdx.clamp(0, favs.length - 1) : 0;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _scrollToCurrentChannel();
        });
        return;
      }
      if (_selectedCategory != null && _isFavCat(_selectedCategory!.id)) {
        // 收藏已清空：退回第一级
        _selectedCategory = null;
      }

      if (cur != null) {
        // 收藏场景在 L1 占前 N 项，真实分类索引整体 +N
        final favOffset = _favCatsOf(controller).length;
        // 仅启动后首次打开抽屉：当前播放频道在收藏中则定位到
        // 所在场景（下次启动恢复收藏频道的场景）。
        // 之后的打开不再做此跳转，避免在普通分类点击收藏频道时
        // 列表被强制拉到收藏夹
        if (!_startupFavLocated) {
          _startupFavLocated = true;
          final favIdx = favs.indexWhere((ch) => ch.id == cur.id);
          if (favIdx >= 0) {
            final favCats = _favCatsOf(controller);
            final target = favCats.firstWhere(
              (c) => c.channels.any((ch) => ch.id == cur.id),
              orElse: () => favCats.first,
            );
            controller.setActiveScene(_sceneOfCat(target.id));
            setState(() => _selectedCategory = target);
            _kbCategoryIndex = favCats.indexOf(target);
            _kbChannelIndex = target.channels
                .indexWhere((ch) => ch.id == cur.id)
                .clamp(0, target.channels.length - 1);
            WidgetsBinding.instance.addPostFrameCallback((_) {
              _scrollToCurrentChannel();
            });
            return;
          }
        }
        var catIndex = 0;
        for (final cat in _catsOf(controller)) {
          if (cat.channels.any((ch) => ch.id == cur.id)) {
            if (_selectedCategory != cat) {
              setState(() => _selectedCategory = cat);
            }
            _kbCategoryIndex = catIndex + favOffset;
            _kbChannelIndex = cat.channels
                .indexWhere((ch) => ch.id == cur.id)
                .clamp(0, cat.channels.length - 1);
            break;
          }
          catIndex++;
        }
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollToCurrentChannel();
      });
    }
  }

  /// 遥控器/键盘按键入口（由 PlayerScreen 统一分发，Windows 低级钩子
  /// 与 HardwareKeyboard 走同一入口）。
  /// action: up/down/left/right/ok/back；back 与 ok 在按下边沿触发。
  void handleRemoteKey(String action, {required bool isDown}) {
    if (!widget.isOpen || !mounted) return;
    if (action == 'back') {
      if (isDown) widget.onClose();
      return;
    }
    final controller = context.read<PlayerController>();
    final cats = _l1Categories(controller);
    final cat = _selectedCategory;
    if (cat == null) {
      // ===== 第一级：分类列表（长按收藏只作用于第二级频道行） =====
      if (!isDown) return;
      // 焦点停在顶部「电视 / 电台」胶囊：左/右/OK/菜单 = 互换两个标签，
      // 按下 = 回到分类列表，按上 = 已在最顶，停住
      if (_kbTabFocused) {
        switch (action) {
          case 'left':
          case 'right':
          case 'ok':
          case 'menu':
            _switchTab(1 - _mediaTab);
          case 'down':
            setState(() {
              _kbTabFocused = false;
              _kbCategoryIndex = 0;
            });
          case 'up':
            break;
        }
        return;
      }
      switch (action) {
        case 'left':
          // 第一级按左键 = 切换 电视/电台（右键留给"进入分类"）
          _switchTab(1 - _mediaTab);
          return;
        case 'menu':
          // 方案 12.6：列表打开时菜单键空闲，用作一键切域
          _switchTab(1 - _mediaTab);
          return;
        case 'up':
          // 已在分类列表最顶：再按上跳到「电视 / 电台」胶囊，
          // 在那里按 OK 即可切换到电台（分类为空时同样可跳上去）
          if (cats.isEmpty || _kbCategoryIndex <= 0) {
            setState(() {
              _kbCategoryIndex = 0;
              _kbTabFocused = true;
            });
            OsdBus.show('按 OK / 左右键 切换「电视 / 电台」', icon: Icons.swap_horiz);
            return;
          }
          setState(() => _kbCategoryIndex =
              (_kbCategoryIndex - 1).clamp(0, cats.length - 1));
          _scrollKeyboardTo(_categoryKeys, _kbCategoryIndex);
          return;
        case 'down':
          if (cats.isEmpty) return;
          setState(() => _kbCategoryIndex =
              (_kbCategoryIndex + 1).clamp(0, cats.length - 1));
          _scrollKeyboardTo(_categoryKeys, _kbCategoryIndex);
          return;
        case 'ok':
        case 'right':
          if (cats.isEmpty) {
            // 没有分类时 OK/右键没有落点，直接把焦点送到顶部分类胶囊，
            // 让用户能切到另一个标签（否则死在这里）
            setState(() => _kbTabFocused = true);
            return;
          }
          // 这一次 OK 的抬起边沿会落到下一级，必须吃掉，否则"进分类"
          // 和"播第一条"会同时发生（右键没有抬起语义，不受影响）
          if (action == 'ok') _swallowOkUp = true;
          final next = cats[_kbCategoryIndex.clamp(0, cats.length - 1)];
          final nextChannels = _channelsOf(controller, next);
          // 进入收藏场景 = 切到该场景，此后收藏动作落到这个场景
          if (_isFavCat(next.id)) {
            controller.setActiveScene(_sceneOfCat(next.id));
          }
          setState(() {
            _selectedCategory = next;
            final curId = controller.currentChannel?.id;
            final idx = nextChannels.indexWhere((ch) => ch.id == curId);
            // 进入分类时默认选中当前播放频道，没有则选第一条
            _kbChannelIndex =
                idx >= 0 ? idx.clamp(0, nextChannels.length - 1) : 0;
          });
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _scrollToCurrentChannel();
            _scrollKeyboardTo(_channelKeys, _kbChannelIndex);
          });
      }
    } else {
      // ===== 第二级：频道列表 =====
      final channels = _channelsOf(controller, cat);
      switch (action) {
        case 'up':
          if (!isDown || channels.isEmpty) break;
          // 频道列表已到顶：再按上回分类列表（再按上就跳到
          // 「电视 / 电台」胶囊）。比只能按左键回去更符合遥控器直觉
          if (_kbChannelIndex <= 0) {
            setState(() {
              _selectedCategory = null;
              _kbTabFocused = false;
            });
            _scrollKeyboardTo(_categoryKeys, _kbCategoryIndex);
            break;
          }
          setState(() => _kbChannelIndex =
              (_kbChannelIndex - 1).clamp(0, channels.length - 1));
          _scrollKeyboardTo(_channelKeys, _kbChannelIndex);
        case 'down':
          if (!isDown || channels.isEmpty) break;
          setState(() => _kbChannelIndex =
              (_kbChannelIndex + 1).clamp(0, channels.length - 1));
          _scrollKeyboardTo(_channelKeys, _kbChannelIndex);
        case 'left':
          if (!isDown) break;
          setState(() {
            _selectedCategory = null;
            _kbTabFocused = false;
          });
          // 回到分类列表时分类 ListView 是重建的，滚动位置会归零——
          // 用户看到的正是「返回上一级就跳到最上面」。这里把来时那个
          // 分类重新居中，层级切换前后视线不跑位
          _scrollKeyboardTo(_categoryKeys, _kbCategoryIndex);
        case 'ok':
          if (channels.isEmpty) break;
          if (isDown) {
            // 新的一次按下：清掉可能残留的"吃掉抬起"标记
            _swallowOkUp = false;
            // 长按 OK（800ms）= 收藏/取消收藏；抬起前未超时则按短按播放
            _okLongFired = false;
            _okLongTimer?.cancel();
            _okLongTimer = Timer(const Duration(milliseconds: 800), () {
              // 蓝牙/红外遥控器的抬起事件可能迟到甚至丢失：计时器到点时
              // 抽屉可能已经因别的原因关掉，绝不能在抽屉不可见时还偷偷
              // 收藏（用户实测：点一下 OK 也收藏了）
              if (!widget.isOpen || !mounted) return;
              // 电视端：到点时若已松手（抬起丢失），这其实是一次短按，
              // 应播放而不是收藏；只有确实仍在按住才算长按
              if (!(widget.okStillHeld?.call() ?? true)) {
                _playKeyboardChannel(controller, channels);
                return;
              }
              _okLongFired = true;
              final idx = _kbChannelIndex.clamp(0, channels.length - 1);
              _toggleFavorite(channels[idx]);
            });
            break;
          }
          // 这一次抬起是"从分类列表按 OK 进来"的那一下：只负责进级，不播放
          if (_swallowOkUp) {
            _swallowOkUp = false;
            _okLongTimer?.cancel();
            break;
          }
          // 抬起边沿：长按已触发收藏，不再播放
          if (_okLongFired) {
            _okLongFired = false;
            break;
          }
          _okLongTimer?.cancel();
          _playKeyboardChannel(controller, channels);
      }
    }
  }

  /// 滚动列表让键盘选中项可见。
  /// ListView 懒加载：目标条目在视口外很远时 GlobalKey 还没有
  /// currentContext，ensureVisible 会静默失败；此时先用估算高度粗跳
  /// 到目标附近让条目构建，下一帧再精准居中。
  void _ensureVisibleIndex(ScrollController sc, Map<int, GlobalKey> keys,
      int index, Duration duration) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !sc.hasClients) return;
      final ctx = keys[index]?.currentContext;
      if (ctx != null) {
        Scrollable.ensureVisible(
          ctx,
          duration: duration,
          curve: Curves.easeOut,
          alignment: 0.5,
        );
        return;
      }
      // 目标尚未构建：粗跳到目标附近（频道条目约 76px，含"正在播"小字）
      final pos = sc.position;
      const estItemHeight = 76.0;
      final rough = (index * estItemHeight - pos.viewportDimension / 2)
          .clamp(0.0, pos.maxScrollExtent);
      pos.jumpTo(rough);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !sc.hasClients) return;
        final c2 = keys[index]?.currentContext;
        if (c2 != null) {
          Scrollable.ensureVisible(
            c2,
            duration: duration,
            curve: Curves.easeOut,
            alignment: 0.5,
          );
        }
      });
    });
  }

  /// 滚动列表让键盘选中项保持在可视区
  void _scrollKeyboardTo(Map<int, GlobalKey> keys, int index) {
    _ensureVisibleIndex(
        _scrollOf(keys), keys, index, const Duration(milliseconds: 200));
  }

  ScrollController _scrollOf(Map<int, GlobalKey> keys) =>
      identical(keys, _categoryKeys) ? _categoryScroll : _channelScroll;

  /// 滚动频道列表到当前播放频道
  void _scrollToCurrentChannel() {
    if (!mounted) return;
    final controller = context.read<PlayerController>();
    final cat = _selectedCategory;
    if (cat == null) return;
    final idx =
        cat.channels.indexWhere((ch) => ch.id == controller.currentChannel?.id);
    if (idx < 0) return;
    // 注意：打开瞬间 _channelScroll 还没有 clients，
    // 不能在这里同步判断 hasClients，交给 postFrame
    _ensureVisibleIndex(
        _channelScroll, _channelKeys, idx, const Duration(milliseconds: 300));
  }

  /// 频道全局序号（跨分类累加，1 起），与数字选台/OSD 序号一致
  int _globalIndexOf(
      PlayerController controller, ChannelCategory cat, int indexInCat) {
    // 序号口径必须与数字跳台一致：电视=当前源，电台=跨源目录
    // （PlayerController._switchDomainChannels 用的是同一份列表）
    final cats = _catsOf(controller);
    var offset = 0;
    for (final c in cats) {
      if (c == cat) return offset + indexInCat + 1;
      offset += c.channels.length;
    }
    // 虚拟分类（我的收藏）：按频道 id 反查其在分类里的全局序号
    if (indexInCat < cat.channels.length) {
      final id = cat.channels[indexInCat].id;
      var off = 0;
      for (final c in cats) {
        final i = c.channels.indexWhere((ch) => ch.id == id);
        if (i >= 0) return off + i + 1;
        off += c.channels.length;
      }
    }
    return indexInCat + 1;
  }

  @override
  Widget build(BuildContext context) {
    // 面板宽度：左中右三等分策略统一覆盖所有场景。
    // - 桌面/大平板（shortest >= 700）：设计宽度 320，保证面板内部呼吸；
    // - 其它所有场景（手机横屏、手机竖屏、安卓电视盒子、小平板）：
    //   左中右三等分（各占屏宽 1/3），保证中间画面至少 1/3。
    //   节目名看不全时靠字号再缩一档解决，不能再靠面板变宽。
    final size = MediaQuery.of(context).size;
    final shortest = size.shortestSide;
    final double designW;
    if (shortest >= 700) {
      designW = _designWidth;
    } else if (shortest >= 600) {
      designW = _designWidth * 0.95;
    } else {
      // 手机竖屏/横屏/电视盒子统一三等分
      designW = size.width / 3;
    }
    // 手机（含横屏）与电视盒子：面板只有 1/3 屏宽，字号再缩一档，
    // 保证频道名/正在播节目名能完整显示（"看不全就靠小字"）
    final compact = shortest < 600;
    // 任何情况下不超过屏幕宽度的 92%：逻辑分辨率很小的电视盒子上
    // 面板不能宽于屏幕，否则内容会被裁掉
    final drawerW = designW.clamp(0.0, size.width * 0.92).toDouble();
    return AnimatedPositioned(
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeInOutCubic,
      left: widget.isOpen ? 0 : -drawerW,
      top: 0,
      bottom: 0,
      width: drawerW,
      child: IgnorePointer(
        ignoring: !widget.isOpen,
        // 面板常驻挂载、关闭只是滑出屏幕：留在焦点树里的话，方向键会先
        // 被 FocusManager 用来移动焦点（这一步在 _onGlobalKeyEvent 之前），
        // 焦点落到看不见的按钮上，OK 一按就误触发
        child: ExcludeFocus(
          excluding: !widget.isOpen,
          child: MouseRegion(
            onEnter: (_) => widget.onHoverEnter?.call(),
        onExit: (_) => widget.onHoverExit?.call(),
        onHover: (_) => widget.onHoverMove?.call(),
        child: AnimatedOpacity(
          duration: const Duration(milliseconds: 200),
          opacity: widget.isOpen ? 1.0 : 0.0,
          child: ScaledPanel(
            alignment: Alignment.centerLeft,
            // 桌面窗口变小时整体等比缩，固定宽度的抽屉不被挤压变形
            scale: windowFitScaleOf(context),
            child: MediaQuery(
              // 只在面板内缩小文字，不影响主界面其它区域
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(
                  MediaQuery.textScalerOf(context).scale(1.0) *
                      (compact ? 0.78 : 1.0),
                ),
              ),
              child: Material(
                // 与设置面板同一套表面色 + 描边（用户要求全局面板统一）
                color: AppColors.overlay,
                elevation: 28,
                shape: const Border(right: BorderSide(color: AppColors.stroke)),
                child: SafeArea(
                  child: Column(
                    children: [
                      _buildHeader(),
                      Expanded(child: _buildBody()),
                    ],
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

  Widget _buildHeader() {
    final t = AppTypography.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: AppColors.divider)),
      ),
      child: Row(
        children: [
          const Icon(Icons.live_tv, color: Colors.white, size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              _selectedCategory == null ? '频道列表' : _selectedCategory!.name,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: Colors.white,
                fontSize: t.listHeader,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
          if (_selectedCategory != null)
            IconButton(
              icon: const Icon(Icons.arrow_back, color: Colors.white70),
              onPressed: () {
                setState(() => _selectedCategory = null);
                // 与左键返回一致：分类列表重建后把选中分类居中
                _scrollKeyboardTo(_categoryKeys, _kbCategoryIndex);
              },
            ),
          // 电台标签：搜台入口就该在列表边上，不该让用户跑设置里加
          if (_mediaTab == 1 && _selectedCategory == null)
            IconButton(
              icon: const Icon(Icons.travel_explore, color: Colors.white70),
              tooltip: '搜索在线电台',
              onPressed: () => RadioSearchDialog.show(context),
            ),
          IconButton(
            icon: const Icon(Icons.close, color: Colors.white70),
            onPressed: widget.onClose,
          ),
        ],
      ),
    );
  }

  Widget _buildBody() {
    // 顶层监听控制器：切换节目源（分类列表整体替换）后立即刷新
    return Consumer<PlayerController>(
      builder: (context, controller, _) {
        final cats = _catsOf(controller);
        // 当前选中的分类对象已不在新列表中（说明刚切换了节目源），
        // 自动回到第一级分类列表；收藏场景分类不受源切换影响
        if (_selectedCategory != null &&
            !_isFavCat(_selectedCategory!.id) &&
            !cats.contains(_selectedCategory)) {
          _selectedCategory = null;
          // 本帧先按第一级渲染，下一帧刷新标题栏（标题栏在 Consumer 外）
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) setState(() {});
          });
        }
        if (_selectedCategory == null) {
          return Column(
            children: [
              _buildTabBar(controller),
              Expanded(child: _buildCategoryList(controller)),
            ],
          );
        }
        return _buildChannelList(_selectedCategory!, controller);
      },
    );
  }

  /// 电视 / 电台 两个标签。电台是跨源聚合（内置精选 + 我的电台），
  /// 切换标签不动当前节目源，点哪个台播哪个台。
  Widget _buildTabBar(PlayerController controller) {
    final tvCount =
        controller.categories.fold<int>(0, (a, e) => a + e.channels.length);
    final radioCount = controller.radioCategories
        .fold<int>(0, (a, e) => a + e.channels.length);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 2),
      child: Row(
        children: [
          Expanded(
            child: _TabBtn(
              label: '电视',
              icon: Icons.live_tv,
              count: tvCount,
              selected: _mediaTab == 0,
              focused: _kbTabFocused && _mediaTab == 0,
              onTap: () => _switchTab(0),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: _TabBtn(
              label: '电台',
              icon: Icons.radio,
              count: radioCount,
              loading: !controller.radioCatalogLoaded,
              selected: _mediaTab == 1,
              focused: _kbTabFocused && _mediaTab == 1,
              onTap: () => _switchTab(1),
            ),
          ),
        ],
      ),
    );
  }

  void _switchTab(int tab) {
    if (_mediaTab == tab) return;
    setState(() {
      _mediaTab = tab;
      _selectedCategory = null;
      _kbCategoryIndex = 0;
      _kbChannelIndex = 0;
      _channelKeys.clear();
      _categoryKeys.clear();
    });
  }

  /// 第一级：分类列表（收藏场景排在最前）
  Widget _buildCategoryList(PlayerController controller) {
    final t = AppTypography.of(context);
    // 收藏场景单独算，真实分类单独算——不能拿 _l1Categories 再拼一次
    // 收藏，否则「我的收藏」会在列表里出现两遍（第二遍图标还是文件夹）
    final favCats = _favCatsOf(controller);
    final cats = _catsOf(controller);
    if (cats.isEmpty && favCats.isEmpty) {
      if (_mediaTab == 1 && !controller.radioCatalogLoaded) {
        return const Center(
          child: SizedBox(
            width: 24,
            height: 24,
            child: CircularProgressIndicator(strokeWidth: 2.2),
          ),
        );
      }
      final isRadioTab = _mediaTab == 1;
      // 当前源全是电台（如内置电台精选）：电视标签本来就没有东西可列，
      // 别说成"暂无频道列表"让人以为源坏了，直接引导过去
      final radioOnlySource = !isRadioTab &&
          controller.categories.isEmpty &&
          controller.radioCategories.isNotEmpty;
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                  radioOnlySource
                      ? Icons.radio
                      : (isRadioTab ? Icons.radio : Icons.playlist_add),
                  size: 56,
                  color: Colors.white38),
              const SizedBox(height: 16),
              Text(
                radioOnlySource ? '当前源只有电台' : (isRadioTab ? '还没有电台' : '暂无频道列表'),
                style: TextStyle(color: Colors.white54, fontSize: t.listHeader),
              ),
              const SizedBox(height: 8),
              Text(
                radioOnlySource
                    ? '这套源里没有电视直播频道，切到「电台」标签即可收听'
                    : (isRadioTab
                        ? '点这里搜全国/地方台，加进来就在这一列'
                        : '请在设置中添加 M3U/TXT 播放列表'),
                style: TextStyle(color: Colors.white38, fontSize: t.listSub),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 20),
              OutlinedButton.icon(
                onPressed: radioOnlySource
                    ? () => _switchTab(1)
                    : (isRadioTab
                        ? () => RadioSearchDialog.show(context)
                        : widget.onOpenSettings),
                icon: Icon(
                    radioOnlySource
                        ? Icons.radio
                        : (isRadioTab ? Icons.travel_explore : Icons.settings),
                    size: 18),
                label: Text(radioOnlySource
                    ? '去电台标签'
                    : (isRadioTab ? '搜索电台' : '去设置添加')),
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.white70,
                ),
              ),
            ],
          ),
        ),
      );
    }
    // 收藏场景（非空的）占最前 N 项，其后为真实分类
    return ListView.builder(
      controller: _categoryScroll,
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: cats.length + favCats.length,
      itemBuilder: (context, index) {
        final isFav = index < favCats.length;
        final cat = isFav ? favCats[index] : cats[index - favCats.length];
        final key = _categoryKeys.putIfAbsent(index, GlobalKey.new);
        final isMine = cat.id == PlaylistSource.radioLibraryId;
        return _CategoryTile(
          key: key,
          category: cat,
          icon: isFav
              ? Icons.star
              : (_mediaTab == 1
                  ? (isMine ? Icons.library_music : Icons.radio)
                  : Icons.category),
          iconColor: isFav ? Colors.amber : Colors.blueAccent,
          keyboardSelected: index == _kbCategoryIndex && !_kbTabFocused,
          onTap: () => setState(() {
            // 进入收藏场景 = 切到该场景，此后收藏动作落到这个场景
            if (_isFavCat(cat.id)) {
              controller.setActiveScene(_sceneOfCat(cat.id));
            }
            _selectedCategory = cat;
            _kbCategoryIndex = index;
            _kbChannelIndex = 0;
          }),
        );
      },
    );
  }

  /// 第二级：频道列表
  Widget _buildChannelList(
      ChannelCategory category, PlayerController controller) {
    final channels = _channelsOf(controller, category);
    return ListView.builder(
      controller: _channelScroll,
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: channels.length,
      itemBuilder: (context, index) {
        final channel = channels[index];
        final isCurrent = controller.currentChannel?.id == channel.id;
        final number = _globalIndexOf(controller, category, index);
        final key = _channelKeys.putIfAbsent(index, GlobalKey.new);
        return _ChannelTile(
          key: key,
          channel: channel,
          number: number,
          isSelected: isCurrent,
          keyboardSelected: index == _kbChannelIndex,
          isFav: controller.isFavoriteChannel(channel.id),
          displayName: controller.displayTitle(channel),
          nowTitle: _nowTitleFor(controller, channel),
          onToggleFavorite: () => _toggleFavorite(channel),
          onTap: () {
            _kbChannelIndex = index;
            controller.playChannel(channel);
            widget.onChannelTap?.call();
            widget.onClose();
          },
        );
      },
    );
  }
}

/// 顶部 电视 / 电台 切换胶囊
class _TabBtn extends StatelessWidget {
  const _TabBtn({
    required this.label,
    required this.icon,
    required this.count,
    required this.selected,
    required this.onTap,
    this.loading = false,
    this.focused = false,
  });

  final String label;
  final IconData icon;
  final int count;
  final bool selected;
  final bool loading;

  /// 遥控器焦点停在标签行时的白框（分类列表按到最顶再按上到这里）
  final bool focused;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = AppTypography.of(context);
    return InkWell(
      onTap: onTap,
      // 不参与焦点遍历：遥控器上下由 _kbChannelIndex 驱动并自绘白框，
      // 若控件自己也吃焦点，焦点框(灰)与选中框(蓝)会各走各的，
      // 表现为按一下跳两行、播的台和选框对不上
      canRequestFocus: false,
      borderRadius: BorderRadius.circular(9),
      child: Container(
        height: 38,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected
              ? AppColors.accent.withValues(alpha: 0.22)
              : Colors.white.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(
            color: focused
                ? Colors.white
                : (selected ? AppColors.accent : AppColors.stroke),
            width: focused ? 1.6 : 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon,
                size: 15, color: selected ? Colors.white : Colors.white54),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: t.listSub,
                color: selected ? Colors.white : Colors.white60,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
            const SizedBox(width: 5),
            Text(
              loading ? '…' : '$count',
              style: TextStyle(
                fontSize: t.listSub - 1,
                color: selected ? Colors.white70 : Colors.white38,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CategoryTile extends StatelessWidget {
  final ChannelCategory category;
  final VoidCallback onTap;

  /// 分类图标与颜色（收藏夹用星标）
  final IconData icon;
  final Color iconColor;

  /// 遥控器/键盘焦点高亮（区别于鼠标）
  final bool keyboardSelected;

  const _CategoryTile({
    super.key,
    required this.category,
    required this.onTap,
    this.icon = Icons.category,
    this.iconColor = Colors.blueAccent,
    this.keyboardSelected = false,
  });

  @override
  Widget build(BuildContext context) {
    final t = AppTypography.of(context);
    return InkWell(
      onTap: onTap,
      // 同频道行：焦点只由 handleRemoteKey 的索引驱动，控件不参与遍历
      canRequestFocus: false,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 8),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
        decoration: BoxDecoration(
          color: keyboardSelected
              ? Colors.white.withOpacity(0.10)
              : Colors.transparent,
          border: keyboardSelected
              ? Border.all(color: Colors.white70, width: 1.2)
              : null,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: iconColor.withOpacity(0.2),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(icon, color: iconColor, size: 20),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    category.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: t.listItem,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  Text(
                    '${category.channels.length} 个频道',
                    style:
                        TextStyle(color: Colors.white54, fontSize: t.listSub),
                  ),
                ],
              ),
            ),
            Icon(
              Icons.chevron_right,
              color: keyboardSelected ? Colors.white : Colors.white38,
            ),
          ],
        ),
      ),
    );
  }
}

class _ChannelTile extends StatelessWidget {
  final Channel channel;
  final int number;
  final bool isSelected;
  final VoidCallback onTap;

  /// 正在播出的节目名（无 EPG 时为空，不占位）
  final String nowTitle;

  /// 是否已收藏 + 切换回调（null=不显示收藏按钮）
  final bool isFav;
  final VoidCallback? onToggleFavorite;

  /// 显示名（有别名用别名；null 用 channel.name）
  final String? displayName;

  /// 遥控器/键盘焦点高亮
  final bool keyboardSelected;

  const _ChannelTile({
    super.key,
    required this.channel,
    required this.number,
    required this.isSelected,
    required this.onTap,
    this.nowTitle = '',
    this.isFav = false,
    this.onToggleFavorite,
    this.displayName,
    this.keyboardSelected = false,
  });

  @override
  Widget build(BuildContext context) {
    final t = AppTypography.of(context);
    return InkWell(
      onTap: onTap,
      // 同频道行：焦点只由 handleRemoteKey 的索引驱动，控件不参与遍历
      canRequestFocus: false,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 8),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
        decoration: BoxDecoration(
          color: isSelected
              ? Colors.blueAccent.withOpacity(0.2)
              : (keyboardSelected
                  ? Colors.white.withOpacity(0.08)
                  : Colors.transparent),
          border: Border.all(
            color: keyboardSelected
                ? Colors.white70
                : (isSelected ? Colors.blueAccent : Colors.transparent),
            width: keyboardSelected ? 1.2 : 1,
          ),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            // 频道序号（与数字选台）。窄抽屉下压缩列宽，名称单行省略，
            // 避免被挤成一字一行的竖排
            SizedBox(
              width: 30,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  number.toString().padLeft(2, '0'),
                  maxLines: 1,
                  softWrap: false,
                  style: TextStyle(
                    color: isSelected ? Colors.blueAccent : Colors.white38,
                    fontSize: t.listSub,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ),
            // 台标：内置库 → tvg-logo → Radio Browser → 字母台标
            ChannelBadge(channel: channel, size: 36),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      // 电台徽标：与电视区分（电台没有画面，播放页是
                      // Now Playing 卡片）
                      if (channel.isRadio) ...[
                        Icon(Icons.podcasts,
                            size: 13,
                            color: isSelected
                                ? Colors.blueAccent
                                : Colors.white54),
                        const SizedBox(width: 4),
                      ],
                      Expanded(
                        child: Text(
                          displayName ?? channel.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color:
                                isSelected ? Colors.blueAccent : Colors.white,
                            fontSize: t.listItem,
                            height: 1.2,
                            fontWeight: isSelected
                                ? FontWeight.bold
                                : FontWeight.normal,
                          ),
                        ),
                      ),
                    ],
                  ),
                  // 正在播出的节目名（无 EPG 数据时整行不显示）
                  if (nowTitle.isNotEmpty)
                    Text(
                      nowTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: isSelected
                            ? Colors.blueAccent.withOpacity(0.85)
                            : Colors.white38,
                        fontSize: t.listSub,
                        height: 1.2,
                      ),
                    ),
                ],
              ),
            ),
            // 收藏星标：鼠标点按切换收藏（阻断冒泡，不触发播放）
            if (onToggleFavorite != null)
              GestureDetector(
                onTap: onToggleFavorite,
                child: Padding(
                  padding: const EdgeInsets.all(2),
                  child: Icon(
                    isFav ? Icons.star : Icons.star_border,
                    color: isFav ? Colors.amber : Colors.white38,
                    size: 18,
                  ),
                ),
              )
            else if (channel.isFavorite)
              const Icon(Icons.star, color: Colors.amber, size: 16),
            if (isSelected)
              const Padding(
                padding: EdgeInsets.only(left: 3),
                child:
                    Icon(Icons.play_arrow, color: Colors.blueAccent, size: 18),
              ),
          ],
        ),
      ),
    );
  }
}
