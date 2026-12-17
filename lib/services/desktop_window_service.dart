import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:window_manager/window_manager.dart';

import 'package:celechron/database/database_helper.dart';
import 'package:celechron/services/desktop_tray_service.dart';
import 'package:celechron/utils/platform_features.dart';

/// 桌面窗口几何状态快照（宽、高、坐标、是否最大化）。
class DesktopWindowBounds {
  const DesktopWindowBounds({
    required this.width,
    required this.height,
    this.x,
    this.y,
    this.isMaximized = false,
  });

  final double width;
  final double height;
  final double? x;
  final double? y;
  final bool isMaximized;

  static const double defaultWidth = 1180;
  static const double defaultHeight = 760;
  static const double minWidth = 520;
  static const double minHeight = 560;

  Map<String, dynamic> toJson() => {
    'width': width,
    'height': height,
    if (x != null) 'x': x,
    if (y != null) 'y': y,
    'isMaximized': isMaximized,
  };

  static DesktopWindowBounds fromJson(Map<dynamic, dynamic>? raw) {
    if (raw == null) {
      return const DesktopWindowBounds(
        width: defaultWidth,
        height: defaultHeight,
      );
    }
    final w = ((raw['width'] as num?)?.toDouble() ?? defaultWidth).clamp(
      minWidth,
      4096.0,
    );
    final h = ((raw['height'] as num?)?.toDouble() ?? defaultHeight).clamp(
      minHeight,
      2560.0,
    );
    final rawX = (raw['x'] as num?)?.toDouble();
    final rawY = (raw['y'] as num?)?.toDouble();
    // 防止拔掉外接屏后窗口坐标落在极端不可见区域
    final validPos =
        rawX != null &&
        rawY != null &&
        rawX >= -1600 &&
        rawX <= 6000 &&
        rawY >= -800 &&
        rawY <= 3600;
    return DesktopWindowBounds(
      width: w,
      height: h,
      x: validPos ? rawX : null,
      y: validPos ? rawY : null,
      isMaximized: raw['isMaximized'] == true,
    );
  }
}

/// 桌面端窗口生命周期管理：
/// 1. 启动阶段严格在首帧就绪且恢复上次记忆尺寸/位置后一次性 `show()`，杜绝白屏/跳动闪烁；
/// 2. 持续监听缩放/移动/最大化事件并防抖持久化，下次启动精准还原；
/// 3. 拦截关闭按钮，支持按设置最小化到系统托盘常驻运行。
class DesktopWindowService with WindowListener {
  DesktopWindowService._();
  static final DesktopWindowService instance = DesktopWindowService._();

  static const String _boxName = 'dbDesktopWindow';
  static const String _kBounds = 'windowBounds';
  static const String _kMinimizeToTray = 'minimizeToTrayOnClose';

  Box? _windowBox;
  Timer? _saveDebounce;
  bool _initialized = false;
  bool _isExiting = false;
  bool _windowRevealed = false;

  /// 记录非最大化状态下的正常窗口尺寸/坐标，确保最大化后退出也能记住还原尺寸。
  DesktopWindowBounds _lastNormalBounds = const DesktopWindowBounds(
    width: DesktopWindowBounds.defaultWidth,
    height: DesktopWindowBounds.defaultHeight,
  );
  bool _isMaximized = false;

  Future<Box?> _ensureBox() async {
    if (_windowBox != null && _windowBox!.isOpen) return _windowBox;
    try {
      if (Hive.isBoxOpen(_boxName)) {
        _windowBox = Hive.box(_boxName);
      } else {
        _windowBox = await Hive.openBox(_boxName);
      }
      return _windowBox;
    } catch (e) {
      debugPrint('DesktopWindowService _ensureBox failed: $e');
      return null;
    }
  }

  /// 是否在点击关闭按钮时最小化到系统托盘（默认 true）。
  bool get minimizeToTrayOnClose {
    final val = _windowBox?.get(_kMinimizeToTray);
    if (val is bool) return val;
    return true;
  }

  Future<void> setMinimizeToTrayOnClose(bool value) async {
    final box = await _ensureBox();
    await box?.put(_kMinimizeToTray, value);
    if (Get.isRegistered<DatabaseHelper>(tag: 'db')) {
      try {
        await Get.find<DatabaseHelper>(
          tag: 'db',
        ).optionsBox.put(_kMinimizeToTray, value);
      } catch (_) {}
    }
  }

  /// 在 `main()` 中调用：初始化 window_manager 并一次性恢复上次保存的窗口大小与位置，
  /// 等待首帧渲染完成后再显示，避免启动阶段闪烁或位置跳动。
  Future<void> initializeAndShow({required Color backgroundColor}) async {
    if (!PlatformFeatures.isDesktop) return;
    if (_initialized) {
      await showAndFocus();
      return;
    }
    _initialized = true;

    try {
      await windowManager.ensureInitialized();
      final box = await _ensureBox();
      final saved = DesktopWindowBounds.fromJson(box?.get(_kBounds) as Map?);
      _lastNormalBounds = DesktopWindowBounds(
        width: saved.width,
        height: saved.height,
        x: saved.x,
        y: saved.y,
        isMaximized: false,
      );
      _isMaximized = saved.isMaximized;

      final options = WindowOptions(
        size: Size(saved.width, saved.height),
        minimumSize: const Size(
          DesktopWindowBounds.minWidth,
          DesktopWindowBounds.minHeight,
        ),
        center: saved.x == null || saved.y == null,
        backgroundColor: backgroundColor,
        title: 'Helechron',
        skipTaskbar: false,
      );

      windowManager.addListener(this);
      await windowManager.setPreventClose(true);

      await windowManager.waitUntilReadyToShow(options, () async {
        if (saved.x != null && saved.y != null) {
          await windowManager.setPosition(Offset(saved.x!, saved.y!));
        }
        if (saved.isMaximized) {
          await windowManager.maximize();
        }
        await windowManager.show();
        await windowManager.focus();
        _windowRevealed = true;
      });
    } catch (e) {
      debugPrint('DesktopWindowService initializeAndShow failed: $e');
      if (!_windowRevealed) {
        try {
          await windowManager.show();
          _windowRevealed = true;
        } catch (_) {}
      }
    }
  }

  /// 同步原生窗口背景色，防止切换主题或缩放时露出反色闪底。
  Future<void> updateBackgroundColor(Color color) async {
    if (!PlatformFeatures.isDesktop || !_initialized) return;
    try {
      await windowManager.setBackgroundColor(color);
    } catch (_) {}
  }

  /// 切换操作系统级真全屏（不会破坏已记忆的常规窗口尺寸与位置）。
  Future<void> setSystemFullScreen(bool enabled) async {
    if (!PlatformFeatures.isDesktop) return;
    try {
      if (enabled) {
        await _persistCurrentBoundsNow();
      }
      final current = await windowManager.isFullScreen();
      if (current != enabled) {
        await windowManager.setFullScreen(enabled);
      }
    } catch (e) {
      debugPrint('DesktopWindowService setSystemFullScreen($enabled) failed: $e');
    }
  }

  /// 恢复并置顶主窗口（托盘点击 / 通知点击 / 单实例重复启动唤醒）。
  Future<void> showAndFocus() async {
    if (!PlatformFeatures.isDesktop) return;
    try {
      if (await windowManager.isMinimized()) {
        await windowManager.restore();
      }
      if (!await windowManager.isVisible()) {
        await windowManager.show();
      }
      await windowManager.focus();
      _windowRevealed = true;
    } catch (e) {
      debugPrint('DesktopWindowService showAndFocus failed: $e');
    }
  }

  Future<void> hideToTray() async {
    if (!PlatformFeatures.isDesktop) return;
    await _persistCurrentBoundsNow();
    try {
      await windowManager.hide();
    } catch (e) {
      debugPrint('DesktopWindowService hideToTray failed: $e');
    }
  }

  /// 真正退出应用（保存窗口尺寸 → 清理托盘 → 销毁窗口）。
  Future<void> exitApplication() async {
    if (_isExiting) return;
    _isExiting = true;
    _saveDebounce?.cancel();
    await _persistCurrentBoundsNow();
    await DesktopTrayService.instance.dispose();
    try {
      await windowManager.setPreventClose(false);
      await windowManager.destroy();
    } catch (_) {
      exit(0);
    }
  }

  void _scheduleSaveBounds() {
    if (!_windowRevealed || _isExiting) return;
    _saveDebounce?.cancel();
    _saveDebounce = Timer(
      const Duration(milliseconds: 300),
      () => unawaited(_persistCurrentBoundsNow()),
    );
  }

  Future<void> _persistCurrentBoundsNow() async {
    if (!_initialized) return;
    try {
      final visible = await windowManager.isVisible();
      final minimized = await windowManager.isMinimized();
      final fullScreen = await windowManager.isFullScreen();
      if (!visible || minimized || fullScreen) return;

      final maximized = await windowManager.isMaximized();
      _isMaximized = maximized;
      if (!maximized) {
        final bounds = await windowManager.getBounds();
        if (bounds.width >= DesktopWindowBounds.minWidth &&
            bounds.height >= DesktopWindowBounds.minHeight) {
          _lastNormalBounds = DesktopWindowBounds(
            width: bounds.width,
            height: bounds.height,
            x: bounds.left,
            y: bounds.top,
            isMaximized: false,
          );
        }
      }
      final toSave = DesktopWindowBounds(
        width: _lastNormalBounds.width,
        height: _lastNormalBounds.height,
        x: _lastNormalBounds.x,
        y: _lastNormalBounds.y,
        isMaximized: _isMaximized,
      );
      final box = await _ensureBox();
      await box?.put(_kBounds, toSave.toJson());
    } catch (e) {
      debugPrint('DesktopWindowService _persistCurrentBoundsNow failed: $e');
    }
  }

  @override
  void onWindowResize() {
    _scheduleSaveBounds();
  }

  @override
  void onWindowResized() {
    _scheduleSaveBounds();
  }

  @override
  void onWindowMove() {
    _scheduleSaveBounds();
  }

  @override
  void onWindowMoved() {
    _scheduleSaveBounds();
  }

  @override
  void onWindowMaximize() {
    _isMaximized = true;
    _scheduleSaveBounds();
  }

  @override
  void onWindowUnmaximize() {
    _isMaximized = false;
    _scheduleSaveBounds();
  }

  @override
  void onWindowClose() async {
    if (_isExiting) return;
    await _persistCurrentBoundsNow();
    if (minimizeToTrayOnClose && DesktopTrayService.instance.isReady) {
      await windowManager.hide();
    } else {
      await exitApplication();
    }
  }
}
