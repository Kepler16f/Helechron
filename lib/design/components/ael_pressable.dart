import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_miuix/miuix.dart'
    show MiuixPressFeedbackType, folmeSpring;

import 'package:celechron/design/theme/ael_theme.dart';

/// 轻量交互反馈容器：使用精确的 [ShapeBorder] 通过持久 [CustomPaint] 绘制按压/悬停叠层，
/// 保持恒定的子节点树结构（悬停进出零 Element/RenderObject 卸载重建），
/// 不引入任何 `ClipRRect` / `ClipPath` 裁剪或静止态 `Transform`，
/// 避免在页面转场平移合成时与超椭圆描边产生亚像素暗角伪影，并彻底消除桌面端列表悬停闪烁。
class AelPressable extends StatefulWidget {
  const AelPressable({
    super.key,
    required this.child,
    this.onPressed,
    this.onLongPress,
    this.enabled = true,
    this.feedbackType = MiuixPressFeedbackType.none,
    this.sinkAmount = 0.94,
    this.overlayColor,
    this.shape,
    this.borderRadius,
    this.heldDown = false,
    this.autofocus = false,
    this.focusNode,
    this.semanticLabel,
    this.button = true,
    this.behavior = HitTestBehavior.opaque,
  });

  final Widget child;
  final VoidCallback? onPressed;
  final VoidCallback? onLongPress;
  final bool enabled;
  final MiuixPressFeedbackType feedbackType;
  final double sinkAmount;
  final Color? overlayColor;
  final ShapeBorder? shape;
  final BorderRadius? borderRadius;
  final bool heldDown;
  final bool autofocus;
  final FocusNode? focusNode;
  final String? semanticLabel;
  final bool button;
  final HitTestBehavior behavior;

  @override
  State<AelPressable> createState() => _AelPressableState();
}

class _AelPressableState extends State<AelPressable>
    with TickerProviderStateMixin {
  static const double _pressedAlpha = 0.08;
  static const double _hoveredAlpha = 0.04;
  static const Tolerance _springTolerance = Tolerance(
    distance: 0.001,
    velocity: 0.005,
  );

  static final SpringDescription _scaleSpring = folmeSpring(
    damping: 0.9,
    response: 0.18,
  );
  static final SpringDescription _alphaSpring = folmeSpring(
    damping: 1.0,
    response: 0.15,
  );

  late final AnimationController _scaleController;
  late final AnimationController _alphaController;
  late final Listenable _mergedAnimation;
  final GlobalKey _surfaceKey = GlobalKey();

  double _targetScale = 1.0;
  double _targetAlpha = 0.0;

  bool _isPressed = false;
  bool _isHovered = false;
  bool _isFocused = false;

  bool get _isInteractive =>
      widget.enabled && (widget.onPressed != null || widget.onLongPress != null);

  bool get _hasFeedback => widget.feedbackType != MiuixPressFeedbackType.none;

  @override
  void initState() {
    super.initState();
    final initialPressed = _isInteractive && _hasFeedback && widget.heldDown;
    _targetScale =
        initialPressed && widget.feedbackType == MiuixPressFeedbackType.sink
        ? widget.sinkAmount
        : 1.0;
    _targetAlpha = initialPressed ? _pressedAlpha : 0.0;
    _scaleController = AnimationController.unbounded(
      value: _targetScale,
      vsync: this,
    );
    _alphaController = AnimationController.unbounded(
      value: _targetAlpha,
      vsync: this,
    );
    _mergedAnimation = Listenable.merge([_scaleController, _alphaController]);
  }

  @override
  void didUpdateWidget(covariant AelPressable oldWidget) {
    super.didUpdateWidget(oldWidget);
    final wasInteractive =
        oldWidget.enabled &&
        (oldWidget.onPressed != null || oldWidget.onLongPress != null);
    if (!_isInteractive) {
      _isPressed = false;
      _isHovered = false;
    }
    if (wasInteractive != _isInteractive ||
        oldWidget.heldDown != widget.heldDown ||
        oldWidget.feedbackType != widget.feedbackType ||
        oldWidget.sinkAmount != widget.sinkAmount) {
      _syncAnimations();
    }
  }

  @override
  void dispose() {
    _scaleController.dispose();
    _alphaController.dispose();
    super.dispose();
  }

  void _setPressed(bool pressed) {
    if (_isPressed == pressed) return;
    _isPressed = pressed;
    _syncAnimations();
  }

  void _setHovered(bool hovered) {
    if (_isHovered == hovered) return;
    _isHovered = hovered;
    _syncAnimations();
  }

  void _setFocused(bool focused) {
    if (_isFocused == focused) return;
    _isFocused = focused;
    _syncAnimations();
  }

  void _syncAnimations() {
    final activeFeedback = _isInteractive && _hasFeedback;
    final activePress = activeFeedback && (_isPressed || widget.heldDown);
    final nextScale =
        activePress && widget.feedbackType == MiuixPressFeedbackType.sink
        ? widget.sinkAmount
        : 1.0;
    final nextAlpha = activePress
        ? _pressedAlpha
        : (activeFeedback && (_isHovered || _isFocused) ? _hoveredAlpha : 0.0);

    if (nextScale != _targetScale ||
        (_scaleController.value - nextScale).abs() >
            _springTolerance.distance) {
      _targetScale = nextScale;
      _animateTo(_scaleController, nextScale, _scaleSpring);
    }
    if (nextAlpha != _targetAlpha ||
        (_alphaController.value - nextAlpha).abs() >
            _springTolerance.distance) {
      _targetAlpha = nextAlpha;
      _animateTo(_alphaController, nextAlpha, _alphaSpring);
    }
  }

  void _animateTo(
    AnimationController controller,
    double target,
    SpringDescription spring,
  ) {
    if ((controller.value - target).abs() <= _springTolerance.distance &&
        controller.velocity.abs() <= _springTolerance.velocity) {
      controller.value = target;
      return;
    }
    controller.animateWith(
      SpringSimulation(
        spring,
        controller.value,
        target,
        controller.velocity,
        tolerance: _springTolerance,
      ),
    );
  }

  void _handleActivate() {
    if (!_isInteractive) return;
    widget.onPressed?.call();
  }

  @override
  Widget build(BuildContext context) {
    final interactive = _isInteractive;
    final textDirection = Directionality.maybeOf(context);
    final defaultOverlayBase =
        widget.overlayColor ?? AelTheme.colorsOf(context).textPrimary;
    final resolvedOverlayShape =
        widget.shape ??
        (widget.borderRadius != null
            ? RoundedRectangleBorder(borderRadius: widget.borderRadius!)
            : const RoundedRectangleBorder());

    return Focus(
      focusNode: widget.focusNode,
      autofocus: widget.autofocus,
      canRequestFocus: interactive,
      skipTraversal: !interactive,
      onFocusChange: _setFocused,
      onKeyEvent: interactive
          ? (node, event) {
              // Preserve normal traversal; ActivateIntent is not duplicated here
              // unless needed so nested controls remain unobstructed.
              return KeyEventResult.ignored;
            }
          : null,
      child: MouseRegion(
        cursor: interactive ? SystemMouseCursors.click : MouseCursor.defer,
        onEnter: interactive ? (_) => _setHovered(true) : null,
        onExit: interactive ? (_) => _setHovered(false) : null,
        child: Semantics(
          button: widget.button,
          enabled: interactive,
          label: widget.semanticLabel,
          child: GestureDetector(
            behavior: widget.behavior,
            onTap: interactive ? _handleActivate : null,
            onLongPress: interactive ? widget.onLongPress : null,
            onTapDown: interactive && _hasFeedback
                ? (_) => _setPressed(true)
                : null,
            onTapUp: interactive ? (_) => _setPressed(false) : null,
            onTapCancel: interactive ? () => _setPressed(false) : null,
            child: AnimatedBuilder(
              animation: _mergedAnimation,
              builder: (context, child) {
                final scale = _scaleController.value;
                final alpha = _alphaController.value.clamp(0.0, 1.0);

                final Widget paintedSurface = CustomPaint(
                  key: _surfaceKey,
                  foregroundPainter: alpha > 0.001
                      ? _AelPressableOverlayPainter(
                          color: defaultOverlayBase.withValues(alpha: alpha),
                          shape: resolvedOverlayShape,
                          textDirection: textDirection,
                        )
                      : null,
                  child: child,
                );

                if ((scale - 1.0).abs() > 0.0005) {
                  return Transform.scale(
                    scale: scale,
                    alignment: Alignment.center,
                    child: paintedSurface,
                  );
                }

                return paintedSurface;
              },
              child: widget.child,
            ),
          ),
        ),
      ),
    );
  }
}

class _AelPressableOverlayPainter extends CustomPainter {
  const _AelPressableOverlayPainter({
    required this.color,
    required this.shape,
    required this.textDirection,
  });

  final Color color;
  final ShapeBorder shape;
  final TextDirection? textDirection;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || color.a <= 0) return;
    final rect = Offset.zero & size;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    if (shape.preferPaintInterior) {
      shape.paintInterior(canvas, rect, paint, textDirection: textDirection);
    } else {
      canvas.drawPath(
        shape.getOuterPath(rect, textDirection: textDirection),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _AelPressableOverlayPainter oldDelegate) {
    return oldDelegate.color != color ||
        oldDelegate.shape != shape ||
        oldDelegate.textDirection != textDirection;
  }
}
