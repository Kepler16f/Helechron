import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:get/get.dart';

import 'package:celechron/model/option.dart';
import 'package:celechron/model/scholar.dart';
import 'package:celechron/services/desktop_tray_service.dart';
import 'package:celechron/services/exam_reminder_service.dart';
import 'package:celechron/utils/platform_features.dart';
import 'package:celechron/worker/background_app_refresh.dart';

/// 桌面端后台常驻刷新服务（配合系统托盘运行）：
/// - 启动后延迟检查一次考前 1 小时提醒；
/// - 托盘常驻期间每 15 分钟自动检测成绩出分变动、DDL 截止与考前提醒，并弹出系统通知；
/// - 刷新完成后同步更新托盘菜单中的下节课倒计时。
class DesktopBackgroundRefreshService {
  DesktopBackgroundRefreshService._();
  static final DesktopBackgroundRefreshService instance =
      DesktopBackgroundRefreshService._();

  Timer? _initialCheckTimer;
  Timer? _periodicTimer;
  bool _running = false;

  void start() {
    if (!PlatformFeatures.isDesktop) return;
    stop();

    _initialCheckTimer = Timer(const Duration(seconds: 45), () {
      unawaited(_runExamCheckOnly());
    });

    _periodicTimer = Timer.periodic(
      const Duration(minutes: 15),
      (_) => unawaited(_runCycle()),
    );
  }

  void stop() {
    _initialCheckTimer?.cancel();
    _initialCheckTimer = null;
    _periodicTimer?.cancel();
    _periodicTimer = null;
  }

  Future<void> _runExamCheckOnly() async {
    try {
      if (!Get.isRegistered<Rx<Scholar>>(tag: 'scholar')) return;
      final scholar = Get.find<Rx<Scholar>>(tag: 'scholar').value;
      if (!scholar.isLogan) return;
      await ExamReminderService.checkAndNotifyUpcomingExams(scholar);
      await DesktopTrayService.instance.refreshMenu();
    } catch (e) {
      debugPrint('DesktopBackgroundRefreshService exam check failed: $e');
    }
  }

  Future<void> _runCycle() async {
    if (_running) return;
    _running = true;
    try {
      if (Get.isRegistered<Option>(tag: 'option')) {
        final opt = Get.find<Option>(tag: 'option');
        final anyEnabled =
            opt.pushOnGradeChange.value ||
            opt.pushOnDdlReminder.value ||
            opt.pushOnExamReminder.value;
        if (!anyEnabled) {
          await DesktopTrayService.instance.refreshMenu();
          return;
        }
      }
      await refreshScholar();
      await DesktopTrayService.instance.refreshMenu(force: true);
    } catch (e) {
      debugPrint('DesktopBackgroundRefreshService cycle failed: $e');
    } finally {
      _running = false;
    }
  }
}
