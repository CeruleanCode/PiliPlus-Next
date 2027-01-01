import 'dart:async';
import 'dart:math' as math;

import 'package:PiliPlus/models/common/nav_bar_config.dart';
import 'package:PiliPlus/models/model_rec_video_item.dart';
import 'package:PiliPlus/common/widgets/progress_bar/audio_video_progress_bar.dart';
import 'package:PiliPlus/pages/danmaku/view.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/pages/dynamics_repost/view.dart';
import 'package:PiliPlus/pages/feature_feed/action_rail.dart';
import 'package:PiliPlus/pages/feature_feed/controller.dart';
import 'package:PiliPlus/pages/feature_feed/reply_panel.dart';
import 'package:PiliPlus/pages/main/controller.dart';
import 'package:PiliPlus/pages/video/pay_coins/view.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_repeat.dart';
import 'package:PiliPlus/plugin/pl_player/utils/danmaku_options.dart';
import 'package:PiliPlus/plugin/pl_player/view/view.dart' show VideoShotImage;
import 'package:PiliPlus/plugin/pl_player/widgets/danmaku_input_bar.dart';
import 'package:PiliPlus/utils/android/android_helper.dart';
import 'package:PiliPlus/utils/duration_utils.dart';
import 'package:PiliPlus/utils/id_utils.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/share_utils.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:media_kit_video/media_kit_video.dart';

String _fmt(num? v) =>
    v == null || v < 10000 ? '${v ?? 0}' : '${(v / 10000).toStringAsFixed(1)}万';

/// 精选:抖音式竖滑推荐视频流(嵌入主框架,显示侧边栏)。
///
/// 三个必须守住的点(都是踩过坑换来的):
/// 1. **视频层提到 PageView 之外**做成常驻层,翻页只重建文字/按钮,
///    纹理不销毁重建 → 切视频不会黑一下;
/// 2. **只有拿到有效画面尺寸才画纹理** —— mpv 会先建好纹理但宽高仍是
///    0x0,这时铺满屏幕就是一层均匀的浅色(用户报的"一层灰/白");
/// 3. 控制条与音量按钮**不受播放就绪门控**,加载中/失败也能操作。
class FeaturedFeedPage extends StatefulWidget {
  const FeaturedFeedPage({super.key});

  @override
  State<FeaturedFeedPage> createState() => _FeaturedFeedPageState();
}

class _FeaturedFeedPageState extends State<FeaturedFeedPage> {
  final RxInt _currentIndex = 0.obs;
  final FeatureFeedController _controller = Get.put(FeatureFeedController());
  final PageController _pageController = PageController();

  /// PageView 要在竖屏(Stack/AnimatedPositioned)与横屏(Row/Expanded)两种
  /// 结构间搬家。没有 GlobalKey 时它会重建 State 并在同一帧里出现"两个
  /// PageView 挂同一个 controller"的断言(旋转必崩),加 key 走 reparent。
  final GlobalKey _pageViewKey = GlobalKey();
  late final MainController _mainController = Get.find<MainController>();

  /// 控制条是否显示。**必须初始为 true** —— 否则启动时它压根不会出现
  /// (用非响应式的 playerStatus 判断"暂停时常驻"时踩过这个坑)
  final RxBool _showBar = true.obs;

  /// 播放状态必须用**响应式**变量:PlPlayerController.playerStatus 是普通
  /// 字段,读它不会触发 Obx 重建。这里从 media_kit 的 playing 流同步。
  final RxBool _playing = false.obs;
  StreamSubscription<bool>? _playingSub;

  /// 播放器是否已报告**有效画面尺寸**(防"一层白"的关键门控)
  final RxBool _hasFrame = false.obs;
  Timer? _frameProbe;

  Timer? _barTimer;
  Timer? _wheelLock;
  double _wheelAccum = 0;

  /// 拖动进度条时的预览位置(**秒**,与 PlPlayerController.progress 同单位);-1 表示没在拖。
  /// 用响应式变量而不是 setState —— 拖动时每帧 setState 会重建整页,
  /// 拖起来发涩,而且容易和页面里的手势打架。
  final RxInt _dragSec = (-1).obs;

  /// 光标是否停在画面上。悬停即显示控制条(不必先点一下或暂停)。
  final RxBool _hovering = false.obs;
  Timer? _hoverTimer;

  /// 光标是否停在底部控制条上(非响应式即可,只用于滚轮判界)
  bool _pointerOnBar = false;

  /// 静音前的音量,用于取消静音时恢复
  double _lastVolume = -1;

  /// 评论区自己的滚动控制器:评论面板打开时方向键滚它,而不是切视频
  final ScrollController _replyScrollCtrl = ScrollController();

  /// 弹幕设置面板是否展开(内联面板,不走 navigator)
  final RxBool _probeOpen = false.obs;

  /// 播放增强开关面板(帧预览/高能进度条/自动续播/自动连播)
  final RxBool _feedOptOpen = false.obs;

  /// 鼠标悬停进度条时对应的秒数(-1 表示未悬停)
  final RxInt _hoverSec = (-1).obs;

  /// 高能曲线锚点测量:轨道与控制条同坐标系测距,避免控制条滑出时读取位置漂移
  final GlobalKey _controlBarKey = GlobalKey();
  final GlobalKey _trackKey = GlobalKey();
  final RxDouble _curveTrackBottom = 54.0.obs;
  bool _curveMeasureScheduled = false;

  /// 帧预览异步拿到 imgXSize/imgYSize 后,只刷新预览子树
  final RxInt _previewSizeTick = 0.obs;

  StreamSubscription<int>? _tabSub;
  Worker? _resumeNoticeWorker;
  bool _resumeOnTabReturn = false;
  bool _autoNextPending = false;

  void _attachPlayingStream() {
    if (_playingSub != null) return;
    final player = _player.videoPlayerController;
    if (player == null) return;
    _playing.value = player.state.playing;
    _playingSub = player.stream.playing.listen((v) => _playing.value = v);
    _syncHasFrame();
    _frameProbe ??= Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => _syncHasFrame(),
    );
  }

  /// 把播放器的画面尺寸(非响应式字段)同步成可观测的 _hasFrame
  void _syncHasFrame() {
    if (!mounted) return;
    final player = _player.videoPlayerController;
    final has =
        player != null && player.state.width > 0 && player.state.height > 0;
    if (_hasFrame.value != has) _hasFrame.value = has;
    // 兜底同步播放状态:stream.playing 偶发漏发时 _playing 会卡在 false,
    // 表现为"视频在放但控制条永不自动隐藏、播放/暂停图标也不对"。
    final playing = player?.state.playing ?? false;
    if (_playing.value != playing) _playing.value = playing;
  }

  @override
  void initState() {
    super.initState();
    // 必须先绑自动播放回调,否则 setDataSource(autoplay: true) 会调空回调
    _controller.bindAutoPlay();
    _controller.loadMore(refresh: true).then((_) {
      if (_controller.feedList.isNotEmpty) {
        _playAt(0);
        _controller.syncRelation(0);
      }
    });
    // 自动连播:播完由控制器回调视图,带动 PageView 一起翻页
    _controller.onAutoNext = _handleAutoNext;
    // 续播恢复成功:短暂亮出播放条,并同步弹出“已从上次位置继续”提示胶囊
    _resumeNoticeWorker = ever<int?>(_controller.resumeNoticeMs, (ms) {
      if (ms != null && mounted) _pokeBar();
    });
    // 切到其它标签时暂停播放,回到精选时仅恢复切走前正在播放的视频
    _tabSub = _mainController.selectedIndex.listen((index) {
      final featuredIndex = _mainController.navigationBars.indexOf(
        NavigationBarType.featured,
      );
      if (featuredIndex == -1) return;
      final onFeatured = index == featuredIndex;
      _controller.isFeedVisible = onFeatured;
      final player = _controller.playerController.videoPlayerController;
      if (!onFeatured) {
        _resumeOnTabReturn = player?.state.playing ?? false;
        player?.pause();
        _controller
          ..saveLocalProgress()
          ..cancelPendingAutoNext();
        _hoverSec.value = -1;
        _dragSec.value = -1;
        _feedOptOpen.value = false;
      } else {
        if (_resumeOnTabReturn && !(player?.state.playing ?? false)) {
          player?.play();
        }
        _resumeOnTabReturn = false;
      }
    });
  }

  /// 自动连播:跳到下一个视频并同步 PageView 位置。
  /// 若当前已是列表末尾,先触发 loadMore 并最多等待 3 秒拉新。
  Future<void> _handleAutoNext() async {
    if (!mounted || _autoNextPending) return;
    _autoNextPending = true;
    try {
      final cur = _currentIndex.value;
      if (cur >= _controller.feedList.length - 1 &&
          !_controller.isLoading.value) {
        unawaited(_controller.loadMore());
      }
      for (var i = 0; i < 20; i++) {
        if (!mounted ||
            !_controller.feedAutoNext.value ||
            !_controller.isFeedVisible ||
            _currentIndex.value != cur) {
          return;
        }
        if (cur + 1 < _controller.feedList.length) {
          _gotoPage(cur + 1);
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      // 末尾仍拉不到下一条:跟随项目播放设置边界行为(列表循环回首条,否则停末尾)
      if (mounted &&
          _controller.feedAutoNext.value &&
          _controller.isFeedVisible &&
          _currentIndex.value == cur &&
          Pref.playRepeat == PlayRepeat.listCycle) {
        _gotoPage(0);
      }
    } finally {
      _autoNextPending = false;
    }
  }

  @override
  void dispose() {
    _resumeNoticeWorker?.dispose();
    _tabSub?.cancel();
    _playingSub?.cancel();
    _frameProbe?.cancel();
    _barTimer?.cancel();
    _wheelLock?.cancel();
    _hoverTimer?.cancel();
    _replyScrollCtrl.dispose();
    _pageController.dispose();
    _controller.onAutoNext = null;
    // 取消自动播放回调,否则控制器已销毁时 playIfExists 会打到旧实例上
    _controller.unbindAutoPlay();
    Get.delete<FeatureFeedController>();
    super.dispose();
  }

  PlPlayerController get _player => _controller.playerController;

  // ---- 播放 ----

  Future<void> _playAt(int index) async {
    _dragSec.value = -1;
    _hoverSec.value = -1;
    await _controller.playAt(index);
    if (!mounted) return;
    _attachPlayingStream();
    _scheduleBarHide();
  }

  /// 换页后要一起跟着换的东西:展开中的评论区、已赞/已投币状态。
  void _onPageChanged(int index) {
    // 手动滑走立即取消尚未触发的自动连播计时(连播自身已开始执行时计时器已清空,不受影响)
    _controller.cancelPendingAutoNext();
    _currentIndex.value = index;
    _dragSec.value = -1;
    _hoverSec.value = -1;
    _feedOptOpen.value = false;
    final wasOpen = _controller.showReply.value;
    final prevBvid = _controller.replyBvid.value;
    _controller
      ..followReply(index)
      ..syncRelation(index);
    // 换了视频就把评论列表滚回顶部,否则新视频的评论会停在旧视频的滚动位置
    if (wasOpen && _controller.replyBvid.value != prevBvid) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_replyScrollCtrl.hasClients) return;
        _replyScrollCtrl.jumpTo(0);
      });
    }
  }

  void _togglePlay() {
    _player.videoPlayerController?.playOrPause();
    _showBar.value = true;
    _scheduleBarHide();
  }

  void _pokeBar() {
    _showBar.value = true;
    _scheduleBarHide();
  }

  /// 控制条自动隐藏。
  /// 光标还停在画面上、或者正在拖进度条时**不隐藏** —— 否则拖到一半条就没了。
  void _scheduleBarHide() {
    _barTimer?.cancel();
    _barTimer = Timer(const Duration(seconds: 3), () {
      if (!_playing.value) return;
      if (_hovering.value) return;
      if (_dragSec.value >= 0) return;
      if (_probeOpen.value || _feedOptOpen.value) return;
      _showBar.value = false;
    });
  }

  /// 光标进入底部热区 → 显示控制条(不用先点一下或者暂停)
  void _onEnterBarZone() {
    _hoverTimer?.cancel();
    _hovering.value = true;
    _pokeBar();
  }

  /// 光标离开底部热区:稍等一下再判定,避免在控件之间移动时闪来闪去
  void _onExitBarZone() {
    _hoverTimer?.cancel();
    _hoverTimer = Timer(const Duration(milliseconds: 260), () {
      if (!mounted) return;
      _hovering.value = false;
      _barTimer?.cancel();
      if (_playing.value && !_probeOpen.value && !_feedOptOpen.value) {
        _showBar.value = false;
      }
    });
  }

  /// 当前第几个视频(键盘/滚轮判界用;非响应式,避免 build 期间改 Rx)
  int get _current {
    if (!_pageController.hasClients) return 0;
    return _pageController.page?.round() ?? 0;
  }

  int get _lastIndex => _controller.feedList.length - 1;

  /// 控制条是否单行(与 _buildControlBar 的 LayoutBuilder 共用同一阈值)。
  /// 必须按舞台**实际宽度**判定,不能用 MediaQuery:评论区展开后舞台会缩窄。
  static const double _wideBarBreakpoint = 740.0;
  static const double _wideBarInset = 76.0;
  static const double _narrowBarInset = 112.0;

  double _barInsetFor(double stageWidth) =>
      stageWidth >= _wideBarBreakpoint ? _wideBarInset : _narrowBarInset;

  /// 竖屏判定:与主框架的底栏切换口径一致(窄宽或矮高 → 竖屏)
  bool get _isPortrait {
    final size = MediaQuery.sizeOf(context);
    return size.width < 600 || size.height < 520;
  }

  void _gotoPage(int index) {
    if (!_pageController.hasClients) return;
    if (index < 0 || index > _lastIndex) return;
    _pageController.animateToPage(
      index,
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
    );
  }

  /// 键盘:上/下切换视频,空格播放暂停。
  /// **评论面板打开时把方向键让给评论列表** —— 用户只是想看/滚评论,
  /// 这时候再切视频非常烦人。
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;

    if (_controller.showReply.value) {
      if (key == LogicalKeyboardKey.arrowDown ||
          key == LogicalKeyboardKey.arrowUp) {
        if (_replyScrollCtrl.hasClients) {
          final pos = _replyScrollCtrl.position;
          final delta = key == LogicalKeyboardKey.arrowDown ? 120.0 : -120.0;
          final target = (pos.pixels + delta).clamp(
            pos.minScrollExtent,
            pos.maxScrollExtent,
          );
          _replyScrollCtrl.jumpTo(target);
        }
        return KeyEventResult.handled;
      }
      // 空格之类也交给评论面板,不要在看不见的播放器上生效
      return KeyEventResult.ignored;
    }

    if (key == LogicalKeyboardKey.arrowDown) {
      _gotoPage(_current + 1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _gotoPage(_current - 1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.space) {
      _togglePlay();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// 滚轮:一格一个;动画期间丢弃后续事件,避免粘黏/连跳。
  /// **光标在控制条上时不响应** —— 否则在音量按钮上滚轮调音量会连视频一起切。
  void _onWheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    if (_pointerOnBar) return;
    if (_wheelLock?.isActive ?? false) return;
    _wheelAccum += event.scrollDelta.dy;
    if (_wheelAccum.abs() < 60) return;
    final step = _wheelAccum > 0 ? 1 : -1;
    _wheelAccum = 0;
    final target = _current + step;
    if (target < 0 || target > _lastIndex) return;
    _gotoPage(target);
    _wheelLock?.cancel();
    _wheelLock = Timer(const Duration(milliseconds: 320), () {});
  }

  // ---- 构建 ----

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      if (_controller.feedList.isEmpty) {
        return const ColoredBox(
          color: Colors.black,
          child: Center(
            child: CircularProgressIndicator(color: Colors.white),
          ),
        );
      }
      final list = _controller.feedList;

      final pages = PageView.builder(
        scrollDirection: Axis.vertical,
        key: _pageViewKey,
        controller: _pageController,
        itemCount: list.length + 1,
        onPageChanged: (index) {
          _currentIndex.value = index;
          if (index >= list.length) {
            _controller.loadMore();
            return;
          }
          _playAt(index);
          _onPageChanged(index);
          if (index + 2 >= list.length) _controller.loadMore();
        },
        itemBuilder: (context, index) {
          if (index >= list.length) {
            return const ColoredBox(
              color: Colors.black,
              child: Center(
                child: CircularProgressIndicator(color: Colors.white),
              ),
            );
          }
          // 页面本身只负责手势与占位;文字被提到视频层之上单独画,
          // 否则会被 BoxFit.contain 的黑边盖住。
          return const SizedBox.expand();
        },
      );
      // 左侧舞台:视频层 + 底部渐变遮罩 + 文字 + 操作栏 + 控制条。
      // 这些 overlay 必须**排在视频层之后**才会画在纹理之上,
      // 否则会被视频盖住(用户反馈"UP名称与简介被视频遮挡"、
      // "点赞/评论按钮被视频挡住")。
      final stage = LayoutBuilder(
        builder: (context, stageConstraints) {
          // 文字层/操作栏的底部留白按舞台实际宽度走,和下面的控制条同步切换
          final inset = _barInsetFor(stageConstraints.maxWidth);
          final panelW = (stageConstraints.maxWidth - 24)
              .clamp(220.0, 320.0)
              .toDouble();
          return Stack(
            fit: StackFit.expand,
            children: [
              ColoredBox(color: Colors.black, child: pages),
              _buildVideoLayer(),
              _buildTextOverlay(inset),
              _buildActionRail(inset),
              _buildControlBar(),
              // 高能热度曲线:独立悬浮层,随播放条显隐在轨道上方与视频底边间平滑升降
              _buildDmTrendOverlay(),
              // 弹幕设置面板直接画在 Stack 里(不走 navigator)。
              // 原来用 showModalBottomSheet,按钮能收到点击但面板始终不弹出 ——
              // 内联渲染绕开 navigator/Overlay 依赖,必定可见。
              Obx(
                () => _probeOpen.value
                    ? Positioned(
                        right: 12,
                        bottom: inset + 52,
                        width: panelW,
                        child: _DanmakuSettingPanel(
                          onClose: () => _probeOpen.value = false,
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
              Obx(
                () => _feedOptOpen.value
                    ? Positioned(
                        right: 12,
                        bottom: inset + 52,
                        width: panelW,
                        child: _FeedOptionPanel(
                          controller: _controller,
                          onClose: () => _feedOptOpen.value = false,
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
              // 自动续播恢复提示(3.5s 自动消失,IgnorePointer 不吃手势)
              Positioned(
                left: 0,
                right: 0,
                bottom: inset + 62,
                child: Center(
                  child: Obx(() {
                    final ms = _controller.resumeNoticeMs.value;
                    if (ms == null) return const SizedBox.shrink();
                    return IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: const Color(0xD9141418),
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(
                            color: const Color(0x44FB7299),
                          ),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                          child: Text(
                            '已从上次位置继续 · ${DurationUtils.formatDuration((ms / 1000).round())}',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ),
                    );
                  }),
                ),
              ),
              // 悬停热区:**只是画面底部一条**(控制条所在区域 + 上方一点),
              // 不是整屏。用户明确要求"范围别那么大" —— 光标扫过画面中央不该弹条。
              // opaque:false 保证它不吃点击,下面的播放手势照常收到。
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: inset + 24,
                child: MouseRegion(
                  opaque: false,
                  onEnter: (_) => _onEnterBarZone(),
                  onExit: (_) => _onExitBarZone(),
                  onHover: (_) => _onEnterBarZone(),
                  child: const SizedBox.expand(),
                ),
              ),
            ],
          );
        },
      );

      // 键盘与滚轮:**只作用在舞台上** —— 评论区在 Row 的另一侧,
      // 所以滚轮滚评论、方向键滚评论都不会再触发"切换视频"。
      Widget stageWrapped = Focus(
        autofocus: true,
        onKeyEvent: _onKey,
        child: stage,
      );
      if (PlatformUtils.isDesktop) {
        stageWrapped = Listener(
          onPointerSignal: _onWheel,
          child: stageWrapped,
        );
      }

      // 评论区:横版仍从右侧展开(左侧舞台自动缩窄);
      // 竖屏改成从底部向上平移,视频缩到上方,两者互不遮挡
      final body = Obx(() {
        final bvid = _controller.replyBvid.value;
        final open = _controller.showReply.value && bvid.isNotEmpty;
        final panel = open
            ? FeatureReplyPanel(
                key: ValueKey(bvid),
                oid: IdUtils.bv2av(bvid),
                heroTag: _controller.replyTagFor(bvid),
                scrollController: _replyScrollCtrl,
                onClose: () => _controller.showReply.value = false,
              )
            : const SizedBox.shrink();
        if (_isPortrait) {
          final panelH = (MediaQuery.sizeOf(context).height * 0.52)
              .clamp(220.0, 460.0)
              .toDouble();
          return ClipRect(
            child: Stack(
              children: [
                // 舞台跟着面板一起缩到上方,所以评论区是"占位"而不是"盖住"
                AnimatedPositioned(
                  duration: const Duration(milliseconds: 260),
                  curve: Curves.easeOutCubic,
                  left: 0,
                  right: 0,
                  top: 0,
                  bottom: open ? panelH : 0,
                  child: stageWrapped,
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: panelH,
                  child: AnimatedSlide(
                    duration: const Duration(milliseconds: 260),
                    curve: Curves.easeOutCubic,
                    offset: open ? Offset.zero : const Offset(0, 1),
                    child: IgnorePointer(
                      ignoring: !open,
                      child: ClipRRect(
                        borderRadius: const BorderRadius.vertical(
                          top: Radius.circular(16),
                        ),
                        child: panel,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(child: stageWrapped),
            AnimatedContainer(
              duration: const Duration(milliseconds: 240),
              curve: Curves.easeOutCubic,
              width: open ? 400 : 0,
              child: panel,
            ),
          ],
        );
      });

      // MainLayout 里底栏是"盖"在 body 上的(body 铺满整窗),
      // 这里按实测底栏高度把整块舞台抬起来,控制条/操作栏/文字层才不会沉到栏下。
      return Obx(() {
        // 必须先无条件读一次 .value:横屏时若因短路不求值,这个 Obx 一个
        // 可观察对象都没读到,GetX 会抛 "improper use of a GetX"。
        final navH = _mainController.bottomNavHeight.value;
        return Padding(
          padding: EdgeInsets.only(bottom: _isPortrait ? navH : 0.0),
          child: body,
        );
      });
    });
  }

  /// 常驻视频层:整个页面只有这里画纹理,翻页不会重建它。
  /// 未拿到有效画面尺寸时**什么都不画** —— 避免把 0x0 的空纹理铺满屏幕。
  Widget _buildVideoLayer() {
    _attachPlayingStream();
    return Obx(() {
      final controller = _player.videoController;
      // 必须同时满足:① 取流完成(dataStatus 离开 loading)——基线就是靠它避免
      // 在纹理未初始化时就把占位表面画出来(那片均匀浅灰);② 播放器已报告
      // 真实画面尺寸,避免把 0x0 空纹理铺满屏幕。
      final inited = _player.dataStatus.value != .loading;
      if (controller == null || !inited || !_hasFrame.value) {
        return const SizedBox.shrink();
      }
      return Stack(
        fit: StackFit.expand,
        children: [
          GestureDetector(
            onTap: _togglePlay,
            child: RepaintBoundary(
              child: FittedBox(
                fit: BoxFit.contain,
                child: SimpleVideo(
                  controller: controller,
                  fill: Colors.black,
                ),
              ),
            ),
          ),
          // 弹幕层:按当前视频的 cid 重建,不拦手势
          Obx(() {
            final index = _current;
            final list = _controller.feedList;
            if (index < 0 || index >= list.length) {
              return const SizedBox.shrink();
            }
            final cid = list[index].cid;
            final inited = _player.dataStatus.value != .loading;
            // 竖屏打开评论区时先不画弹幕(不动偏好,关掉评论自动恢复原样)
            if (cid == null ||
                !inited ||
                !_player.enableShowDanmaku.value ||
                (_isPortrait && _controller.showReply.value)) {
              return const SizedBox.shrink();
            }
            return IgnorePointer(
              child: PlDanmaku(
                key: ValueKey(cid),
                cid: cid,
                playerController: _player,
                isPipMode: false,
                isFullScreen: false,
                isFileSource: false,
              ),
            );
          }),
        ],
      );
    });
  }

  /// 底部控制条:光标在画面上时出现;播放中且光标离开、没在拖时滑出隐藏
  /// 底部播放栏:B 站播放器同款布局——顶部一条细进度线,下面一排图标按钮;
  /// 宽屏把弹幕输入框收在同一行,窄屏单独一行,随舞台实际宽度自动切换。
  Widget _buildControlBar() {
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: Obx(
        () {
          final show = _showBar.value || !_playing.value || _hovering.value;
          return AnimatedSlide(
            offset: show ? Offset.zero : const Offset(0, 1),
            duration: const Duration(milliseconds: 220),
            child: MouseRegion(
              // 光标在控制条上:显示条 + 让滚轮只作用于控件(调音量),
              // 不要再去切换视频
              onEnter: (_) {
                _pointerOnBar = true;
                _pokeBar();
              },
              onExit: (_) {
                _pointerOnBar = false;
                _onExitBarZone();
              },
              child: DecoratedBox(
                key: _controlBarKey,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.transparent,
                      Colors.black.withValues(alpha: 0.28),
                      Colors.black.withValues(alpha: 0.82),
                    ],
                    stops: const [0.0, 0.38, 1.0],
                  ),
                ),
                // Material 祖先:按钮水波纹与 Slider 都需要
                child: Material(
                  type: MaterialType.transparency,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(6, 10, 6, 4),
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final wide = constraints.maxWidth >= _wideBarBreakpoint;
                        final btnW = wide ? 38.0 : 34.0;
                        final progress = _buildProgressBar();

                        if (!wide) {
                          final inputW = (constraints.maxWidth - 8)
                              .clamp(120.0, 420.0)
                              .toDouble();
                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              progress,
                              const SizedBox(height: 2),
                              _buildDanmakuInput(width: inputW),
                              const SizedBox(height: 4),
                              SizedBox(
                                height: 32,
                                child: Row(
                                  children: [
                                    _playButton(width: btnW),
                                    Expanded(
                                      child: Padding(
                                        padding: const EdgeInsets.only(left: 2),
                                        child: Align(
                                          alignment: Alignment.centerLeft,
                                          child: FittedBox(
                                            fit: BoxFit.scaleDown,
                                            child: _buildTimeText(fontSize: 12),
                                          ),
                                        ),
                                      ),
                                    ),
                                    _skipButton(next: true, width: btnW),
                                    _danmakuButton(width: btnW),
                                    _danmakuSettingButton(width: btnW),
                                    _feedOptionButton(width: btnW),
                                    _speedButton(width: 46),
                                    _volumeIcon(width: btnW),
                                  ],
                                ),
                              ),
                            ],
                          );
                        }

                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            progress,
                            SizedBox(
                              height: 32,
                              child: Row(
                                children: [
                                  _playButton(),
                                  const SizedBox(width: 2),
                                  _buildTimeText(),
                                  _skipButton(next: false),
                                  _skipButton(next: true),
                                  const Spacer(),
                                  // 宽屏:弹幕输入框在同一行,跟着整条一起进出
                                  _buildDanmakuInput(width: 220),
                                  const SizedBox(width: 4),
                                  _danmakuButton(),
                                  _danmakuSettingButton(),
                                  _feedOptionButton(),
                                  _speedButton(),
                                  _volumeIcon(),
                                  _volumeSlider(),
                                ],
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// 进度条本体(不含外层 Expanded / Row):
  /// **只让它负责画**,手势由外面这层自己做。
  ///
  /// 为什么不让 ProgressBar 自己收手势:它是 LeafRenderObjectWidget,
  /// 命中区域就是它自己的渲染框,而那个框只有 barHeight(3.5) ~ 圆点直径(10)
  /// 那么高 —— 必须**精确压在那条细线上**才抓得住。用户反馈"暂停时拖不动"
  /// 就是这个原因(能拖到纯属 y 碰巧对上)。现在外面套一层 26px 高的手势区。
  ///
  /// ⚠️ 单位:`PlPlayerController.duration/progress` 都是**秒**
  /// (`updateDuration` 里就是 `value.inSeconds`),`ProgressBar` 的
  /// progress/total 也是秒。这里必须用 `Duration(seconds:)` —— 之前误用
  /// `Duration(milliseconds:)`,点 11:32 的位置实际只 seek 到 0.57 秒,
  /// 表现成"拖了没反应"。
  Widget _buildProgressBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 12, 10, 0),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final barW = constraints.maxWidth;
          _scheduleMeasureCurveAnchor();
          void seekToDx(double dx) {
            final dur = _player.duration.value;
            if (dur <= 0 || barW <= 0) return;
            final ratio = (dx / barW).clamp(0.0, 1.0);
            _player.seekTo(Duration(seconds: (dur * ratio).round()));
          }

          int? secFromDx(double dx) {
            final dur = _player.duration.value;
            if (dur <= 0 || barW <= 0) return null;
            return (dur * (dx / barW).clamp(0.0, 1.0)).round();
          }

          void onDragTo(double dx) {
            final sec = secFromDx(dx);
            if (sec != null) {
              _dragSec.value = sec;
              _controller.updatePreviewFrame(sec);
            }
          }

          return MouseRegion(
            onHover: (e) {
              if (_dragSec.value >= 0) return;
              final sec = secFromDx(e.localPosition.dx);
              if (sec != null) {
                _hoverSec.value = sec;
                _controller.updatePreviewFrame(sec);
              }
            },
            onExit: (_) {
              if (_dragSec.value < 0) _hoverSec.value = -1;
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: (d) {
                _pokeBar();
                seekToDx(d.localPosition.dx);
                final sec = secFromDx(d.localPosition.dx);
                if (sec != null) {
                  _hoverSec.value = sec;
                  _controller.updatePreviewFrame(sec);
                }
              },
              onHorizontalDragStart: (d) {
                _pokeBar();
                onDragTo(d.localPosition.dx);
              },
              onHorizontalDragUpdate: (d) {
                onDragTo(d.localPosition.dx);
              },
              onHorizontalDragEnd: (_) {
                final sec = _dragSec.value;
                if (sec > 0) {
                  _player.seekTo(Duration(seconds: sec));
                  // seekTo 是异步的,等 position 落下去再撤预览,避免进度条回弹
                  Future.delayed(const Duration(milliseconds: 320), () {
                    if (mounted) _dragSec.value = -1;
                  });
                } else {
                  _dragSec.value = -1;
                }
                _hoverSec.value = -1;
                _pokeBar();
              },
              onHorizontalDragCancel: () {
                _dragSec.value = -1;
                _hoverSec.value = -1;
              },
              child: SizedBox(
                height: 28,
                child: Stack(
                  clipBehavior: Clip.none,
                  alignment: Alignment.center,
                  children: [
                    Center(
                      child: KeyedSubtree(
                        key: _trackKey,
                        child: Obx(() {
                          final dur = _player.duration.value;
                        final maxSec = dur <= 0 ? 0 : dur;
                        final dragSec = _dragSec.value;
                        final shown = dragSec >= 0 ? dragSec : _player.progress;
                        return ProgressBar(
                          progress: shown.clamp(0, maxSec),
                          buffered: _player.buffered.value.clamp(0, maxSec),
                          total: dur,
                          progressBarColor: const Color(0xFFFB7299),
                          baseBarColor: const Color(0x66FFFFFF),
                          bufferedBarColor: const Color(0x66FB7299),
                          thumbColor: const Color(0xFFFB7299),
                          thumbGlowColor: const Color(0x50FB7299),
                          barHeight: 3.5,
                          thumbRadius: 5,
                        );
                        }),
                      ),
                    ),
                    // 帧预览浮层(悬停或拖动时显示在指针上方,局部 Obx 重建)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: Obx(() {
                          final dragSec = _dragSec.value;
                          final hoverSec = _hoverSec.value;
                          final targetSec = dragSec >= 0 ? dragSec : hoverSec;
                          final durSec = _player.duration.value > 0
                              ? _player.duration.value
                              : 1;
                          return _SeekPreviewHost(
                            barW: barW,
                            targetSec: _controller.feedSeekPreview.value
                                ? targetSec
                                : -1,
                            builder: (sec) =>
                                _buildSeekPreview(barW, sec, durSec),
                          );
                        }),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// 控制条里的内联弹幕输入框(随控制条一起进出)。
  /// 按当前 video 的 bvid+cid 建 key,切视频时输入框状态会自动重置。
  Widget _buildDanmakuInput({double width = 220}) {
    final index = _current;
    final list = _controller.feedList;
    if (index < 0 || index >= list.length) {
      return const SizedBox.shrink();
    }
    final item = list[index];
    final cid = item.cid;
    final bvid = item.bvid;
    return SizedBox(
      width: width,
      child: DanmakuInputBar(
        key: ValueKey('dmInput_${bvid}_$cid'),
        plPlayerController: _player,
        cid: cid,
        bvid: bvid,
      ),
    );
  }

  /// 播放栏图标按钮:B 站同款小圆按钮(悬停/按下有半透明圆底反馈)
  Widget _barButton({
    required String tooltip,
    required Widget icon,
    required VoidCallback onTap,
    double width = 38,
  }) {
    return Tooltip(
      message: tooltip,
      child: SizedBox(
        width: width,
        height: 32,
        child: Material(
          type: MaterialType.transparency,
          child: InkResponse(
            radius: 18,
            containedInkWell: true,
            customBorder: const CircleBorder(),
            onTap: onTap,
            overlayColor: WidgetStateProperty.resolveWith((states) {
              if (states.contains(WidgetState.pressed)) {
                return Colors.white.withValues(alpha: 0.26);
              }
              if (states.contains(WidgetState.hovered) ||
                  states.contains(WidgetState.focused)) {
                return Colors.white.withValues(alpha: 0.14);
              }
              return null;
            }),
            child: Center(child: icon),
          ),
        ),
      ),
    );
  }

  /// 播放/暂停
  Widget _playButton({double width = 38}) {
    return Obx(() {
      final playing = _playing.value;
      return _barButton(
        tooltip: playing ? '暂停' : '播放',
        width: width,
        onTap: _togglePlay,
        icon: Icon(
          playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
          color: Colors.white,
          size: 28,
        ),
      );
    });
  }

  /// 上/下一个视频(切换精选流)
  Widget _skipButton({required bool next, double width = 38}) {
    return _barButton(
      tooltip: next ? '下一个视频' : '上一个视频',
      width: width,
      onTap: () {
        final target = _current + (next ? 1 : -1);
        if (target < 0) {
          SmartDialog.showToast('已经是第一个视频了');
          return;
        }
        if (target > _lastIndex) {
          SmartDialog.showToast('已经是最后一个视频了');
          return;
        }
        _gotoPage(target);
        _pokeBar();
      },
      icon: Icon(
        next ? Icons.skip_next_rounded : Icons.skip_previous_rounded,
        color: Colors.white,
        size: 24,
      ),
    );
  }

  /// 时间:当前 / 总时长(拖动时显示预览位置)
  Widget _buildTimeText({double fontSize = 12}) {
    return Obx(() {
      final dragSec = _dragSec.value;
      final cur = dragSec >= 0 ? dragSec : _player.progress;
      return Text(
        '${DurationUtils.formatDuration(cur)} / '
        '${DurationUtils.formatDuration(_player.duration.value)}',
        maxLines: 1,
        style: TextStyle(
          color: Colors.white.withValues(alpha: 0.92),
          fontSize: fontSize,
          height: 1.0,
        ),
      );
    });
  }

  /// 倍速:与视频页一致的文本菜单
  Widget _speedButton({double width = 52}) {
    return Obx(() {
      final speed = _player.playbackSpeed;
      return PopupMenuButton<double>(
        tooltip: '倍速',
        requestFocus: false,
        initialValue: speed,
        padding: EdgeInsets.zero,
        color: Colors.black.withValues(alpha: 0.85),
        itemBuilder: (context) => _player.speedList
            .map(
              (e) => PopupMenuItem<double>(
                height: 35,
                padding: const EdgeInsets.only(left: 30),
                value: e,
                onTap: () {
                  _player.setPlaybackSpeed(e);
                  _pokeBar();
                },
                child: Text(
                  '${e}X',
                  style: const TextStyle(color: Colors.white, fontSize: 13),
                ),
              ),
            )
            .toList(),
        child: SizedBox(
          width: width,
          height: 32,
          child: Center(
            child: Text(
              '${speed}X',
              style: const TextStyle(color: Colors.white, fontSize: 13),
            ),
          ),
        ),
      );
    });
  }

  /// 音量滑条(仅宽屏显示;窄屏点图标静音或滚轮调音量)
  Widget _volumeSlider() {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: SizedBox(
        width: 78,
        height: 30,
        child: Obx(() {
          final maxV = _player.maxVolume;
          final v = _player.volume.value.clamp(0.0, maxV);
          return SliderTheme(
            data: const SliderThemeData(
              trackHeight: 2.5,
              activeTrackColor: Color(0xFFFB7299),
              inactiveTrackColor: Color(0x33FFFFFF),
              thumbColor: Color(0xFFFB7299),
              overlayColor: Color(0x33FB7299),
              thumbShape: RoundSliderThumbShape(enabledThumbRadius: 4.5),
              overlayShape: RoundSliderOverlayShape(overlayRadius: 10),
            ),
            child: Slider(
              value: v,
              max: maxV <= 0 ? 1 : maxV,
              onChanged: (nv) {
                _player.setVolume(nv, showIndicator: false);
                _pokeBar();
              },
            ),
          );
        }),
      ),
    );
  }

  /// 音量图标:点击静音 / 恢复,滚轮微调(与视频页音量按钮一致)
  Widget _volumeIcon({double width = 38}) {
    return Obx(() {
      final volume = _player.volume.value;
      final maxVolume = _player.maxVolume;
      final icon = volume <= 0.001
          ? Icons.volume_off
          : (volume < maxVolume * 0.5 ? Icons.volume_down : Icons.volume_up);
      return Listener(
        onPointerSignal: (event) {
          if (event is PointerScrollEvent && maxVolume > 0) {
            final next = (volume + (event.scrollDelta.dy > 0 ? -0.05 : 0.05))
                .clamp(0.0, maxVolume);
            _player.setVolume(next, showIndicator: false);
            _pokeBar();
          }
        },
        child: _barButton(
          tooltip:
              '音量 ${(maxVolume <= 0 ? 0 : (volume / maxVolume * 100)).round()}%',
          width: width,
          onTap: () {
            if (volume > 0) {
              _lastVolume = volume;
              _player.setVolume(0, showIndicator: false);
            } else {
              _player.setVolume(
                _lastVolume > 0 ? _lastVolume : maxVolume / 2,
                showIndicator: false,
              );
            }
            _pokeBar();
          },
          icon: Icon(icon, color: Colors.white, size: 22),
        ),
      );
    });
  }

  /// 弹幕显示开关(一键开关,不用进设置)
  Widget _danmakuButton({double width = 38}) {
    return Obx(
      () => _barButton(
        tooltip: '弹幕开关',
        width: width,
        onTap: () {
          _player.enableShowDanmaku.toggle();
          _pokeBar();
        },
        icon: Icon(
          _player.enableShowDanmaku.value
              ? Icons.subtitles
              : Icons.subtitles_off_outlined,
          color: Colors.white,
          size: 22,
        ),
      ),
    );
  }

  /// 高能热度曲线悬浮层:开启后一直存在;播放条显示时停在轨道正上方,
  /// 播放条隐藏时沿底部平滑下降贴到视频底边;再次显示时平滑升回轨道上方。
  Widget _buildDmTrendOverlay() {
    return Obx(() {
      if (!_controller.feedDmChart.value) return const SizedBox.shrink();
      final values = _controller.dmTrend.value?.dataOrNull;
      if (values == null || values.isEmpty) return const SizedBox.shrink();
      final dmCid = _controller.dmTrendCid;
      if (dmCid == null || dmCid != _player.cid) {
        return const SizedBox.shrink();
      }
      final dur = _player.duration.value;
      final barShown = _showBar.value || !_playing.value || _hovering.value;
      final trackBottom = _curveTrackBottom.value;
      final ratio = dur > 0
          ? (_player.progress / dur).clamp(0.0, 1.0).toDouble()
          : 0.0;
      return AnimatedPositioned(
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOutCubic,
        left: 16,
        right: 16,
        bottom: barShown ? trackBottom : 0.0,
        height: barShown ? 26 : 18,
        child: IgnorePointer(
          child: RepaintBoundary(
            child: CustomPaint(
              painter: _DmTrendPainter(values, ratio),
              size: Size.infinite,
            ),
          ),
        ),
      );
    });
  }

  /// 测量轨道顶面相对底部控制条底边的距离(坐标在同一控制条内,不受滑动影响),
  /// 换算成曲线底边 bottom;只在布局变化后的帧末执行,值变化才通知重建。
  void _scheduleMeasureCurveAnchor() {
    if (_curveMeasureScheduled) return;
    _curveMeasureScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _curveMeasureScheduled = false;
      if (!mounted) return;
      final barBox =
          _controlBarKey.currentContext?.findRenderObject() as RenderBox?;
      final trackBox =
          _trackKey.currentContext?.findRenderObject() as RenderBox?;
      if (barBox == null ||
          trackBox == null ||
          !barBox.hasSize ||
          !trackBox.hasSize ||
          barBox.size.height <= 0 ||
          trackBox.size.width <= 0) {
        return;
      }
      final origin = trackBox.localToGlobal(Offset.zero, ancestor: barBox);
      final trackBoxTopAboveBarBottom = barBox.size.height - origin.dy;
      final paintedTrackTopAboveBarBottom =
          trackBoxTopAboveBarBottom - (trackBox.size.height - 3.5) / 2;
      final next = paintedTrackTopAboveBarBottom + 2.0;
      if (next.isFinite &&
          next > 8 &&
          (next - _curveTrackBottom.value).abs() > 0.25) {
        _curveTrackBottom.value = next;
      }
    });
  }

  /// 进度条上方的帧预览缩略图(约 120x68dp,圆角轻阴影,复用 VideoShotImage 自带雪碧图裁切与时间标签):
  /// 水平居中指针,靠近进度条边缘时向另一侧翻转避免越界;雪碧图未就绪时退化为时间胶囊。
  Widget _buildSeekPreview(double barW, int targetSec, int durSec) {
    final _ = _previewSizeTick.value;
    final data = _controller.videoShot.value?.dataOrNull;
    final label = DurationUtils.formatDuration(targetSec);
    final safeDur = durSec > 0 ? durSec : 1;
    final pointerX = (targetSec / safeDur * barW).clamp(0.0, barW).toDouble();

    if (data != null &&
        data.image.isNotEmpty &&
        data.index.length > 1) {
      final imgXSize = data.imgXSize;
      final imgYSize = data.imgYSize;
      const h = 68.0;
      final hasSize = imgXSize > 0 && imgYSize > 0;
      final w = hasSize ? h * imgXSize / imgYSize : 120.0;
      final cols = data.imgXLen > 0 ? data.imgXLen : 10;
      final perPage = data.totalPerImage > 0 ? data.totalPerImage : cols * 10;
      final maxFrame = data.index.length - 2 > 0 ? data.index.length - 2 : 0;
      final frame = _controller.previewFrameIndex.value.clamp(0, maxFrame);
      final pageIndex = (frame ~/ perPage).clamp(0, data.image.length - 1);
      final align = frame % perPage;
      final x = align % cols;
      final y = align ~/ cols;
      final url = data.image[pageIndex];

      var left = pointerX - w / 2;
      if (left < 0) {
        left = pointerX + 10;
      } else if (left + w > barW) {
        left = pointerX - w - 10;
      }
      left = left.clamp(0.0, math.max(0.0, barW - w)).toDouble();

      return Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned(
            left: left,
            bottom: 44,
            width: w,
            height: h,
            child: RepaintBoundary(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: const Color(0xE618181B),
                  borderRadius: BorderRadius.circular(10),
                  boxShadow: const [
                    BoxShadow(
                      color: Colors.black54,
                      blurRadius: 10,
                      offset: Offset(0, 3),
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Text(
                        label,
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: 12,
                        ),
                      ),
                      VideoShotImage(
                        key: ValueKey(url),
                        imageCache: _controller.previewCache,
                        url: url,
                        x: x,
                        y: y,
                        imgXSize: imgXSize,
                        imgYSize: imgYSize,
                        height: h,
                        onSetSize: (xSize, ySize) {
                          data
                            ..imgXSize = xSize
                            ..imgYSize = ySize;
                          if (mounted) _previewSizeTick.value++;
                        },
                        isMounted: () => mounted,
                        position: label,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    }

    // 缩略图未就绪/无数据:给轻量时间浮标
    final left = (pointerX - 34)
        .clamp(0.0, math.max(0.0, barW - 68))
        .toDouble();
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned(
          left: left,
          bottom: 44,
          child: Container(
            width: 68,
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: const Color(0xD9141418),
              borderRadius: BorderRadius.circular(7),
            ),
            child: Text(
              label,
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ),
        ),
      ],
    );
  }

  /// 弹幕设置:展开与视频页一致的弹幕样式面板
  Widget _danmakuSettingButton({double width = 38}) {
    return _barButton(
      tooltip: '弹幕设置',
      width: width,
      onTap: () {
        _probeOpen.toggle();
        if (_probeOpen.value) _feedOptOpen.value = false;
        _pokeBar();
      },
      icon: const Icon(Icons.tune, color: Colors.white, size: 22),
    );
  }

  /// 播放增强开关面板入口:帧预览 / 高能进度条 / 自动续播 / 自动连播
  Widget _feedOptionButton({double width = 38}) {
    return Obx(
      () => _barButton(
        tooltip: '播放与预览设置',
        width: width,
        onTap: () {
          _feedOptOpen.toggle();
          if (_feedOptOpen.value) _probeOpen.value = false;
          _pokeBar();
        },
        icon: Icon(
          Icons.playlist_play_rounded,
          color: _feedOptOpen.value
              ? const Color(0xFFFB7299)
              : Colors.white,
          size: 24,
        ),
      ),
    );
  }

  /// 当前这条视频的文字层(**常驻,画在视频层之上**)。
  /// 之前把它放在 PageView 的每一页里,会被 BoxFit.contain 的视频连同黑边
  /// 一起盖住 —— 用户看到的就是"UP 名称与简介被视频遮挡"。
  Widget _buildTextOverlay(double bottomInset) {
    return Obx(() {
      final index = _currentIndex.value;
      final list = _controller.feedList;
      final loading = _player.dataStatus.value == .loading;
      if (index < 0 || index >= list.length) {
        return loading
            ? const Center(
                child: CircularProgressIndicator(color: Colors.white),
              )
            : const SizedBox.shrink();
      }
      final item = list[index];
      final detail = _controller.details[index];
      final error = _controller.playerError.value;
      final title = detail?.title ?? item.title;
      final upName = detail?.owner?.name ?? item.owner.name ?? '';
      final mid = detail?.owner?.mid ?? item.owner.mid;
      return Stack(
        fit: StackFit.expand,
        children: [
          if (loading)
            const Center(
              child: CircularProgressIndicator(color: Colors.white),
            ),
          if (error.isNotEmpty)
            Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 48),
                child: Text(
                  error,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70, fontSize: 13),
                ),
              ),
            ),
          // 顶栏左侧: 单行省略视频标题(白字 + 阴影, 不拦截手势/返回按钮)
          Positioned(
            top: 12,
            left: 16,
            right: 72,
            child: IgnorePointer(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  height: 1.35,
                  shadows: [
                    Shadow(
                      color: Colors.black87,
                      blurRadius: 6,
                      offset: Offset(0, 1),
                    ),
                    Shadow(color: Colors.black54, blurRadius: 14),
                  ],
                ),
              ),
            ),
          ),
          // 底部: @UP 主昵称, 整行可点进空间(桌面 hover 提示与下划线高亮)
          Positioned(
            left: 10,
            right: 96,
            bottom: bottomInset,
            child: Align(
              alignment: Alignment.centerLeft,
              child: _UpNameLink(
                name: upName,
                onTap: mid != null && mid > 0
                    ? () => Get.toNamed('/member?mid=$mid')
                    : null,
              ),
            ),
          ),
        ],
      );
    });
  }

  /// 右侧操作栏。**独立成层并排在视频层之后**,才不会被视频纹理盖住。
  /// 右侧操作栏(B站官方精选页样式)。**独立成层并排在视频层之后**,才不会被视频纹理盖住。
  Widget _buildActionRail(double bottomInset) {
    return Obx(() {
      final index = _currentIndex.value;
      final list = _controller.feedList;
      if (index < 0 || index >= list.length) return const SizedBox.shrink();
      final item = list[index];
      final detail = _controller.details[index];
      final liked = _controller.liked[index] ?? false;
      final coined = _controller.coined[index] ?? false;
      final faved = _controller.faved[index] ?? false;
      final replyOpen =
          _controller.showReply.value &&
          item.bvid != null &&
          _controller.replyBvid.value == item.bvid;
      return Positioned(
        right: 12,
        bottom: bottomInset,
        child: FeatureFeedActionRail(
          // 切到另一条视频时销毁旧动画 State, 避免长按中途残留状态带到新视频
          key: ValueKey('rail_${item.bvid}_$index'),
          liked: liked,
          coined: coined,
          faved: faved,
          replyOpen: replyOpen,
          likeText: _fmt(detail?.stat?.like ?? item.stat.like),
          coinText: _fmt(detail?.stat?.coin),
          favText: _fmt(detail?.stat?.favorite),
          replyText: _fmt(detail?.stat?.reply ?? item.stat.danmu),
          shareText: _fmt(detail?.stat?.share),
          onTapLike: () => _controller.toggleLike(index),
          onTapCoin: () => _showCoinPanel(index),
          onTapFav: () => _controller.toggleFav(index),
          onTapReply: () => _controller.openReply(index),
          onTapShare: () => _showShareDialog(index),
          onTapMore: () => _openDetail(item),
          // 长按点赞走满胶囊进度后触发一键三连
          onTriple: () => _controller.triple(index),
        ),
      );
    });
  }

  /// 分享弹窗: 与视频详情页分享面板同一套动作(复制链接/其它app/分享/动态/消息)。
  void _showShareDialog(int index) {
    final list = _controller.feedList;
    if (index < 0 || index >= list.length) return;
    final item = list[index];
    final detail = _controller.details[index];
    final bvid = item.bvid;
    if (bvid == null) return;
    final videoUrl = _controller.shareLink(index);
    final title = detail?.title ?? item.title;
    final pic = detail?.pic ?? item.cover;
    final ownerName = detail?.owner?.name ?? item.owner.name ?? '';
    final mid = detail?.owner?.mid ?? item.owner.mid;
    final aid = detail?.aid ?? item.aid;

    Widget tile(String text, VoidCallback onTap) => ListTile(
      dense: true,
      title: Text(text, style: const TextStyle(fontSize: 14)),
      onTap: () {
        Get.back();
        onTap();
      },
    );

    showDialog(
      context: context,
      builder: (_) => SimpleDialog(
        clipBehavior: Clip.hardEdge,
        contentPadding: const EdgeInsets.symmetric(vertical: 12),
        children: [
          tile('复制链接', () => Utils.copyText(videoUrl)),
          if (PlatformUtils.isMobile) ...[
            tile('其它app打开', () => PiliAndroidHelper.openUrl(videoUrl)),
            tile(
              '分享视频',
              () => ShareUtils.shareText('$title UP主: $ownerName - $videoUrl'),
            ),
          ],
          if (_controller.isLogin && aid != null) ...[
            tile('分享至动态', () {
              showModalBottomSheet(
                context: context,
                isScrollControlled: true,
                useSafeArea: true,
                builder: (_) => RepostPanel(
                  rid: aid,
                  dynType: 8,
                  pic: pic,
                  title: title,
                  uname: ownerName,
                  replyInfo: (oid: aid, replyType: VideoType.ugc.replyType),
                  mentionItem: detail?.owner?.mentionItem,
                ),
              );
            }),
            tile('分享至消息', () {
              try {
                PageUtils.pmShare(
                  context,
                  content: {
                    'id': aid.toString(),
                    'title': title,
                    'headline': title,
                    'source': 5,
                    'thumb': pic ?? '',
                    'author': ownerName,
                    'author_id': (mid ?? 0).toString(),
                  },
                );
              } catch (e) {
                SmartDialog.showToast(e.toString());
              }
            }),
          ],
        ],
      ),
    );
  }

  /// 投币:用**原版**的投币面板(带 1币/2币 与「同时点赞」),与视频详情页一致
  void _showCoinPanel(int index) {
    if (!_controller.isLogin) {
      SmartDialog.showToast('请先登录');
      return;
    }
    if (_controller.coined[index] ?? false) {
      SmartDialog.showToast('已经投过币啦');
      return;
    }
    final detail = _controller.details[index];
    PayCoinsPage.toPayCoinsPage(
      onPayCoin: (coin, coinWithLike) =>
          _controller.coin(index, coin, coinWithLike: coinWithLike),
      hasCoin: _controller.coined[index] ?? false,
      // copyright == 1 才允许投币;拿不到详情时按允许处理
      hasCopyright: (detail?.copyright ?? 1) == 1,
    );
  }

  void _openDetail(BaseRcmdVideoItemModel item) {
    final bvid = item.bvid;
    if (bvid == null) return;
    PageUtils.toVideoPage(
      bvid: bvid,
      cid: item.cid ?? 0,
      title: item.title,
      cover: item.cover,
      dimension: null,
    );
  }
}

/// 底部 @UP 主昵称链接: 整行可点, 桌面 hover 显示 Tooltip + 手型光标 + 高亮。
class _UpNameLink extends StatefulWidget {
  const _UpNameLink({required this.name, this.onTap});

  final String name;
  final VoidCallback? onTap;

  @override
  State<_UpNameLink> createState() => _UpNameLinkState();
}

class _UpNameLinkState extends State<_UpNameLink> {
  bool _hovered = false;

  void _setHover(bool value) {
    if (value != _hovered && mounted) setState(() => _hovered = value);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.name.isEmpty) return const SizedBox.shrink();
    final primary = Theme.of(context).colorScheme.primary;
    final fg = _hovered ? primary : Colors.white;

    final content = MouseRegion(
      cursor: widget.onTap != null
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      onEnter: (_) => _setHover(true),
      onExit: (_) => _setHover(false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          decoration: BoxDecoration(
            color: _hovered
                ? Colors.white.withValues(alpha: 0.16)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  '@${widget.name}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: fg,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    height: 1.25,
                    decoration: TextDecoration.underline,
                    decorationColor: fg,
                    decorationThickness: 1.2,
                    shadows: const [
                      Shadow(
                        color: Colors.black87,
                        blurRadius: 4,
                        offset: Offset(0, 1),
                      ),
                      Shadow(color: Colors.black54, blurRadius: 8),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    // 仅桌面端加悬停 Tooltip, 触屏直接点击跳转
    if (PlatformUtils.isDesktop) {
      return Tooltip(
        message: '进入 UP 主主页',
                waitDuration: const Duration(milliseconds: 400),
        child: content,
      );
    }
    return content;
  }
}

/// 帧预览宿主:离开/松手后用 150ms 淡出再卸载子树,期间保留最后一帧不闪空;
/// 悬停快速移动时只更新 targetSec,子树局部 AnimatedOpacity 过渡,不重建整页。
class _SeekPreviewHost extends StatefulWidget {
  const _SeekPreviewHost({
    required this.barW,
    required this.targetSec,
    required this.builder,
  });

  final double barW;
  final int targetSec;
  final Widget Function(int sec) builder;

  @override
  State<_SeekPreviewHost> createState() => _SeekPreviewHostState();
}

class _SeekPreviewHostState extends State<_SeekPreviewHost> {
  Timer? _hideTimer;
  int _shownSec = -1;
  bool _keepAlive = false;

  @override
  void initState() {
    super.initState();
    _sync(widget.targetSec);
  }

  @override
  void didUpdateWidget(covariant _SeekPreviewHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync(widget.targetSec);
  }

  void _sync(int target) {
    if (target >= 0) {
      _hideTimer?.cancel();
      _hideTimer = null;
      _shownSec = target;
      _keepAlive = true;
      return;
    }
    if (!_keepAlive || _hideTimer != null) return;
    _hideTimer = Timer(const Duration(milliseconds: 150), () {
      _hideTimer = null;
      if (!mounted) return;
      setState(() => _keepAlive = false);
    });
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_keepAlive || _shownSec < 0) return const SizedBox.shrink();
    return AnimatedOpacity(
      opacity: widget.targetSec >= 0 ? 1.0 : 0.0,
      duration: const Duration(milliseconds: 150),
      curve: Curves.easeOut,
      child: RepaintBoundary(
        child: Obx(() => widget.builder(_shownSec)),
      ),
    );
  }
}

/// 高能热度面积曲线(CustomPaint 贝塞尔平滑;Path 按 values 身份与 size 缓存,
/// 播放 position 变化只重绘裁剪区与竖向游标,绝不重建 Path):
/// - 底轨:低透明度主题粉/白面积 + 细线
/// - 已观看覆盖区:clipRect 裁剪为主题粉(#FB7299)渐变面积 + 描边
/// - 当前位置:一条主题色竖线游标
class _DmTrendPainter extends CustomPainter {
  _DmTrendPainter(this.values, this.progressRatio);

  /// 已归一化到 [0, 1] 的热度序列
  final List<double> values;

  /// 当前播放进度 0..1
  final double progressRatio;

  static List<double>? _cachedValues;
  static Size? _cachedSize;
  static Path? _cachedLine;
  static Path? _cachedFill;

  static const Color _pink = Color(0xFFFB7299);

  void _ensurePaths(Size size) {
    if (identical(_cachedValues, values) &&
        _cachedSize == size &&
        _cachedLine != null &&
        _cachedFill != null) {
      return;
    }
    final line = Path();
    final count = values.length;
    if (count >= 2) {
      final stepX = size.width / (count - 1);
      double yAt(int i) =>
          size.height - 1.2 - values[i].clamp(0.0, 1.0) * (size.height - 2.4);
      line.moveTo(0, yAt(0));
      for (var i = 1; i < count; i++) {
        final prevX = (i - 1) * stepX;
        final currX = i * stepX;
        final prevY = yAt(i - 1);
        final currY = yAt(i);
        final midX = (prevX + currX) / 2;
        line.cubicTo(midX, prevY, midX, currY, currX, currY);
      }
    }
    final fill = Path.from(line)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();

    _cachedValues = values;
    _cachedSize = size;
    _cachedLine = line;
    _cachedFill = fill;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (values.length < 2 || size.width <= 0 || size.height <= 0) return;
    _ensurePaths(size);
    final line = _cachedLine!;
    final fill = _cachedFill!;
    final ratio = progressRatio.clamp(0.0, 1.0).toDouble();

    // 1) 底轨:未观看部分低透明度面积 + 细描边 + 底线
    canvas
      ..drawPath(
        fill,
        Paint()..color = _pink.withValues(alpha: 0.14),
      )
      ..drawPath(
        line,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.1
          ..strokeJoin = StrokeJoin.round
          ..strokeCap = StrokeCap.round
          ..color = Colors.white.withValues(alpha: 0.38),
      )
      ..drawLine(
        Offset(0, size.height - 0.6),
        Offset(size.width, size.height - 0.6),
        Paint()
          ..strokeWidth = 1.0
          ..color = Colors.white.withValues(alpha: 0.24),
      );

    // 2) 已观看覆盖区:裁剪绘制主题粉渐变面积与实线
    if (ratio > 0) {
      canvas
        ..save()
        ..clipRect(Rect.fromLTWH(0, 0, size.width * ratio, size.height))
        ..drawPath(
          fill,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                _pink.withValues(alpha: 0.62),
                _pink.withValues(alpha: 0.16),
              ],
            ).createShader(Rect.fromLTWH(0, 0, size.width, size.height)),
        )
        ..drawPath(
          line,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5
            ..strokeJoin = StrokeJoin.round
            ..strokeCap = StrokeCap.round
            ..color = _pink,
        )
        ..restore();
    }

    // 3) 当前播放位置竖线游标
    final cx = size.width * ratio;
    canvas.drawLine(
      Offset(cx, 0.5),
      Offset(cx, size.height),
      Paint()
        ..strokeWidth = 1.4
        ..strokeCap = StrokeCap.round
        ..color = _pink,
    );
  }

  @override
  bool shouldRepaint(covariant _DmTrendPainter oldDelegate) =>
      !identical(oldDelegate.values, values) ||
      oldDelegate.progressRatio != progressRatio;
}

/// 精选页播放增强开关面板(内联 Stack 渲染,不依赖 navigator)
class _FeedOptionPanel extends StatelessWidget {
  const _FeedOptionPanel({required this.controller, required this.onClose});

  final FeatureFeedController controller;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    const titleStyle = TextStyle(color: Colors.white, fontSize: 13);
    const subStyle = TextStyle(color: Colors.white54, fontSize: 11);
    return Material(
      color: const Color(0xF21E1E22),
      borderRadius: BorderRadius.circular(12),
      elevation: 8,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text(
                    '播放与预览',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                IconButton(
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  tooltip: '收起',
                  onPressed: onClose,
                  icon: const Icon(
                    Icons.close,
                    color: Colors.white70,
                    size: 18,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            Obx(
              () => SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                activeThumbColor: const Color(0xFFFB7299),
                title: const Text('帧预览', style: titleStyle),
                subtitle: const Text('悬停或拖动进度条显示视频缩略图', style: subStyle),
                value: controller.feedSeekPreview.value,
                onChanged: controller.setFeedSeekPreview,
              ),
            ),
            Obx(
              () => SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                activeThumbColor: const Color(0xFFFB7299),
                title: const Text('高能进度条', style: titleStyle),
                subtitle: const Text('显示弹幕热度曲线,随播放条显隐平滑升降', style: subStyle),
                value: controller.feedDmChart.value,
                onChanged: controller.setFeedDmChart,
              ),
            ),
            Obx(
              () => SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                activeThumbColor: const Color(0xFFFB7299),
                title: const Text('自动续播', style: titleStyle),
                subtitle: const Text('再次刷到已看过的视频时从上次位置继续', style: subStyle),
                value: controller.feedAutoResume.value,
                onChanged: controller.setFeedAutoResume,
              ),
            ),
            Obx(
              () => SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                activeThumbColor: const Color(0xFFFB7299),
                title: const Text('自动连播', style: titleStyle),
                subtitle: const Text('当前视频播完后自动播放下一条', style: subStyle),
                value: controller.feedAutoNext.value,
                onChanged: controller.setFeedAutoNext,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 弹幕设置面板:改完即时生效(updateOption)并写回偏好。
/// 与视频页共用同一套 DanmakuOptions / danmakuOpacity,所以两边同步。
class _DanmakuSettingPanel extends StatelessWidget {
  const _DanmakuSettingPanel({this.onClose});

  final VoidCallback? onClose;

  PlPlayerController get _player => PlPlayerController.getInstance();

  void _apply() {
    _player.danmakuController?.updateOption(
      DanmakuOptions.get(notFullscreen: true),
    );
  }

  @override
  Widget build(BuildContext context) {
    const labelStyle = TextStyle(color: Colors.white, fontSize: 13);
    return Material(
      color: const Color(0xF21E1E22),
      borderRadius: BorderRadius.circular(12),
      elevation: 8,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text(
                    '弹幕设置',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                IconButton(
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  tooltip: '收起',
                  onPressed: onClose,
                  icon: const Icon(
                    Icons.close,
                    color: Colors.white70,
                    size: 18,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            Obx(
              () => SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: const Text('显示弹幕', style: labelStyle),
                value: _player.enableShowDanmaku.value,
                onChanged: (v) {
                  _player.enableShowDanmaku.value = v;
                  GStorage.setting.put(SettingBoxKey.enableShowDanmaku, v);
                },
              ),
            ),
            Obx(
              () => _slider(
                label:
                    '不透明度 '
                    '${(_player.danmakuOpacity.value * 100).toStringAsFixed(0)}%',
                value: _player.danmakuOpacity.value.clamp(0.0, 1.0),
                min: 0,
                max: 1,
                onChanged: (v) {
                  _player.danmakuOpacity.value = v;
                  DanmakuOptions.save(v);
                },
              ),
            ),
            _slider(
              label:
                  '字体大小 '
                  '${(DanmakuOptions.danmakuFontScale * 100).toStringAsFixed(0)}%',
              value: DanmakuOptions.danmakuFontScale.clamp(0.5, 2.0),
              min: 0.5,
              max: 2.0,
              onChanged: (v) {
                DanmakuOptions.danmakuFontScale = v;
                DanmakuOptions.save(_player.danmakuOpacity.value);
                _apply();
              },
            ),
            _slider(
              label:
                  '显示区域 '
                  '${(DanmakuOptions.danmakuShowArea * 100).toStringAsFixed(0)}%',
              value: DanmakuOptions.danmakuShowArea.clamp(0.1, 1.0),
              min: 0.1,
              max: 1.0,
              onChanged: (v) {
                DanmakuOptions.danmakuShowArea = v;
                DanmakuOptions.save(_player.danmakuOpacity.value);
                _apply();
              },
            ),
            const SizedBox(height: 4),
          ],
        ),
      ),
    );
  }

  Widget _slider({
    required String label,
    required double value,
    required double min,
    required double max,
    required ValueChanged<double> onChanged,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(color: Colors.white70, fontSize: 12),
        ),
        SliderTheme(
          data: const SliderThemeData(
            trackHeight: 2,
            activeTrackColor: Color(0xFFFB7299),
            thumbColor: Color(0xFFFB7299),
            overlayColor: Color(0x33FB7299),
            thumbShape: RoundSliderThumbShape(enabledThumbRadius: 6),
            overlayShape: RoundSliderOverlayShape(overlayRadius: 12),
          ),
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            onChanged: onChanged,
          ),
        ),
      ],
    );
  }
}
