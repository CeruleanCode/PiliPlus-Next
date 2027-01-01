import 'dart:async';
import 'dart:math' as math;

import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:material_ui/material_ui.dart';
import 'package:font_awesome_flutter/font_awesome_flutter.dart';

/// 精选页右侧竖排按钮组(B站官方精选页样式)
/// 上到下: 点赞 / 投币 / 收藏 (外圈一键三连胶囊进度条) -> 分享 / 评论 / 更多
/// 长按点赞蓄力: 外圈胶囊进度 0 -> 1 (1s), 走满短暂停留后收束淡出并播放三连图标序列;
/// 提前松手: 进度沿同一路径逆向回退到 0 后淡出底轨, 不触发三连。
class FeatureFeedActionRail extends StatefulWidget {
  const FeatureFeedActionRail({
    super.key,
    required this.liked,
    required this.coined,
    required this.faved,
    required this.replyOpen,
    required this.likeText,
    required this.coinText,
    required this.favText,
    required this.replyText,
    required this.shareText,
    required this.onTapLike,
    required this.onTapCoin,
    required this.onTapFav,
    required this.onTapReply,
    required this.onTapShare,
    required this.onTapMore,
    required this.onTriple,
  });

  final bool liked;
  final bool coined;
  final bool faved;
  final bool replyOpen;
  final String likeText;
  final String coinText;
  final String favText;
  final String replyText;
  final String shareText;
  final VoidCallback onTapLike;
  final VoidCallback onTapCoin;
  final VoidCallback onTapFav;
  final VoidCallback onTapReply;
  final VoidCallback onTapShare;
  final VoidCallback onTapMore;
  final VoidCallback onTriple;

  @override
  State<FeatureFeedActionRail> createState() => _FeatureFeedActionRailState();
}

enum _RailPhase { idle, arming, charging, reversing, hold, triple }

class _FeatureFeedActionRailState extends State<FeatureFeedActionRail>
    with TickerProviderStateMixin {
  static const Duration _armDelay = Duration(milliseconds: 150);
  static const Duration _chargeDuration = Duration(milliseconds: 1000);
  static const Duration _holdDuration = Duration(milliseconds: 120);
  static const Duration _retractDuration = Duration(milliseconds: 260);
  static const Duration _tripleDuration = Duration(milliseconds: 900);

  late final AnimationController _chargeCtrl = AnimationController(
    vsync: this,
    duration: _chargeDuration,
  )..addStatusListener(_onChargeStatus);
  late final AnimationController _ringCtrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
  );
  late final AnimationController _retractCtrl = AnimationController(
    vsync: this,
    duration: _retractDuration,
  );
  late final AnimationController _tripleCtrl = AnimationController(
    vsync: this,
    duration: _tripleDuration,
  )..addStatusListener(_onTripleStatus);

  Timer? _armTimer;
  Timer? _holdTimer;
  _RailPhase _phase = _RailPhase.idle;
  bool _tapOnly = false;

  static const _iconShadows = <Shadow>[
    Shadow(color: Colors.black87, blurRadius: 5, offset: Offset(0, 1)),
    Shadow(color: Colors.black45, blurRadius: 10),
  ];

  // 三个图标序列的区间(在 900ms 内依次错开约 100ms)
  static const Interval _likeInterval = Interval(0.0, 0.40, curve: Curves.linear);
  static const Interval _coinInterval = Interval(0.11, 0.53, curve: Curves.linear);
  static const Interval _favInterval = Interval(0.23, 0.66, curve: Curves.linear);

  @override
  void dispose() {
    _armTimer?.cancel();
    _holdTimer?.cancel();
    _chargeCtrl.dispose();
    _ringCtrl.dispose();
    _retractCtrl.dispose();
    _tripleCtrl.dispose();
    super.dispose();
  }

  void _onChargeStatus(AnimationStatus status) {
    if (!mounted) return;
    if (status == AnimationStatus.completed && _phase == _RailPhase.charging) {
      _onChargeFull();
    } else if (status == AnimationStatus.dismissed && _phase == _RailPhase.reversing) {
      // 回退到 0 后再淡出底轨
      setState(() => _phase = _RailPhase.idle);
      _ringCtrl.reverse();
    }
  }

  void _onTripleStatus(AnimationStatus status) {
    if (!mounted) return;
    if (status == AnimationStatus.completed && _phase == _RailPhase.triple) {
      setState(() {
        _phase = _RailPhase.idle;
        _chargeCtrl.value = 0;
        _retractCtrl.value = 0;
        _ringCtrl.value = 0;
      });
    }
  }

  void _onLikeDown() {
    _armTimer?.cancel();
    _holdTimer?.cancel();
    final busy = _phase == _RailPhase.hold || _phase == _RailPhase.triple;
    _tapOnly = busy;
    if (busy) return;
    if (_phase == _RailPhase.reversing) {
      // 回退途中再次按下: 重置为一次全新蓄力
      _chargeCtrl
        ..stop()
        ..value = 0;
    }
    setState(() => _phase = _RailPhase.arming);
    _armTimer = Timer(_armDelay, _beginCharge);
  }

  void _beginCharge() {
    if (!mounted || _phase != _RailPhase.arming) return;
    _retractCtrl.value = 0;
    _ringCtrl.forward();
    setState(() => _phase = _RailPhase.charging);
    _chargeCtrl.forward(from: 0);
  }

  void _onLikeUp() => _handleLikeRelease(cancelled: false);

  void _onLikeCancel() => _handleLikeRelease(cancelled: true);

  void _handleLikeRelease({required bool cancelled}) {
    _armTimer?.cancel();
    _armTimer = null;
    if (_tapOnly) {
      _tapOnly = false;
      if (!cancelled) widget.onTapLike();
      return;
    }
    switch (_phase) {
      case _RailPhase.arming:
        setState(() => _phase = _RailPhase.idle);
        if (!cancelled) widget.onTapLike();
      case _RailPhase.charging:
        _beginBacktrack();
      default:
        break;
    }
  }

  void _beginBacktrack() {
    final cur = _chargeCtrl.value.clamp(0.0, 1.0);
    if (cur <= 0.01) {
      _chargeCtrl.value = 0;
      setState(() => _phase = _RailPhase.idle);
      _ringCtrl.reverse();
      return;
    }
    setState(() => _phase = _RailPhase.reversing);
    // 按当前进度比例回退, 总时长控制在 250~380ms
    final ms = (260 + 120 * cur).round().clamp(250, 380);
    _chargeCtrl.animateBack(
      0.0,
      duration: Duration(milliseconds: ms),
      curve: Curves.easeOutCubic,
    );
  }

  void _onChargeFull() {
    setState(() => _phase = _RailPhase.hold);
    _holdTimer?.cancel();
    _holdTimer = Timer(_holdDuration, () {
      if (!mounted || _phase != _RailPhase.hold) return;
      // 走满短暂停留后: 触发三连业务 + 沿路径收束淡出 + 图标依次弹跳
      setState(() => _phase = _RailPhase.triple);
      _retractCtrl.forward(from: 0);
      _tripleCtrl.forward(from: 0);
      widget.onTriple();
    });
  }

  Widget _tip(String message, Widget child) {
    if (!PlatformUtils.isDesktop) return child;
    return Tooltip(
      message: message,
      triggerMode: TooltipTriggerMode.longPress,
      waitDuration: const Duration(milliseconds: 400),
      child: child,
    );
  }

  Widget _buildRingGroup() {
    final primary = Theme.of(context).colorScheme.primary;
    final ringAnim = Listenable.merge([_chargeCtrl, _ringCtrl, _retractCtrl]);
    // 胶囊按钮列在进度动画期间不随帧重建, 仅作 child 缓存传入
    final buttonsColumn = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _tip(
          '长按点赞一键三连',
          AnimatedBuilder(
            animation: _tripleCtrl,
            builder: (context, _) => _buildLikeButton(primary),
          ),
        ),
        const SizedBox(height: 16),
        _tip(
          '投币',
          AnimatedBuilder(
            animation: _tripleCtrl,
            builder: (context, _) => _buildCoinButton(primary),
          ),
        ),
        const SizedBox(height: 16),
        _tip(
          widget.faved ? '取消收藏' : '收藏',
          AnimatedBuilder(
            animation: _tripleCtrl,
            builder: (context, _) => _buildFavButton(primary),
          ),
        ),
      ],
    );

    return AnimatedBuilder(
      animation: ringAnim,
      builder: (context, child) {
        final inTriple = _phase == _RailPhase.triple;
        final retractT = _retractCtrl.value;
        final progress = inTriple
            ? (1.0 - Curves.easeIn.transform(retractT)).clamp(0.0, 1.0)
            : _chargeCtrl.value;
        final ringOpacity = _ringCtrl.value * (1.0 - retractT);
        return CustomPaint(
          painter: _CapsuleRingPainter(
            progress: progress,
            opacity: ringOpacity,
            trackColor: Colors.white,
            progressColor: primary,
            strokeWidth: 3,
          ),
          child: child,
        );
      },
      child: Padding(padding: const EdgeInsets.all(7), child: buttonsColumn),
    );
  }

  static final TweenSequence<double> _likeScaleSeq = TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween<double>(begin: 1.0, end: 1.38).chain(CurveTween(curve: Curves.easeOutBack)),
      weight: 45,
    ),
    TweenSequenceItem(
      tween: Tween<double>(begin: 1.38, end: 1.0).chain(CurveTween(curve: Curves.easeOut)),
      weight: 55,
    ),
  ]);

  static final TweenSequence<double> _favScaleSeq = TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween<double>(begin: 1.0, end: 1.48).chain(CurveTween(curve: Curves.easeOutBack)),
      weight: 45,
    ),
    TweenSequenceItem(
      tween: Tween<double>(begin: 1.48, end: 1.0).chain(CurveTween(curve: Curves.elasticOut)),
      weight: 55,
    ),
  ]);

  static Color _lerpTo(Color base, Color target, double t) =>
      Color.lerp(base, target, t) ?? target;

  static double _colorT(bool actual, bool reached, double rawT) {
    if (actual) return 1.0;
    if (!reached) return 0.0;
    return Curves.easeOut.transform((rawT / 0.24).clamp(0.0, 1.0)).clamp(0.0, 1.0);
  }

  Widget _buildLikeButton(Color primary) {
    final inSeq = _phase == _RailPhase.triple;
    final reached = inSeq && _tripleCtrl.value >= _likeInterval.begin;
    final tRaw = _likeInterval.transform(_tripleCtrl.value);
    final selected = widget.liked || reached;
    final scale = inSeq ? _likeScaleSeq.transform(tRaw) : 1.0;
    final icon = Icon(
      selected ? FontAwesomeIcons.solidThumbsUp : FontAwesomeIcons.thumbsUp,
      size: 30,
      color: _lerpTo(Colors.white, primary, _colorT(widget.liked, reached, tRaw)),
      shadows: _iconShadows,
    );
    return _ActionButtonShell(
      label: widget.likeText,
      onTapDown: _onLikeDown,
      onTapUp: _onLikeUp,
      onTapCancel: _onLikeCancel,
      icon: Transform.scale(scale: scale, child: icon),
    );
  }

  Widget _buildCoinButton(Color primary) {
    final inSeq = _phase == _RailPhase.triple;
    final reached = inSeq && _tripleCtrl.value >= _coinInterval.begin;
    final tRaw = _coinInterval.transform(_tripleCtrl.value);
    final angle = inSeq ? Curves.easeOutBack.transform(tRaw) * 2 * math.pi : 0.0;
    final scale = inSeq ? (1.0 + 0.22 * math.sin(tRaw * math.pi)) : 1.0;
    return _ActionButtonShell(
      label: widget.coinText,
      onTap: widget.onTapCoin,
      icon: Transform.rotate(
        angle: angle,
        child: Transform.scale(
          scale: scale,
          child: _CoinGlyph(
            color: _lerpTo(Colors.white, primary, _colorT(widget.coined, reached, tRaw)),
            shadows: _iconShadows,
          ),
        ),
      ),
    );
  }

  Widget _buildFavButton(Color primary) {
    final inSeq = _phase == _RailPhase.triple;
    final reached = inSeq && _tripleCtrl.value >= _favInterval.begin;
    final tRaw = _favInterval.transform(_tripleCtrl.value);
    final selected = widget.faved || reached;
    final scale = inSeq ? _favScaleSeq.transform(tRaw) : 1.0;
    return _ActionButtonShell(
      label: widget.favText,
      onTap: widget.onTapFav,
      icon: Transform.scale(
        scale: scale,
        child: Icon(
          selected ? FontAwesomeIcons.solidStar : FontAwesomeIcons.star,
          size: 30,
          color: _lerpTo(Colors.white, primary, _colorT(widget.faved, reached, tRaw)),
          shadows: _iconShadows,
        ),
      ),
    );
  }
  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildRingGroup(),
        // 组内 padding 7 + 9 = 按钮视觉间距 16
        const SizedBox(height: 9),
        _tip(
          '分享',
          _ActionButtonShell(
            label: widget.shareText,
            onTap: widget.onTapShare,
            icon: const Icon(
              FontAwesomeIcons.shareFromSquare,
              size: 28,
              color: Colors.white,
              shadows: _iconShadows,
            ),
          ),
        ),
        const SizedBox(height: 16),
        _tip(
          '评论',
          _ActionButtonShell(
            label: widget.replyText,
            onTap: widget.onTapReply,
            icon: Icon(
              widget.replyOpen ? FontAwesomeIcons.solidComment : FontAwesomeIcons.comment,
              size: 28,
              color: widget.replyOpen ? primary : Colors.white,
              shadows: _iconShadows,
            ),
          ),
        ),
        const SizedBox(height: 16),
        _tip(
          '详情',
          _ActionButtonShell(
            label: '更多',
            onTap: widget.onTapMore,
            icon: const Icon(
              Icons.more_horiz,
              size: 30,
              color: Colors.white,
              shadows: _iconShadows,
            ),
          ),
        ),
      ],
    );
  }
}

/// 统一按钮骨架: 宽 56, 图标固定 32 高容器居中, 下方计数; 按下 100ms 轻微缩放
class _ActionButtonShell extends StatefulWidget {
  const _ActionButtonShell({
    required this.icon,
    required this.label,
    this.onTap,
    this.onTapDown,
    this.onTapUp,
    this.onTapCancel,
  });

  final Widget icon;
  final String label;
  final VoidCallback? onTap;
  final VoidCallback? onTapDown;
  final VoidCallback? onTapUp;
  final VoidCallback? onTapCancel;

  @override
  State<_ActionButtonShell> createState() => _ActionButtonShellState();
}

class _ActionButtonShellState extends State<_ActionButtonShell> {
  bool _pressed = false;

  void _setPressed(bool value) {
    if (_pressed != value && mounted) setState(() => _pressed = value);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTap,
      onTapDown: (_) {
        _setPressed(true);
        widget.onTapDown?.call();
      },
      onTapUp: (_) {
        _setPressed(false);
        widget.onTapUp?.call();
      },
      onTapCancel: () {
        _setPressed(false);
        widget.onTapCancel?.call();
      },
      child: AnimatedScale(
        scale: _pressed ? 0.88 : 1.0,
        duration: const Duration(milliseconds: 100),
        curve: Curves.easeOut,
        child: SizedBox(
          width: 56,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(height: 32, child: Center(child: widget.icon)),
              const SizedBox(height: 3),
              _CountLabel(widget.label),
            ],
          ),
        ),
      ),
    );
  }
}

/// 计数文字: 变化时淡入并轻微上移
class _CountLabel extends StatelessWidget {
  const _CountLabel(this.text);

  final String text;

  static final Animatable<Offset> _slide = Tween<Offset>(
    begin: const Offset(0, 0.3),
    end: Offset.zero,
  ).chain(CurveTween(curve: Curves.easeOutCubic));

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 240),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeIn,
      transitionBuilder: (child, animation) {
        return FadeTransition(
          opacity: animation,
          child: SlideTransition(position: _slide.animate(animation), child: child),
        );
      },
      child: Text(
        text,
        key: ValueKey<String>(text),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 11,
          height: 1.2,
          fontWeight: FontWeight.w500,
          shadows: [
            Shadow(color: Colors.black87, blurRadius: 4),
            Shadow(color: Colors.black54, blurRadius: 8),
          ],
        ),
      ),
    );
  }
}

/// 投币图标: B站圆形硬币描边 + 粗体 B
class _CoinGlyph extends StatelessWidget {
  const _CoinGlyph({required this.color, this.shadows});

  final Color color;
  final List<Shadow>? shadows;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 28,
      height: 28,
      child: DecoratedBox(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: color, width: 2.4),
          boxShadow: const [
            BoxShadow(color: Colors.black38, blurRadius: 4, offset: Offset(0, 1)),
          ],
        ),
        child: Center(
          child: Text(
            'B',
            style: TextStyle(
              color: color,
              fontSize: 16,
              fontWeight: FontWeight.w900,
              height: 1.0,
              shadows: shadows,
            ),
          ),
        ),
      ),
    );
  }
}

/// 沿圆角胶囊路径绘制的进度环: 底轨 + 圆头进度轨
class _CapsuleRingPainter extends CustomPainter {
  _CapsuleRingPainter({
    required this.progress,
    required this.opacity,
    required this.trackColor,
    required this.progressColor,
    required this.strokeWidth,
  });

  final double progress;
  final double opacity;
  final Color trackColor;
  final Color progressColor;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    if (opacity <= 0.001 || size.isEmpty) return;
    final inner = (Offset.zero & size).deflate(strokeWidth / 2);
    final rrect = RRect.fromRectAndRadius(
      inner,
      Radius.circular(inner.shortestSide / 2),
    );
    final path = Path()..addRRect(rrect);

    if (opacity > 0.001) {
      final trackPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round
        ..color = trackColor.withValues(alpha: 0.28 * opacity);
      canvas.drawPath(path, trackPaint);
    }

    final p = progress.clamp(0.0, 1.0);
    if (p > 0.001) {
      final progressPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round
        ..color = progressColor.withValues(alpha: opacity);
      final metrics = path.computeMetrics().toList(growable: false);
      var total = 0.0;
      for (final m in metrics) {
        total += m.length;
      }
      var remain = total * p;
      for (final m in metrics) {
        if (remain <= 0) break;
        final end = remain >= m.length ? m.length : remain;
        if (end > 0) canvas.drawPath(m.extractPath(0, end), progressPaint);
        remain -= end;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _CapsuleRingPainter oldDelegate) {
    return oldDelegate.progress != progress ||
        oldDelegate.opacity != opacity ||
        oldDelegate.trackColor != trackColor ||
        oldDelegate.progressColor != progressColor ||
        oldDelegate.strokeWidth != strokeWidth;
  }
}
