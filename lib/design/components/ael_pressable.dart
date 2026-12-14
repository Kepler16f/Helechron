import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_miuix/miuix.dart'
    show MiuixPressFeedbackType, folmeSpring;

import 'package:celechron/design/theme/ael_theme.dart';

/// 轻量交互反馈容器：使用精确的 [ShapeBorder] 绘制按压/悬停叠层，
/// 不引入任何 `ClipRRect` / `ClipPath` 裁剪或静止态 `Transform`，
/// 避免在页面转场平移合成时与超椭圆描边产生亚像素暗角伪影，同时不裁切外阴影。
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
    _scaleController = AnimationController.unbounded(
      value: initialPressed && widget.feedbackType == MiuixPressFeedbackType.sink
          ? widget.sinkAmount
          : 1.0,
      vsync: this,
    );
    _alphaController = AnimationController.unbounded(
      value: initialPressed ? _pressedAlpha : 0.0,
      vsync: this,
    );
    _mergedAnimation = Listenable.merge([_scaleController, _alphaController]);
  }

  @override
  void didUpdateWidget(covariant AelPressable oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_isInteractive) {
      _isPressed = false;
      _isHovered = false;
    }
    if (oldWidget.heldDown != widget.heldDown ||
        oldWidget.enabled != widget.enabled ||
        oldWidget.onPressed != widget.onPressed ||
        oldWidget.onLongPress != widget.onLongPress ||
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
    final targetScale =
        activePress && widget.feedbackType == MiuixPressFeedbackType.sink
        ? widget.sinkAmount
        : 1.0;
    final targetAlpha = activePress
        ? _pressedAlpha
        : (activeFeedback && (_isHovered || _isFocused) ? _hoveredAlpha : 0.0);

    _animateTo(_scaleController, targetScale, _scaleSpring);
    _animateTo(_alphaController, targetAlpha, _alphaSpring);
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
                var result = child!;

                if (alpha > 0.001) {
                  final baseOverlay =
                      widget.overlayColor ??
                      AelTheme.colorsOf(context).textPrimary;
                  final overlayShape =
                      widget.shape ??
                      (widget.borderRadius != null
                          ? RoundedRectangleBorder(
                              borderRadius: widget.borderRadius!,
                            )
                          : const RoundedRectangleBorder());
                  result = Stack(
                    fit: StackFit.passthrough,
                    clipBehavior: Clip.none,
                    children: [
                      result,
                      Positioned.fill(
                        child: IgnorePointer(
                          child: DecoratedBox(
                            decoration: ShapeDecoration(
                              color: baseOverlay.withValues(alpha: alpha),
                              shape: overlayShape,
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                }

                if ((scale - 1.0).abs() > 0.0005) {
                  result = Transform.scale(
                    scale: scale,
                    alignment: Alignment.center,
                    child: result,
                  );
                }

                return result;
              },
              child: widget.child,
            ),
          ),
        ),
      ),
    );
  }
}
