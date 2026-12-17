import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:tray_manager/tray_manager.dart';

import 'package:celechron/model/period.dart';
import 'package:celechron/model/scholar.dart';
import 'package:celechron/services/desktop_window_service.dart';
import 'package:celechron/utils/platform_features.dart';

/// 桌面端系统托盘（Windows Tray / macOS Menu Bar / Linux AppIndicator）：
/// - 托盘菜单实时显示当前上课中或下一节课倒计时与地点（替代移动端桌面课程小组件）；
/// - 支持左键唤醒窗口、右键快速刷新与退出。
class DesktopTrayService with TrayListener {
  DesktopTrayService._();
  static final DesktopTrayService instance = DesktopTrayService._();

  static const String _kMenuShow = 'show_window';
  static const String _kMenuRefresh = 'refresh_scholar';
  static const String _kMenuExit = 'exit_app';

  bool _initialized = false;
  bool get isReady => _initialized;
  Timer? _menuRefreshTimer;
  String? _lastCourseLine;

  Future<void> initialize() async {
    if (!PlatformFeatures.hasSystemTray || _initialized) return;
    try {
      final iconPath = Platform.isWindows
          ? 'assets/tray_icon.ico'
          : 'assets/tray_icon.png';
      await trayManager.setIcon(iconPath);
      if (!Platform.isLinux) {
        await trayManager.setToolTip('Helechron');
      }
      trayManager.addListener(this);
      _initialized = true;
      await refreshMenu(force: true);

      _menuRefreshTimer?.cancel();
      _menuRefreshTimer = Timer.periodic(
        const Duration(minutes: 1),
        (_) => unawaited(refreshMenu()),
      );
    } catch (e) {
      debugPrint('DesktopTrayService initialize failed: $e');
    }
  }

  /// 根据当前课表刷新托盘右键菜单与悬浮提示。
  Future<void> refreshMenu({bool force = false}) async {
    if (!_initialized) return;
    final statusLine = _buildNextCourseLine();
    if (!force && statusLine == _lastCourseLine) return;
    _lastCourseLine = statusLine;

    try {
      if (!Platform.isLinux) {
        await trayManager.setToolTip(
          statusLine == null ? 'Helechron' : 'Helechron · $statusLine',
        );
      }
      final items = <MenuItem>[
        if (statusLine != null) MenuItem(label: statusLine, disabled: true),
        if (statusLine != null) MenuItem.separator(),
        MenuItem(key: _kMenuShow, label: '显示 Helechron'),
        MenuItem(key: _kMenuRefresh, label: '立即刷新学业数据'),
        MenuItem.separator(),
        MenuItem(key: _kMenuExit, label: '退出 Helechron'),
      ];
      await trayManager.setContextMenu(Menu(items: items));
    } catch (e) {
      debugPrint('DesktopTrayService refreshMenu failed: $e');
    }
  }

  String? _buildNextCourseLine() {
    try {
      if (!Get.isRegistered<Rx<Scholar>>(tag: 'scholar')) return null;
      final scholar = Get.find<Rx<Scholar>>(tag: 'scholar').value;
      if (!scholar.isLogan) return '未登录浙大账号';

      final now = DateTime.now();
      final upcoming =
          scholar.periods.where((p) => p.endTime.isAfter(now)).toList()
            ..sort((a, b) => a.startTime.compareTo(b.startTime));
      if (upcoming.isEmpty) return '近期暂无课程';

      final Period next = upcoming.first;
      String pad(int n) => n.toString().padLeft(2, '0');
      final timeStr = '${pad(next.startTime.hour)}:${pad(next.startTime.minute)}';
      final loc = next.location.trim().isNotEmpty ? ' · ${next.location.trim()}' : '';

      if (!next.startTime.isAfter(now)) {
        final leftMin = next.endTime.difference(now).inMinutes.clamp(1, 999);
        return '上课中：${next.summary}（余 $leftMin 分钟）$loc';
      }

      final diff = next.startTime.difference(now);
      if (diff.inMinutes <= 120) {
        return '${diff.inMinutes} 分钟后：${next.summary} ($timeStr)$loc';
      }
      final sameDay =
          next.startTime.year == now.year &&
          next.startTime.month == now.month &&
          next.startTime.day == now.day;
      final dayLabel = sameDay ? '今天' : '${next.startTime.month}/${next.startTime.day}';
      return '下节课：$dayLabel $timeStr ${next.summary}$loc';
    } catch (_) {
      return null;
    }
  }

  Future<void> dispose() async {
    _menuRefreshTimer?.cancel();
    _menuRefreshTimer = null;
    if (!_initialized) return;
    _initialized = false;
    try {
      trayManager.removeListener(this);
      await trayManager.destroy();
    } catch (_) {}
  }

  @override
  void onTrayIconMouseDown() {
    if (Platform.isMacOS) {
      trayManager.popUpContextMenu();
    } else {
      unawaited(DesktopWindowService.instance.showAndFocus());
    }
  }

  @override
  void onTrayIconRightMouseDown() {
    trayManager.popUpContextMenu();
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case _kMenuShow:
        unawaited(DesktopWindowService.instance.showAndFocus());
      case _kMenuRefresh:
        unawaited(_triggerManualRefresh());
      case _kMenuExit:
        unawaited(DesktopWindowService.instance.exitApplication());
    }
  }

  Future<void> _triggerManualRefresh() async {
    try {
      if (!Get.isRegistered<Rx<Scholar>>(tag: 'scholar')) return;
      final scholar = Get.find<Rx<Scholar>>(tag: 'scholar');
      if (!scholar.value.isLogan) return;
      await scholar.value.refresh(onPartialUpdate: scholar.refresh);
      scholar.refresh();
      await refreshMenu(force: true);
    } catch (e) {
      debugPrint('DesktopTrayService _triggerManualRefresh failed: $e');
    }
  }
}
