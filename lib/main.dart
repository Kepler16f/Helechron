import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Theme;
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_miuix/miuix.dart' show MiuixTheme;
import 'package:get/get.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:app_links/app_links.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path_provider/path_provider.dart';

import 'package:celechron/design/components/ael_page_route.dart';
import 'package:celechron/design/theme/ael_theme_controller.dart';
import 'package:celechron/design/tokens/ael_tokens.dart';
import 'package:celechron/http/zjuServices/network_defense.dart';
import 'package:celechron/model/scholar.dart';
import 'package:celechron/model/option.dart';
import 'package:celechron/page/consent_page.dart';
import 'package:celechron/page/home_page.dart';
import 'package:celechron/page/option/ecard_pay_page.dart';
import 'package:celechron/page/option/option_controller.dart';
import 'package:celechron/services/consent_store.dart';
import 'package:celechron/services/desktop_tray_service.dart';
import 'package:celechron/services/desktop_window_service.dart';
import 'package:celechron/services/diagnostic_log_service.dart';
import 'package:celechron/services/refresh_coordinator.dart';
import 'package:celechron/services/scholar_widget_sync.dart';
import 'package:celechron/services/shared_homework_service.dart';
import 'package:celechron/services/storage_cache_service.dart';
import 'package:celechron/worker/desktop_background_refresh.dart';
import 'package:celechron/worker/ecard_widget_messenger.dart';
import 'package:celechron/database/database_helper.dart';
import 'package:celechron/utils/global.dart';
import 'package:celechron/services/ohos_native_service.dart';
import 'package:celechron/utils/platform_features.dart';
import 'package:celechron/worker/mobile_background.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = ZjuHttpOverrides();

  // 捕获 Flutter 未处理异常并写入诊断日志，便于定位闪退（可在「测试日志」查看）
  FlutterError.onError = (FlutterErrorDetails details) {
    FlutterError.presentError(details);
    DiagnosticLogService.instance.record(
      level: CelechronLogLevel.error,
      module: 'flutter',
      operation: 'uncaughtError',
      message: details.context?.toString(),
      error: details.exception,
      stackTrace: details.stack,
    );
  };

  if (PlatformFeatures.isDesktop) {
    // 初始化桌面端 libmpv 媒体引擎（仅桌面端依赖原生库，零影响移动端包体）
    MediaKit.ensureInitialized();
    // 桌面端将 Hive 数据目录放在 ApplicationSupportDirectory，避免写入 Windows Documents 遭 OneDrive 锁文件
    final supportDir = await getApplicationSupportDirectory();
    final hiveDir = Directory(
      '${supportDir.path}${Platform.pathSeparator}hive',
    );
    if (!await hiveDir.exists()) {
      await hiveDir.create(recursive: true);
    }
    Hive.init(hiveDir.path);
  } else {
    // 同意隐私政策之前只初始化本地存储，不读取学校账号、不发起网络请求。
    await Hive.initFlutter();
  }

  final initialPlatformBrightness =
      WidgetsBinding.instance.platformDispatcher.platformBrightness;
  final initialDesktopBg = initialPlatformBrightness == Brightness.dark
      ? AelSemanticPalette.pageBgDark
      : AelSemanticPalette.pageBgLight;

  if (!await ConsentStore.hasAgreed()) {
    runApp(ConsentApp(onAgreed: _bootstrap));
    if (PlatformFeatures.isDesktop) {
      await DesktopWindowService.instance.initializeAndShow(
        backgroundColor: initialDesktopBg,
      );
    }
    return;
  }

  await _bootstrap();
}

/// 完成应用初始化并启动主界面。仅在用户同意隐私政策后调用。
Future<void> _bootstrap() async {
  if (!PlatformFeatures.isDesktop) {
    ECardWidgetMessenger.installNativeHandler();
    OhosNativeService.instance.installWidgetRouteHandler(_handleWidgetRoute);
    OhosNativeService.instance.installBackPressedHandler(_handleBackPressed);
    SharedHomeworkService.instance.install();
  }

  // 尽可能早地声明前台活跃
  await RefreshCoordinator.setForegroundActive(true);
  // 启动时异步清理超过 24 小时的作业暂存附件副本
  unawaited(StorageCacheService.instance.pruneStaleStagingFiles());

  // 初始化数据库
  var db = Get.put(DatabaseHelper(), tag: 'db');
  await db.init();

  // 注入数据观察项（相当于事件总线，更新这些变量将导致Widget重绘
  Get.put((await db.getScholar()).obs, tag: 'scholar');
  Get.put(db.getTaskList().obs, tag: 'taskList');
  Get.put(db.getTaskListUpdateTime().obs, tag: 'taskListLastUpdate');
  Get.put(db.getFlowList().obs, tag: 'flowList');
  Get.put(db.getFlowListUpdateTime().obs, tag: 'flowListLastUpdate');
  Get.put(db.getOption(), tag: 'option');
  final themeController = Get.put(AelThemeController(), tag: 'themeController');

  final option = Get.find<Option>(tag: 'option');
  if (PlatformFeatures.isDesktop) {
    // 桌面端启动前预先探测系统强调色（最多等待 600ms），避免窗口首帧显示后主题色二次闪烁跳变
    await themeController.refreshPlatformMonetSeed().timeout(
      const Duration(milliseconds: 600),
      onTimeout: () {},
    );
  }
  if (PlatformFeatures.isOhos) {
    // 鸿蒙端保留 ArkTS 原生沉浸底栏，同步样式配置到 ArkTS
    OhosNativeService.instance.setBottomBarStyle(
      floating: option.bottomBarFloating.value,
      immersiveLight: option.bottomBarImmersiveLight.value,
      materialLevel: option.bottomBarMaterialLevel.value,
    );
  }

  Get.put(db.getFuse().obs, tag: 'fuse');
  Get.put(OptionController(), tag: 'optionController');

  runApp(const CelechronApp());

  if (PlatformFeatures.isDesktop) {
    final platformBrightness =
        WidgetsBinding.instance.platformDispatcher.platformBrightness;
    final bundle = themeController.resolveForOption(
      option,
      platformBrightness: platformBrightness,
    );
    await DesktopWindowService.instance.initializeAndShow(
      backgroundColor: bundle.aelTheme.colors.pageBg,
    );
    unawaited(DesktopTrayService.instance.initialize());
    DesktopBackgroundRefreshService.instance.start();
  } else {
    // Android / iOS：注册后台定时刷新（成绩变动 / DDL 提醒）
    unawaited(registerMobileBackgroundRefresh());

    // 应用级课程小组件同步：鸿蒙端 5 秒推送支撑实时倒计时，Android/iOS 30 秒且已做按分钟与数据去重
    ScholarWidgetSync.sync();
    Timer.periodic(
      PlatformFeatures.isOhos
          ? const Duration(seconds: 5)
          : const Duration(seconds: 30),
      (_) => ScholarWidgetSync.sync(),
    );

    // 启动时立即将校园卡凭据（含学号密码）同步至原生 Preferences 并刷新一次付款码，
    // 不必等待教务/学在浙大爬虫完成，保证随时切后台或被杀后小组件放大页均可独立刷码。
    unawaited(ECardWidgetMessenger.syncCredentialsToNative());
    unawaited(
      ECardWidgetMessenger.update().whenComplete(
        ECardWidgetMessenger.updatePaymentCode,
      ),
    );
  }

  var scholar = Get.find<Rx<Scholar>>(tag: 'scholar');
  if (scholar.value.isLogan) {
    if (PlatformFeatures.isDesktop) {
      unawaited(
        _refreshRestoredScholar(
          scholar,
        ).whenComplete(() => DesktopTrayService.instance.refreshMenu(force: true)),
      );
    } else {
      unawaited(
        _refreshRestoredScholar(scholar)
            .whenComplete(ECardWidgetMessenger.update)
            .whenComplete(ECardWidgetMessenger.updatePaymentCode),
      );
    }
  }

  if (!PlatformFeatures.isDesktop) {
    // 领取冷启动时由小组件传入的待处理路由及系统分享面板传入的作业文件
    unawaited(_consumePendingWidgetRoute());
    unawaited(SharedHomeworkService.instance.consumeAndHandlePending());
  }
}

/// 处理来自桌面小组件的点击跳转
void _handleWidgetRoute(String target) {
  final navigator = navigatorKey.currentState;
  if (navigator == null) {
    return;
  }
  if (target == 'ecardpaypage') {
    navigator.popUntil((route) => route.isFirst);
    navigator.pushNamed('/ecardpaypage');
  }
}

DateTime? _lastBackPressTime;
bool _isHandlingBack = false;

/// 全面屏手势侧滑返回 / 系统返回键拦截：
/// 1. 若当前有 GetX 弹窗 (Get.isDialogOpen) 或底部弹层 (Get.isBottomSheetOpen)，优先关闭它并返回 true
/// 2. 若当前根导航器 (navigatorKey.currentState) 栈上有可 pop 的路由（包括所有 CupertinoDialog、CupertinoModalPopup、二级 PageRoute 等），
///    调用 maybePop() 关闭上一级，返回 true
/// 3. 若处于一级界面且无弹窗，执行退出应用，返回 false
Future<bool> _handleBackPressed() async {
  final now = DateTime.now();
  if (_isHandlingBack ||
      (_lastBackPressTime != null &&
          now.difference(_lastBackPressTime!).inMilliseconds < 300)) {
    return true;
  }
  _isHandlingBack = true;
  _lastBackPressTime = now;
  try {
    // 1. 优先关闭 GetX 弹窗或底部 Sheet
    if (Get.isDialogOpen == true) {
      Get.back();
      return true;
    }
    if (Get.isBottomSheetOpen == true) {
      Get.back();
      return true;
    }

    // 2. 检查全局 NavigatorState 栈
    final navigator = navigatorKey.currentState ?? Get.key.currentState;
    if (navigator != null && navigator.canPop()) {
      final didPop = await navigator.maybePop();
      if (didPop) {
        return true;
      }
    }

    // 3. 根页面且无弹窗：侧滑返回退出应用
    if (PlatformFeatures.isDesktop) {
      return true;
    }
    if (PlatformFeatures.isOhos) {
      await OhosNativeService.instance.exitApp();
    } else {
      await SystemNavigator.pop();
    }
    return false;
  } finally {
    _isHandlingBack = false;
  }
}

Future<void> _consumePendingWidgetRoute() async {
  final target = await OhosNativeService.instance.consumePendingRoute();
  if (target == null) {
    return;
  }
  WidgetsBinding.instance.addPostFrameCallback(
    (_) => _handleWidgetRoute(target),
  );
}

Future<void> _refreshRestoredScholar(Rx<Scholar> scholar) async {
  GlobalStatus.isFirstScreenReq = true;
  try {
    await scholar.value.refresh(onPartialUpdate: scholar.refresh);
  } on Object catch (error, stackTrace) {
    DiagnosticLogService.instance.record(
      level: CelechronLogLevel.error,
      module: 'refresh',
      operation: 'startupRefresh',
      message: '启动自动刷新异常结束',
      error: error,
      stackTrace: stackTrace,
    );
  } finally {
    GlobalStatus.isFirstScreenReq = false;
    scholar.refresh();
  }
}

/// 监听路由栈变化（弹窗 / 二级页面 / 对话框 / 底部选择器），精准同步原生底栏的显隐：
/// 1. 仅在处于根页面 (HomePage) 且没有弹窗/对话框/底部选择器时才显示原生底栏
/// 2. 进入任何二级页面 (PageRoute) 时自动隐藏原生底栏，避免遮挡二级页面底部内容及二级页面弹窗
/// 3. 弹出任何模态弹窗 (PopupRoute: ActionSheet/对话框/时间选择器等) 时自动隐藏底栏
/// 4. 模态窗口全部关闭且回到首页后，恢复底栏显示
class _NativeBarVisibilityObserver extends NavigatorObserver {
  final Set<Route<dynamic>> _popupRoutes = {};
  final Set<Route<dynamic>> _pageRoutes = {};
  bool _isSnackbarActive = false;

  void setSnackbarActive(bool active) {
    if (_isSnackbarActive != active) {
      _isSnackbarActive = active;
      _sync();
    }
  }

  void _sync() {
    if (!PlatformFeatures.isOhos) {
      return;
    }
    // 只有在根页面（只有1个页面路由且无非首屏路由）且没有任何PopupRoute（弹窗/选择器/对话框）且无底层通知时，才显示原生底栏
    final bool hasSubRoute = _pageRoutes.any((r) => !r.isFirst);
    final bool shouldShow =
        !hasSubRoute &&
        _pageRoutes.length <= 1 &&
        _popupRoutes.isEmpty &&
        !_isSnackbarActive;
    OhosNativeService.instance.setBottomBarVisible(shouldShow);
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    if (previousRoute != null && previousRoute is! PopupRoute) {
      _pageRoutes.add(previousRoute);
    }
    if (route is PopupRoute) {
      _popupRoutes.add(route);
    } else {
      _pageRoutes.add(route);
    }
    _sync();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);
    if (route is PopupRoute) {
      _popupRoutes.remove(route);
    } else {
      _pageRoutes.remove(route);
    }
    _sync();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didRemove(route, previousRoute);
    _popupRoutes.remove(route);
    _pageRoutes.remove(route);
    _sync();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    super.didReplace(newRoute: newRoute, oldRoute: oldRoute);
    if (oldRoute != null) {
      _popupRoutes.remove(oldRoute);
      _pageRoutes.remove(oldRoute);
    }
    if (newRoute != null) {
      if (newRoute is PopupRoute) {
        _popupRoutes.add(newRoute);
      } else {
        _pageRoutes.add(newRoute);
      }
    }
    _sync();
  }
}

class CelechronApp extends StatefulWidget {
  const CelechronApp({super.key});

  @override
  State<CelechronApp> createState() => _CelechronAppState();
}

class _CelechronAppState extends State<CelechronApp>
    with WidgetsBindingObserver {
  Timer? _foregroundLeaseHeartbeat;
  final _nativeBarVisibilityObserver = _NativeBarVisibilityObserver();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startForegroundLease();

    // 监听AppLinks，用于跳转至付款码页面
    _initAppLinks();

    // 在支持本地通知的平台上预热通知权限
    if (PlatformFeatures.hasNotificationSupport) {
      _initOhosNotification();
    }
  }

  void _initOhosNotification() async {
    final option = Get.find<Option>(tag: 'option');
    if (option.pushOnGradeChange.value ||
        option.pushOnDdlReminder.value ||
        option.pushOnExamReminder.value) {
      await OhosNativeService.instance.requestNotificationPermission();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopForegroundLease();
    super.dispose();
  }

  @override
  Future<bool> didPopRoute() async {
    return await _handleBackPressed();
  }

  @override
  void didChangePlatformBrightness() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startForegroundLease();
      if (PlatformFeatures.isDesktop) {
        unawaited(DesktopTrayService.instance.refreshMenu());
      } else {
        unawaited(_consumePendingWidgetRoute());
        unawaited(SharedHomeworkService.instance.consumeAndHandlePending());
        // 回到前台立即刷新一次（定时器可能已被系统挂起）
        ScholarWidgetSync.sync();
        unawaited(ECardWidgetMessenger.updatePaymentCode());
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _stopForegroundLease();
      if (!PlatformFeatures.isDesktop) {
        // 离开前台时补一次推送
        ScholarWidgetSync.sync();
      }
    }
    if (state == AppLifecycleState.paused && !PlatformFeatures.isDesktop) {
      ECardWidgetMessenger.update();
      ECardWidgetMessenger.updatePaymentCode();
    }
  }

  void _startForegroundLease() {
    unawaited(RefreshCoordinator.setForegroundActive(true));
    _foregroundLeaseHeartbeat ??= Timer.periodic(
      RefreshCoordinator.foregroundHeartbeatInterval,
      (_) => unawaited(RefreshCoordinator.setForegroundActive(true)),
    );
  }

  void _stopForegroundLease() {
    _foregroundLeaseHeartbeat?.cancel();
    _foregroundLeaseHeartbeat = null;
    unawaited(RefreshCoordinator.setForegroundActive(false));
  }

  @override
  Widget build(BuildContext context) {
    final option = Get.find<Option>(tag: 'option');
    final themeController = Get.find<AelThemeController>(
      tag: 'themeController',
    );
    return Obx(() {
      final platformBrightness =
          WidgetsBinding.instance.platformDispatcher.platformBrightness;
      final bundle = themeController.resolveForOption(
        option,
        platformBrightness: platformBrightness,
      );
      if (PlatformFeatures.isOhos) {
        themeController.syncNativeAccent(option, bundle);
      } else if (PlatformFeatures.isDesktop) {
        unawaited(
          DesktopWindowService.instance.updateBackgroundColor(
            bundle.aelTheme.colors.pageBg,
          ),
        );
      }

      return GetCupertinoApp(
        theme: bundle.cupertinoTheme,
        localizationsDelegates: const [
          GlobalMaterialLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
        ],
        supportedLocales: const [Locale('zh'), Locale('en')],
        locale: const Locale('zh'),
        builder: (context, child) {
          final resolvedPlatformBrightness = MediaQuery.platformBrightnessOf(
            context,
          );
          final effectiveBundle =
              resolvedPlatformBrightness == platformBrightness
              ? bundle
              : themeController.resolveForOption(
                  option,
                  platformBrightness: resolvedPlatformBrightness,
                );
          if (PlatformFeatures.isOhos) {
            themeController.syncNativeAccent(option, effectiveBundle);
          }
          final resolvedBrightness = effectiveBundle.aelTheme.colors.brightness;
          final isDark = resolvedBrightness == Brightness.dark;
          final overlayStyle =
              (isDark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark)
                  .copyWith(
                    statusBarColor: const Color(0x00000000),
                    systemNavigationBarColor: const Color(0x00000000),
                    systemNavigationBarIconBrightness: isDark
                        ? Brightness.light
                        : Brightness.dark,
                  );
          return AnnotatedRegion<SystemUiOverlayStyle>(
            value: overlayStyle,
            child: CupertinoTheme(
              data: effectiveBundle.cupertinoTheme,
              child: MiuixTheme(
                data: effectiveBundle.miuixTheme,
                child: Theme(
                  data: effectiveBundle.materialTheme,
                  child: MediaQuery(
                    data: MediaQuery.of(context).copyWith(
                      alwaysUse24HourFormat: true,
                      platformBrightness: resolvedBrightness,
                    ),
                    child: child!,
                  ),
                ),
              ),
            ),
          );
        },
        title: 'Helechron',
        initialRoute: '/',
        onGenerateRoute: (settings) {
          switch (settings.name) {
            case '/ecardpaypage':
              return AelPageRoute<void>(
                settings: settings,
                builder: (_) => const ECardPayPage(),
              );
            case '/':
            default:
              return AelPageRoute<void>(
                settings: settings,
                builder: (_) => const HomePage(title: 'Helechron'),
              );
          }
        },
        debugShowCheckedModeBanner: false,
        navigatorKey: navigatorKey,
        navigatorObservers: [_nativeBarVisibilityObserver],
      );
    });
  }

  void _initAppLinks() {
    final appLinks = AppLinks();
    appLinks.uriLinkStream.listen((uri) {
      if (uri.toString() == 'celechron://ecardpaypage') {
        navigator?.popUntil(
          (route) => !(route.settings.name?.endsWith('ecardpaypage') ?? false),
        );
        navigator?.pushNamed('/ecardpaypage');
      }
    });
  }
}
