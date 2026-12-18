import 'package:flutter/cupertino.dart';

import 'package:celechron/utils/platform_features.dart';

/// 统一跨平台页面路由：
/// - 桌面端（Windows / macOS / Linux）：采用轻盈无位移的缓存层淡入淡出转场，
///   禁用 `CupertinoPageTransition` 全屏横向高速位移、底层 `-1/3` 视差联动及
///   逐像素竖条阴影绘制（`_CupertinoEdgeShadowPainter`），彻底消除 120Hz 高分屏
///   ANGLE/D3D11 退回动画的画面撕裂与重影；
/// - 移动端（Android / 鸿蒙 / iOS）：保留原生 Cupertino 侧滑返回手势与横向转场，
///   同时统一关闭 `allowSnapshotting`（默认 `false`），避免位图快照缩放撕裂与闪烁。
class AelPageRoute<T> extends PageRoute<T>
    with CupertinoRouteTransitionMixin<T> {
  AelPageRoute({
    required this.builder,
    this.title,
    super.settings,
    super.requestFocus,
    this.maintainState = true,
    super.fullscreenDialog,
    super.allowSnapshotting = false,
    super.barrierDismissible = false,
    this.forceDesktopTransition,
  }) {
    assert(opaque);
  }

  /// 构建路由页面主体内容。
  final WidgetBuilder builder;

  @override
  final String? title;

  @override
  final bool maintainState;

  /// 仅用于测试强制指定桌面端/移动端转场模式；生产代码保持 `null` 按平台自动选择。
  final bool? forceDesktopTransition;

  bool get _useDesktopTransition =>
      forceDesktopTransition ?? PlatformFeatures.isDesktop;

  @override
  Duration get transitionDuration => _useDesktopTransition
      ? const Duration(milliseconds: 180)
      : CupertinoRouteTransitionMixin.kTransitionDuration;

  @override
  Duration get reverseTransitionDuration => _useDesktopTransition
      ? const Duration(milliseconds: 140)
      : CupertinoRouteTransitionMixin.kTransitionDuration;

  @override
  Color? get barrierColor => _useDesktopTransition ? null : super.barrierColor;

  @override
  DelegatedTransitionBuilder? get delegatedTransition => _useDesktopTransition
      ? null
      : (fullscreenDialog ? null : CupertinoPageTransition.delegatedTransition);

  @override
  bool canTransitionTo(TransitionRoute<dynamic> nextRoute) {
    if (_useDesktopTransition) return false;
    return super.canTransitionTo(nextRoute);
  }

  @override
  bool canTransitionFrom(TransitionRoute<dynamic> previousRoute) {
    if (_useDesktopTransition) return false;
    return super.canTransitionFrom(previousRoute);
  }

  @override
  Widget buildContent(BuildContext context) => builder(context);

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (_useDesktopTransition) {
      return _AelDesktopFadeTransition(
        animation: animation,
        child: child,
      );
    }
    return CupertinoRouteTransitionMixin.buildPageTransitions<T>(
      this,
      context,
      animation,
      secondaryAnimation,
      child,
    );
  }

  @override
  String get debugLabel => '${super.debugLabel}(${settings.name})';
}

class _AelDesktopFadeTransition extends StatefulWidget {
  const _AelDesktopFadeTransition({
    required this.animation,
    required this.child,
  });

  final Animation<double> animation;
  final Widget child;

  @override
  State<_AelDesktopFadeTransition> createState() =>
      _AelDesktopFadeTransitionState();
}

class _AelDesktopFadeTransitionState extends State<_AelDesktopFadeTransition> {
  late CurvedAnimation _opacity;

  @override
  void initState() {
    super.initState();
    _opacity = _createCurve(widget.animation);
  }

  @override
  void didUpdateWidget(covariant _AelDesktopFadeTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation) {
      _opacity.dispose();
      _opacity = _createCurve(widget.animation);
    }
  }

  @override
  void dispose() {
    _opacity.dispose();
    super.dispose();
  }

  CurvedAnimation _createCurve(Animation<double> parent) {
    return CurvedAnimation(
      parent: parent,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _opacity,
      child: RepaintBoundary(child: widget.child),
    );
  }
}
