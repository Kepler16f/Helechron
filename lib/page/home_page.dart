import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:get/get.dart';

import 'package:celechron/design/app_notification.dart';
import 'package:celechron/design/components/ael_responsive.dart';
import 'package:celechron/design/components/ael_shapes.dart';
import 'package:celechron/design/components/ael_tab_bar.dart';
import 'package:celechron/design/icons/ael_icons.dart';
import 'package:celechron/design/theme/ael_theme.dart';
import 'package:celechron/design/tokens/ael_tokens.dart';
import 'package:celechron/model/option.dart';
import 'package:celechron/page/calendar/calendar_view.dart';
import 'package:celechron/page/flow/flow_view.dart';
import 'package:celechron/page/option/option_view.dart';
import 'package:celechron/page/scholar/scholar_view.dart';
import 'package:celechron/page/task/task_view.dart';
import 'package:celechron/services/ohos_native_service.dart';
import 'package:celechron/services/shared_homework_service.dart';
import 'package:celechron/services/update_service.dart';
import 'package:celechron/utils/platform_features.dart';

const List<AelTabItem> _kBarItems = [
  AelTabItem(icon: AelIcons.tabFlow, label: '接下来'),
  AelTabItem(icon: AelIcons.tabCalendar, label: '日程'),
  AelTabItem(icon: AelIcons.tabTask, label: '任务'),
  AelTabItem(icon: AelIcons.tabScholar, label: '学业'),
  AelTabItem(icon: AelIcons.tabOption, label: '设置'),
];

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.title});

  final String title;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final ValueNotifier<int> _activeIndex = ValueNotifier<int>(0);
  final PageController _pageController = PageController();
  Animation<double>? _routeSecondaryAnimation;
  bool _routeTransitionActive = false;
  bool _isDraggingHomeworkFiles = false;
  static const int _maxDroppedFileBytes = 300 * 1024 * 1024;

  Future<void> _handleGlobalDroppedFiles(DropDoneDetails details) async {
    final batch = <Map<String, dynamic>>[];
    var skippedTooLarge = 0;
    for (final xFile in details.files.take(20)) {
      final path = xFile.path;
      if (path.isEmpty) continue;
      final entity = File(path);
      try {
        if (FileSystemEntity.typeSync(path) != FileSystemEntityType.file) {
          continue;
        }
        final len = await entity.length();
        if (len <= 0) continue;
        if (len > _maxDroppedFileBytes) {
          skippedTooLarge++;
          continue;
        }
        final name = xFile.name.trim().isNotEmpty
            ? xFile.name.trim()
            : path.split(Platform.pathSeparator).last.split('/').last;
        batch.add({'name': name, 'size': len, 'path': path});
      } catch (e) {
        debugPrint('HomePage global drop read failed ($path): $e');
      }
    }
    if (skippedTooLarge > 0) {
      AppNotification.info(
        '部分文件已跳过',
        '有 $skippedTooLarge 个文件超过 300 MB，暂不支持直接提交。',
      );
    }
    if (batch.isNotEmpty) {
      await SharedHomeworkService.instance.handleIncomingFiles(batch);
    }
  }

  late final List<Widget> _pages = [
    _KeepAlivePage(
      tabIndex: 0,
      activeIndexListenable: _activeIndex,
      child: FlowPage(),
    ),
    _KeepAlivePage(
      tabIndex: 1,
      activeIndexListenable: _activeIndex,
      child: CalendarPage(),
    ),
    _KeepAlivePage(
      tabIndex: 2,
      activeIndexListenable: _activeIndex,
      child: TaskPage(),
    ),
    _KeepAlivePage(
      tabIndex: 3,
      activeIndexListenable: _activeIndex,
      child: ScholarPage(),
    ),
    _KeepAlivePage(
      tabIndex: 4,
      activeIndexListenable: _activeIndex,
      child: OptionPage(),
    ),
  ];

  int get _indexNum => _activeIndex.value;

  @override
  void initState() {
    super.initState();
    OhosNativeService.instance.installNativeTabHandler(_onNativeTabChanged);
    initFuse();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextAnimation = ModalRoute.of(context)?.secondaryAnimation;
    if (nextAnimation != _routeSecondaryAnimation) {
      _routeSecondaryAnimation?.removeStatusListener(
        _handleRouteSecondaryStatus,
      );
      _routeSecondaryAnimation = nextAnimation;
      _routeSecondaryAnimation?.addStatusListener(_handleRouteSecondaryStatus);
      _routeTransitionActive =
          nextAnimation != null &&
          nextAnimation.status != AnimationStatus.dismissed;
    }
  }

  void _handleRouteSecondaryStatus(AnimationStatus status) {
    final active = status != AnimationStatus.dismissed;
    if (active != _routeTransitionActive && mounted) {
      setState(() => _routeTransitionActive = active);
    }
  }

  @override
  void dispose() {
    _routeSecondaryAnimation?.removeStatusListener(_handleRouteSecondaryStatus);
    _routeSecondaryAnimation = null;
    _activeIndex.dispose();
    _pageController.dispose();
    super.dispose();
  }

  /// 原生底栏点击 → 跳转对应页
  void _onNativeTabChanged(int index) {
    if (index == _indexNum) return;
    if (index < 0 || index >= _pages.length) return;
    final rootNav = Navigator.of(context, rootNavigator: true);
    if (rootNav.canPop()) {
      rootNav.popUntil((route) => route.isFirst);
    }
    _activeIndex.value = index;
    _pageController.jumpToPage(index);
  }

  void _selectTab(int index) {
    if (_indexNum == index) return;
    setState(() {
      _activeIndex.value = index;
    });
    _pageController.jumpToPage(index);
    if (PlatformFeatures.isOhos) {
      OhosNativeService.instance.setCurrentTab(index);
    }
  }

  @override
  Widget build(BuildContext context) {
    final option = Get.find<Option>(tag: 'option');
    final colors = AelTheme.colorsOf(context);
    final bool useSideRail = AelResponsive.useSideRail(context);
    final bool isRouteCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    final bool glassCaptureActive = isRouteCurrent && !_routeTransitionActive;
    return Obx(() {
      final bool useNativeBar = PlatformFeatures.isOhos;
      final bool floating = option.bottomBarFloating.value;
      final bool immersiveLight = option.bottomBarImmersiveLight.value;
      final int materialLevel = option.bottomBarMaterialLevel.value;

      final ScrollBehavior scrollBehavior = ScrollConfiguration.of(context);
      final Widget content = HeroMode(
        enabled: false,
        child: PageView(
          controller: _pageController,
          physics: useSideRail ? const NeverScrollableScrollPhysics() : null,
          onPageChanged: (index) {
            if (index != _indexNum) {
              setState(() {
                _activeIndex.value = index;
              });
              if (PlatformFeatures.isOhos) {
                OhosNativeService.instance.setCurrentTab(index);
              }
            }
          },
          scrollBehavior: scrollBehavior.copyWith(
            scrollbars: false,
            dragDevices: {
              ...scrollBehavior.dragDevices,
              PointerDeviceKind.mouse,
            },
          ),
          children: _pages,
        ),
      );

      final MediaQueryData existingMediaQuery = MediaQuery.of(context);
      MediaQueryData newMediaQuery = existingMediaQuery.removeViewInsets(
        removeBottom: true,
      );
      final EdgeInsets contentPadding = EdgeInsets.only(
        bottom: existingMediaQuery.viewInsets.bottom,
      );

      if (useSideRail) {
        // 左侧导航栏已占去左安全区，正文中移除多余 left padding 防止二次缩进，也不再叠加底栏高度。
        newMediaQuery = newMediaQuery.copyWith(
          padding: newMediaQuery.padding.copyWith(
            left: 0,
            bottom: existingMediaQuery.padding.bottom,
          ),
        );
      } else if (floating) {
        final double floatingBarInset = useNativeBar
            ? AelTabBarSpec.height + AelTabBarSpec.bottomMargin
            : AelTabBarSpec.dockHeight + AelTabBarSpec.dockBottomMargin;
        newMediaQuery = newMediaQuery.copyWith(
          padding: newMediaQuery.padding.copyWith(
            bottom: existingMediaQuery.padding.bottom + floatingBarInset,
          ),
        );
      } else {
        final double dockedBarInset = useNativeBar
            ? AelTabBarSpec.height
            : AelTabBarSpec.dockedBarHeight;
        newMediaQuery = newMediaQuery.copyWith(
          padding: newMediaQuery.padding.copyWith(
            bottom: dockedBarInset + existingMediaQuery.padding.bottom,
          ),
        );
      }

      final Widget pageBody = MediaQuery(
        data: newMediaQuery,
        child: Padding(padding: contentPadding, child: content),
      );

      if (useSideRail) {
        final double nativeRailSpacerWidth =
            AelTabBarSpec.sideRailWidth + existingMediaQuery.padding.left;
        final Widget desktopBody = DecoratedBox(
          decoration: BoxDecoration(color: colors.pageBg),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!useNativeBar)
                RepaintBoundary(
                  child: MediaQuery.withNoTextScaling(
                    child: AelSideRail(
                      items: _kBarItems,
                      currentIndex: _indexNum,
                      onSelect: _selectTab,
                      floating: floating,
                      immersiveLight: immersiveLight,
                      materialLevel: materialLevel,
                      captureActive: glassCaptureActive,
                    ),
                  ),
                )
              else
                SizedBox(width: nativeRailSpacerWidth),
              Expanded(child: RepaintBoundary(child: pageBody)),
            ],
          ),
        );
        if (!PlatformFeatures.isDesktop) return desktopBody;
        final Widget shellWithShortcuts = CallbackShortcuts(
          bindings: <ShortcutActivator, VoidCallback>{
            SingleActivator(
              LogicalKeyboardKey.digit1,
              control: !PlatformFeatures.isMacOS,
              meta: PlatformFeatures.isMacOS,
            ): () => _selectTab(0),
            SingleActivator(
              LogicalKeyboardKey.digit2,
              control: !PlatformFeatures.isMacOS,
              meta: PlatformFeatures.isMacOS,
            ): () => _selectTab(1),
            SingleActivator(
              LogicalKeyboardKey.digit3,
              control: !PlatformFeatures.isMacOS,
              meta: PlatformFeatures.isMacOS,
            ): () => _selectTab(2),
            SingleActivator(
              LogicalKeyboardKey.digit4,
              control: !PlatformFeatures.isMacOS,
              meta: PlatformFeatures.isMacOS,
            ): () => _selectTab(3),
            SingleActivator(
              LogicalKeyboardKey.digit5,
              control: !PlatformFeatures.isMacOS,
              meta: PlatformFeatures.isMacOS,
            ): () => _selectTab(4),
          },
          child: Focus(autofocus: true, child: desktopBody),
        );
        return DropTarget(
          enable: isRouteCurrent,
          onDragEntered: (_) {
            if (isRouteCurrent && mounted) {
              setState(() => _isDraggingHomeworkFiles = true);
            }
          },
          onDragExited: (_) {
            if (_isDraggingHomeworkFiles && mounted) {
              setState(() => _isDraggingHomeworkFiles = false);
            }
          },
          onDragDone: (details) {
            if (_isDraggingHomeworkFiles && mounted) {
              setState(() => _isDraggingHomeworkFiles = false);
            }
            if (!isRouteCurrent) return;
            unawaited(_handleGlobalDroppedFiles(details));
          },
          child: Stack(
            fit: StackFit.expand,
            children: [
              shellWithShortcuts,
              if (_isDraggingHomeworkFiles && isRouteCurrent)
                Positioned.fill(
                  child: IgnorePointer(
                    child: ColoredBox(
                      color: colors.pageBg.withValues(alpha: 0.82),
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AelSpacing.xxl,
                            vertical: AelSpacing.xl,
                          ),
                          decoration: ShapeDecoration(
                            color: colors.cardBg,
                            shape: AelShapes.squircle(
                              AelRadius.card,
                              side: BorderSide(
                                color: colors.primary,
                                width: 1.8,
                              ),
                            ),
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                AelIcons.upload,
                                size: 36,
                                color: colors.primary,
                              ),
                              const SizedBox(height: AelSpacing.md),
                              Text(
                                '松开鼠标，选择目标作业并提交附件',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                  color: colors.textPrimary,
                                ),
                              ),
                              const SizedBox(height: AelSpacing.xs),
                              Text(
                                '支持单文件或多文件拖入（单个不超过 300 MB）',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: colors.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      }

      return DecoratedBox(
        decoration: BoxDecoration(color: colors.pageBg),
        child: Stack(
          children: [
            pageBody,
            if (!useNativeBar)
              MediaQuery.withNoTextScaling(
                child: Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: ValueListenableBuilder<bool>(
                    valueListenable:
                        OhosNativeService.instance.bottomBarVisibleNotifier,
                    builder: (context, visible, child) {
                      return AnimatedSlide(
                        duration: AelDurations.normal,
                        curve: Curves.easeInOutCubic,
                        offset: visible ? Offset.zero : const Offset(0, 1.4),
                        child: AnimatedOpacity(
                          duration: AelDurations.fast,
                          curve: Curves.easeInOut,
                          opacity: visible ? 1.0 : 0.0,
                          child: IgnorePointer(
                            ignoring: !visible,
                            child: child,
                          ),
                        ),
                      );
                    },
                    child: AelTabBar(
                      items: _kBarItems,
                      currentIndex: _indexNum,
                      onSelect: _selectTab,
                      floating: floating,
                      immersiveLight: immersiveLight,
                      materialLevel: materialLevel,
                      captureActive: glassCaptureActive,
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
    });
  }

  Future<void> initFuse() async {
    await Future.delayed(const Duration(seconds: 1));
    if (!mounted) return;
    if (PlatformFeatures.hasInAppUpdateCheck &&
        UpdateService.instance.autoCheckUpdate) {
      await UpdateService.instance.performCheckUpdateFlow(
        context,
        showLoading: false,
        silentIfNoUpdate: true,
      );
    }
  }
}

class _KeepAlivePage extends StatefulWidget {
  const _KeepAlivePage({
    required this.tabIndex,
    required this.activeIndexListenable,
    required this.child,
  });

  final int tabIndex;
  final ValueNotifier<int> activeIndexListenable;
  final Widget child;

  @override
  State<_KeepAlivePage> createState() => _KeepAlivePageState();
}

class _KeepAlivePageState extends State<_KeepAlivePage>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return ValueListenableBuilder<int>(
      valueListenable: widget.activeIndexListenable,
      builder: (context, activeIndex, child) {
        return TickerMode(
          enabled: activeIndex == widget.tabIndex,
          child: child!,
        );
      },
      child: widget.child,
    );
  }
}
