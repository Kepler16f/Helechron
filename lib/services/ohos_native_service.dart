import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:celechron/services/desktop_native_service.dart';
import 'package:celechron/services/desktop_tray_service.dart';
import 'package:celechron/services/mobile_native_service.dart';
import 'package:celechron/utils/platform_features.dart';

export 'package:celechron/services/mobile_native_service.dart'
    show AelNotificationChannel;

class OhosNativeService {
  OhosNativeService._();
  static final OhosNativeService instance = OhosNativeService._();

  static const MethodChannel _channel = MethodChannel(
    'top.celechron.helechron/native',
  );

  /// 最近一次日历同步失败的原生错误信息，用于诊断与向用户展示
  String? lastCalendarError;

  /// 最近一次文件选择/读取失败的原生错误信息
  String? lastFilePickError;

  /// Flutter 侧底栏显隐通知（用于 Android/iOS 自绘悬浮/原生底栏在路由/弹窗时平滑升降）
  final ValueNotifier<bool> bottomBarVisibleNotifier = ValueNotifier<bool>(
    true,
  );

  // ==================== Calendar ====================

  /// 检查日历权限
  Future<bool> checkCalendarPermission() async {
    if (PlatformFeatures.isDesktop) return false;
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.checkCalendarPermission();
    }
    try {
      final result = await _channel.invokeMethod<bool>(
        'checkCalendarPermission',
      );
      return result ?? false;
    } on PlatformException catch (e) {
      debugPrint('checkCalendarPermission failed: $e');
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 请求日历权限
  Future<bool> requestCalendarPermission() async {
    if (PlatformFeatures.isDesktop) return false;
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.requestCalendarPermission();
    }
    try {
      final result = await _channel.invokeMethod<bool>(
        'requestCalendarPermission',
      );
      return result ?? false;
    } on PlatformException catch (e) {
      debugPrint('requestCalendarPermission failed: $e');
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 同步课程事件到系统日历
  /// [reminderMinutes] 提前提醒分钟数
  /// [useAlarm] true 使用闹钟代理提醒，false 使用系统日历通知提醒
  /// 返回成功插入的事件数
  Future<int> syncCalendarEvents(
    List<Map<String, dynamic>> events, {
    int reminderMinutes = 15,
    bool useAlarm = false,
  }) async {
    if (PlatformFeatures.isDesktop) {
      lastCalendarError = '桌面端请使用导出 iCal (.ics) 导入系统日历';
      return 0;
    }
    if (PlatformFeatures.usesFlutterPlugins) {
      final count = await MobileNativeService.instance.syncCalendarEvents(
        events,
        reminderMinutes: reminderMinutes,
        useAlarm: useAlarm,
      );
      lastCalendarError = MobileNativeService.instance.lastCalendarError;
      return count;
    }
    try {
      lastCalendarError = null;
      final result = await _channel.invokeMethod<int>('syncCalendarEvents', {
        'events': events,
        'reminderMinutes': reminderMinutes,
        'useAlarm': useAlarm,
      });
      return result ?? 0;
    } on PlatformException catch (e) {
      lastCalendarError = '${e.code}: ${e.message} ${e.details ?? ''}';
      debugPrint('syncCalendarEvents failed: $lastCalendarError');
      return 0;
    } on MissingPluginException {
      lastCalendarError = '原生通道不可用 (MissingPluginException)';
      debugPrint('syncCalendarEvents failed: $lastCalendarError');
      return 0;
    }
  }

  /// 清除已同步的日历事件
  Future<int> clearCalendarEvents() async {
    if (PlatformFeatures.isDesktop) return 0;
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.clearCalendarEvents();
    }
    try {
      final result = await _channel.invokeMethod<int>('clearCalendarEvents');
      return result ?? 0;
    } on PlatformException catch (e) {
      debugPrint('clearCalendarEvents failed: $e');
      return 0;
    } on MissingPluginException {
      return 0;
    }
  }

  /// 检查是否存在已同步的 Helechron 日历
  Future<bool> hasSyncedCalendar() async {
    if (PlatformFeatures.isDesktop) return false;
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.hasSyncedCalendar();
    }
    try {
      final result = await _channel.invokeMethod<bool>('hasSyncedCalendar');
      return result ?? false;
    } on PlatformException catch (e) {
      debugPrint('hasSyncedCalendar failed: $e');
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 获取系统日历写入诊断信息（账户、事件总数、本应用事件数）
  Future<String> calendarDiagnostics() async {
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.calendarDiagnostics();
    }
    try {
      final result = await _channel.invokeMethod<String>('calendarDiagnostics');
      return result ?? '';
    } on PlatformException catch (e) {
      return 'diagnostics failed: $e';
    } on MissingPluginException {
      return 'native channel unavailable';
    }
  }

  /// 自测：逐步测试日历 API 各环节（权限→获取日历→添加测试事件→回读→清理）
  Future<String> calendarSelfTest() async {
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.calendarSelfTest();
    }
    try {
      final result = await _channel.invokeMethod<String>('calendarSelfTest');
      return result ?? '';
    } on PlatformException catch (e) {
      return 'selfTest platform error: $e';
    } on MissingPluginException {
      return 'selfTest: native channel unavailable';
    }
  }

  // ==================== Notifications ====================

  /// 请求通知权限
  Future<bool> requestNotificationPermission() async {
    if (PlatformFeatures.isDesktop) {
      return DesktopNativeService.instance.requestNotificationPermission();
    }
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.requestNotificationPermission();
    }
    try {
      final result = await _channel.invokeMethod<bool>(
        'requestNotificationPermission',
      );
      return result ?? false;
    } on PlatformException catch (e) {
      debugPrint('requestNotificationPermission failed: $e');
      return false;
    } on MissingPluginException {
      debugPrint('OhosNativeService not available on this platform');
      return false;
    }
  }

  /// 检查是否拥有通知权限
  Future<bool> isNotificationEnabled() async {
    if (PlatformFeatures.isDesktop) {
      return DesktopNativeService.instance.isNotificationEnabled();
    }
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.isNotificationEnabled();
    }
    try {
      final result = await _channel.invokeMethod<bool>('isNotificationEnabled');
      return result ?? false;
    } on PlatformException catch (e) {
      debugPrint('isNotificationEnabled failed: $e');
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 发送本地通知
  Future<bool> showNotification({
    required int id,
    required String title,
    required String text,
    String? additionalText,
    AelNotificationChannel channel = AelNotificationChannel.general,
  }) async {
    if (PlatformFeatures.isDesktop) {
      return DesktopNativeService.instance.showNotification(
        id: id,
        title: title,
        text: text,
        additionalText: additionalText,
        channel: channel,
      );
    }
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.showNotification(
        id: id,
        title: title,
        text: text,
        additionalText: additionalText,
        channel: channel,
      );
    }
    try {
      final result = await _channel.invokeMethod<bool>('showNotification', {
        'id': id,
        'title': title,
        'text': text,
        'additionalText': additionalText ?? '',
      });
      return result ?? false;
    } on PlatformException catch (e) {
      debugPrint('showNotification failed: $e');
      return false;
    } on MissingPluginException {
      debugPrint('showNotification: platform channel not available');
      return false;
    }
  }

  /// 取消特定通知
  Future<bool> cancelNotification(int id) async {
    if (PlatformFeatures.isDesktop) {
      return DesktopNativeService.instance.cancelNotification(id);
    }
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.cancelNotification(id);
    }
    try {
      final result = await _channel.invokeMethod<bool>('cancelNotification', {
        'id': id,
      });
      return result ?? false;
    } on PlatformException catch (e) {
      debugPrint('cancelNotification failed: $e');
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 取消所有通知
  Future<bool> cancelAllNotifications() async {
    if (PlatformFeatures.isDesktop) {
      return DesktopNativeService.instance.cancelAllNotifications();
    }
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.cancelAllNotifications();
    }
    try {
      final result = await _channel.invokeMethod<bool>(
        'cancelAllNotifications',
      );
      return result ?? false;
    } on PlatformException catch (e) {
      debugPrint('cancelAllNotifications failed: $e');
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  // ==================== Widgets ====================

  /// 向原生写入小组件数据（通用键值）
  Future<void> setWidgetData(String key, String value) async {
    if (PlatformFeatures.isDesktop) return;
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.setWidgetData(key, value);
    }
    try {
      await _channel.invokeMethod('setWidgetData', {
        'key': key,
        'value': value,
      });
    } on PlatformException catch (e) {
      debugPrint('setWidgetData failed: $e');
    } on MissingPluginException {
      // Not on HarmonyOS
    }
  }

  /// 更新付款码小组件数据
  Future<void> updatePaymentCodeWidget({
    required String code,
    String displayName = '付款码',
  }) async {
    if (PlatformFeatures.isDesktop) return;
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.updatePaymentCodeWidget(
        code: code,
        displayName: displayName,
      );
    }
    try {
      await _channel.invokeMethod('updatePaymentCodeWidget', {
        'paymentCode': code,
        'displayName': displayName,
      });
    } on PlatformException catch (e) {
      debugPrint('updatePaymentCodeWidget failed: $e');
    } on MissingPluginException {
      // Not on HarmonyOS
    }
  }

  /// 将校园卡鉴权凭据写入小组件本地存储，
  /// 供桌面小组件与放大页在原生侧直接重新取码（包括墓碑后台/进程被杀时自动重登）。
  Future<void> setPaymentCredentials({
    required String synjonesAuth,
    required String eCardAccount,
    String? username,
    String? password,
    bool clear = false,
  }) async {
    if (PlatformFeatures.isDesktop) return;
    try {
      await _channel.invokeMethod('setPaymentCredentials', {
        'synjonesAuth': synjonesAuth,
        'eCardAccount': eCardAccount,
        if (username != null) 'username': username,
        if (password != null) 'password': password,
        if (clear) 'clear': true,
      });
    } on PlatformException catch (e) {
      debugPrint('setPaymentCredentials failed: $e');
    } on MissingPluginException {
      // Not on HarmonyOS
    }
  }

  /// 更新课程小组件数据。
  ///
  /// [coursesJson] 为后续若干节课的紧凑 JSON 数组，字段：
  /// `s` 开始时间戳(ms)、`e` 结束时间戳(ms)、`n` 课程名、`t` 时间区间、
  /// `l` 地点、`c` 教师。状态/倒计时/进度/当前课程选择均由原生侧依据
  /// 当前时间计算，因此系统级刷新（定时、下次刷新）无需 Dart 参与，
  /// 应用被杀后也能正确切换课程。
  Future<void> updateCourseWidget({
    required String coursesJson,
    required int leadWindowMinutes,
  }) async {
    if (PlatformFeatures.isDesktop) {
      await DesktopTrayService.instance.refreshMenu();
      return;
    }
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.updateCourseWidget(
        coursesJson: coursesJson,
        leadWindowMinutes: leadWindowMinutes,
      );
    }
    try {
      await _channel.invokeMethod('updateCourseWidget', {
        'coursesJson': coursesJson,
        'leadWindowMinutes': leadWindowMinutes,
      });
    } on PlatformException catch (e) {
      debugPrint('updateCourseWidget failed: $e');
    } on MissingPluginException {
      // Not on HarmonyOS
    }
  }

  /// 清除课程小组件（无课或已全部结课）
  Future<void> clearCourseWidget() async {
    await updateCourseWidget(coursesJson: '[]', leadWindowMinutes: 120);
  }

  /// 设置底部 Tab 栏样式（鸿蒙原生 ArkTS 接口）
  /// [materialLevel] 沉浸光感强度档位：10=跟随系统 0=精致 1=柔和 2=流畅
  /// [primaryColorHex] 可选主色十六进制（如 `#007AFF`），同步原生底栏选中色
  Future<void> setBottomBarStyle({
    required bool floating,
    required bool immersiveLight,
    int materialLevel = 10,
    String? primaryColorHex,
  }) async {
    if (PlatformFeatures.isDesktop) return;
    try {
      await _channel.invokeMethod('setBottomBarStyle', {
        'floating': floating,
        'immersiveLight': immersiveLight,
        'materialLevel': materialLevel,
        if (primaryColorHex != null) 'primaryColorHex': primaryColorHex,
      });
    } on PlatformException catch (e) {
      debugPrint('setBottomBarStyle failed: $e');
    } on MissingPluginException {}
  }

  /// 通知原生侧当前选中 Tab
  Future<void> setCurrentTab(int index) async {
    if (PlatformFeatures.isDesktop) return;
    try {
      await _channel.invokeMethod('setCurrentTab', {'index': index});
    } on PlatformException catch (e) {
      debugPrint('setCurrentTab failed: $e');
    } on MissingPluginException {}
  }

  /// 显示/隐藏原生底栏（弹出 Flutter 模态窗口时隐藏，避免遮挡弹窗）
  Future<void> setBottomBarVisible(bool visible) async {
    bottomBarVisibleNotifier.value = visible;
    if (PlatformFeatures.isDesktop) return;
    try {
      await _channel.invokeMethod('setBottomBarVisible', {'visible': visible});
    } on PlatformException catch (e) {
      debugPrint('setBottomBarVisible failed: $e');
    } on MissingPluginException {}
  }

  // ==================== File Picker ====================

  /// 打开系统文档选择器并读取一个文本文件（备份恢复 / iCal 导入用）。
  /// 返回 {name, content}；用户取消、通道不可用或读取失败时返回 null。
  /// 选择器由系统授予临时读取授权，无需额外存储权限。
  Future<Map<String, String>?> pickTextFile() async {
    if (PlatformFeatures.isDesktop) {
      final res = await DesktopNativeService.instance.pickTextFile();
      lastFilePickError = DesktopNativeService.instance.lastFilePickError;
      return res;
    }
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.pickTextFile();
    }
    try {
      final result = await _channel.invokeMethod<Map<Object, Object?>>(
        'pickTextFile',
      );
      if (result == null) return null;
      final name = result['name'];
      final content = result['content'];
      if (name is String && content is String && content.isNotEmpty) {
        return {'name': name, 'content': content};
      }
      return null;
    } on PlatformException catch (e) {
      lastFilePickError = e.message ?? e.code;
      debugPrint('pickTextFile failed: $e');
      return null;
    } on MissingPluginException {
      debugPrint('pickTextFile: platform channel not available');
      return null;
    }
  }

  /// 打开系统文档选择器选择任意文件（作业提交附件用）。
  /// 返回包含 {'name': String, 'size': int, 'path': String?, 'bytes': Uint8List?} 的 Map；
  /// 用户取消、通道不可用或选择失败时返回 null。
  Future<Map<String, dynamic>?> pickAnyFile() async {
    if (PlatformFeatures.isDesktop) {
      final list = await DesktopNativeService.instance.pickAnyFiles(
        maxCount: 1,
      );
      lastFilePickError = DesktopNativeService.instance.lastFilePickError;
      return list.isEmpty ? null : list.first;
    }
    if (PlatformFeatures.usesFlutterPlugins) {
      final list = await MobileNativeService.instance.pickAnyFiles(maxCount: 1);
      return list.isEmpty ? null : list.first;
    }
    try {
      final result = await _channel.invokeMethod<Map<Object, Object?>>(
        'pickAnyFile',
      );
      if (result == null) return null;
      final name = result['name']?.toString() ?? '';
      final size = (result['size'] as num?)?.toInt() ?? 0;
      final path = result['path']?.toString();
      final bytes = result['bytes'] as Uint8List?;
      if (name.isNotEmpty &&
          size > 0 &&
          ((path != null && path.isNotEmpty) ||
              (bytes != null && bytes.isNotEmpty))) {
        return {
          'name': name,
          'size': size,
          if (path != null && path.isNotEmpty) 'path': path,
          if (bytes != null && bytes.isNotEmpty) 'bytes': bytes,
        };
      }
      return null;
    } on PlatformException catch (e) {
      lastFilePickError = e.message ?? e.code;
      debugPrint('pickAnyFile failed: $e');
      return null;
    } on MissingPluginException {
      debugPrint('pickAnyFile: platform channel not available');
      return null;
    }
  }

  /// 打开系统文档选择器选择任意文件（作业提交附件用，支持单选与一次多选）。
  /// 返回包含 [{'name': String, 'size': int, 'path': String?, 'bytes': Uint8List?}, ...] 的列表；
  /// 用户取消、通道不可用或选择失败时返回空列表 []。
  Future<List<Map<String, dynamic>>> pickAnyFiles({int maxCount = 10}) async {
    if (PlatformFeatures.isDesktop) {
      final list = await DesktopNativeService.instance.pickAnyFiles(
        maxCount: maxCount,
      );
      lastFilePickError = DesktopNativeService.instance.lastFilePickError;
      return list;
    }
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.pickAnyFiles(maxCount: maxCount);
    }
    try {
      lastFilePickError = null;
      final result = await _channel.invokeMethod<List<dynamic>>(
        'pickAnyFiles',
        {'maxCount': maxCount},
      );
      if (result == null || result.isEmpty) {
        return [];
      }
      final list = <Map<String, dynamic>>[];
      for (final item in result) {
        if (item is Map) {
          final name = item['name']?.toString() ?? '';
          final size = (item['size'] as num?)?.toInt() ?? 0;
          final path = item['path']?.toString();
          final bytes = item['bytes'] as Uint8List?;
          if (name.isNotEmpty &&
              size > 0 &&
              ((path != null && path.isNotEmpty) ||
                  (bytes != null && bytes.isNotEmpty))) {
            list.add({
              'name': name,
              'size': size,
              if (path != null && path.isNotEmpty) 'path': path,
              if (bytes != null && bytes.isNotEmpty) 'bytes': bytes,
            });
          }
        }
      }
      return list;
    } on PlatformException catch (e) {
      lastFilePickError = e.message ?? e.code;
      debugPrint('pickAnyFiles failed: $e');
      final single = await pickAnyFile();
      if (single != null) {
        return [single];
      }
      return [];
    } on MissingPluginException {
      debugPrint('pickAnyFiles: platform channel not available');
      return [];
    } catch (e) {
      lastFilePickError = '$e';
      debugPrint('pickAnyFiles error: $e');
      return [];
    }
  }

  /// 选择一个目录用于保存课件下载文件
  Future<String?> pickDirectory() async {
    lastFilePickError = null;
    if (PlatformFeatures.isDesktop) {
      final picked = await DesktopNativeService.instance.pickDirectory();
      lastFilePickError = DesktopNativeService.instance.lastFilePickError;
      return picked;
    }
    if (PlatformFeatures.usesFlutterPlugins) {
      final picked = await MobileNativeService.instance.pickDirectory();
      lastFilePickError = MobileNativeService.instance.lastFilePickError;
      return picked;
    }
    try {
      final result = await _channel.invokeMethod<String>('pickDirectory');
      if (result != null && result.trim().isNotEmpty) {
        return result.trim();
      }
      return null;
    } on PlatformException catch (e) {
      lastFilePickError = e.message ?? e.code;
      debugPrint('pickDirectory failed: $e');
      return null;
    } on MissingPluginException {
      lastFilePickError = '当前平台暂不支持系统文件夹选择器';
      return null;
    } catch (e) {
      lastFilePickError = '$e';
      debugPrint('pickDirectory failed: $e');
      return null;
    }
  }

  /// 将临时下载好的文件写入用户已授权的目标目录（适配 Android SAF / iOS 安全作用域 / 鸿蒙 FilePicker URI）
  Future<String?> copyFileToDirectory(
    String sourcePath,
    String targetDir,
    String fileName, {
    String? mimeType,
  }) async {
    if (PlatformFeatures.isDesktop) {
      final res = await DesktopNativeService.instance.copyFileToDirectory(
        sourcePath,
        targetDir,
        fileName,
        mimeType: mimeType,
      );
      lastFilePickError = DesktopNativeService.instance.lastFilePickError;
      return res;
    }
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.copyFileToDirectory(
        sourcePath,
        targetDir,
        fileName,
        mimeType: mimeType,
      );
    }
    try {
      final result = await _channel
          .invokeMethod<String>('copyFileToDirectory', {
            'sourcePath': sourcePath,
            'targetDir': targetDir,
            'fileName': fileName,
            'mimeType': mimeType ?? '',
          });
      if (result != null && result.trim().isNotEmpty) {
        return result.trim();
      }
      return null;
    } on PlatformException catch (e) {
      lastFilePickError = e.message ?? e.code;
      debugPrint('copyFileToDirectory failed: $e');
      return null;
    } on MissingPluginException {
      return null;
    } catch (e) {
      lastFilePickError = '$e';
      debugPrint('copyFileToDirectory failed: $e');
      return null;
    }
  }

  /// 调用系统原生“打开方式”弹窗打开已下载的文件
  Future<bool> openFileWithSystem(
    String filePath, {
    String? mimeType,
    String? title,
  }) async {
    if (PlatformFeatures.isDesktop) {
      return DesktopNativeService.instance.openFileWithSystem(
        filePath,
        mimeType: mimeType,
        title: title,
      );
    }
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.openFileWithSystem(
        filePath,
        mimeType: mimeType,
        title: title,
      );
    }
    try {
      final result = await _channel.invokeMethod<bool>('openFileWithSystem', {
        'filePath': filePath,
        'mimeType': mimeType ?? '',
        'title': title ?? '',
      });
      return result ?? false;
    } on PlatformException catch (e) {
      debugPrint('openFileWithSystem failed: $e');
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 调用系统原生文件分享面板（Android 使用原生 FileProvider+ClipData ACTION_SEND，鸿蒙使用 @kit.ShareKit）
  Future<bool> shareFiles(
    List<String> filePaths, {
    List<String>? mimeTypes,
    String? subject,
    String? text,
  }) async {
    if (filePaths.isEmpty) return false;
    if (PlatformFeatures.isDesktop) {
      return DesktopNativeService.instance.revealInFileManager(filePaths.first);
    }
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.shareFiles(
        filePaths,
        mimeTypes: mimeTypes,
        subject: subject,
        text: text,
      );
    }
    try {
      final result = await _channel.invokeMethod<bool>('shareFiles', {
        'paths': filePaths,
        'mimeTypes': mimeTypes ?? const <String>[],
        'subject': subject ?? '',
        'text': text ?? '',
      });
      return result ?? false;
    } on PlatformException catch (e) {
      debugPrint('shareFiles failed: $e');
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 检查已保存文件是否存在（true=存在，false=明确已删除，null=外部受限目录无法判定）
  Future<bool?> checkSavedFileExists(String filePath) async {
    if (filePath.isEmpty) return false;
    if (PlatformFeatures.isDesktop) {
      return DesktopNativeService.instance.checkSavedFileExists(filePath);
    }
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.checkSavedFileExists(filePath);
    }
    try {
      return await _channel.invokeMethod<bool?>('checkSavedFileExists', {
        'filePath': filePath,
      });
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 通过原生文件通道把外部已保存文件复制到分享缓存路径
  Future<bool> copySavedFileToCache(String filePath, String destPath) async {
    if (filePath.isEmpty || destPath.isEmpty) return false;
    if (PlatformFeatures.isDesktop) {
      return DesktopNativeService.instance.copySavedFileToCache(
        filePath,
        destPath,
      );
    }
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.copySavedFileToCache(
        filePath,
        destPath,
      );
    }
    try {
      final ok = await _channel.invokeMethod<bool>('copySavedFileToCache', {
        'filePath': filePath,
        'destPath': destPath,
      });
      return ok ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 在应用内打开原生视频/直播播放器浮层（或鸿蒙内联上方卡片槽位）
  Future<bool> openInAppVideoPlayer({
    required String url,
    required String title,
    List<Map<String, String>> streams = const [],
    String? livingroomUrl,
    String? token,
    String? ssoCookie,
    String? zhiyunCookies,
    bool isLive = false,
    bool preferWeb = false,
    bool inlineMode = false,
    Rect? inlineBounds,
    double inlineRadius = 18,
  }) async {
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.openInAppVideoPlayer(
        url: url,
        title: title,
        streams: streams,
        livingroomUrl: livingroomUrl,
        token: token,
        ssoCookie: ssoCookie,
        zhiyunCookies: zhiyunCookies,
        isLive: isLive,
        preferWeb: preferWeb,
      );
    }
    try {
      final result = await _channel.invokeMethod<bool>('openInAppVideoPlayer', {
        'url': url,
        'title': title,
        'streams': streams,
        'streamsJson': jsonEncode(streams),
        'isLive': isLive,
        'preferWeb': preferWeb,
        'inlineMode': inlineMode,
        if (inlineBounds != null) ...{
          'inlineLeft': inlineBounds.left,
          'inlineTop': inlineBounds.top,
          'inlineWidth': inlineBounds.width,
          'inlineHeight': inlineBounds.height,
          'inlineRadius': inlineRadius,
        },
        if (livingroomUrl != null && livingroomUrl.isNotEmpty)
          'livingroomUrl': livingroomUrl,
        if (token != null && token.isNotEmpty) 'token': token,
        if (ssoCookie != null && ssoCookie.isNotEmpty) 'ssoCookie': ssoCookie,
        if (zhiyunCookies != null && zhiyunCookies.isNotEmpty)
          'zhiyunCookies': zhiyunCookies,
      });
      return result ?? false;
    } on PlatformException catch (e) {
      debugPrint('openInAppVideoPlayer failed: $e');
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 更新鸿蒙内联播放器的屏幕坐标与尺寸
  Future<void> updateInAppVideoInlineBounds({
    required double left,
    required double top,
    required double width,
    required double height,
    double radius = 18,
  }) async {
    if (PlatformFeatures.usesFlutterPlugins) return;
    try {
      await _channel.invokeMethod('updateInAppVideoInlineBounds', {
        'left': left,
        'top': top,
        'width': width,
        'height': height,
        'radius': radius,
      });
    } on PlatformException {
    } on MissingPluginException {}
  }

  /// 临时挂起/恢复鸿蒙内联播放器浮层（例如打开全屏 PPT 浏览时避免遮挡）
  Future<void> setInAppVideoInlineSuspended(bool suspended) async {
    if (PlatformFeatures.usesFlutterPlugins) return;
    try {
      await _channel.invokeMethod('setInAppVideoInlineSuspended', {
        'suspended': suspended,
      });
    } on PlatformException {
    } on MissingPluginException {}
  }

  /// 关闭原生内联播放器浮层；当 [preserveIfPip] 为 true 且当前处于画中画/悬浮小窗播放时，仅脱离内嵌卡片槽位而继续播放。
  Future<void> closeInAppVideoPlayer({bool preserveIfPip = false}) async {
    if (PlatformFeatures.usesFlutterPlugins) return;
    try {
      await _channel.invokeMethod('closeInAppVideoPlayer', {
        'preserveIfPip': preserveIfPip,
      });
    } on PlatformException {
    } on MissingPluginException {}
  }

  /// Android/iOS 从内联播放器切换至横屏全屏播放器，退出后返回最新进度与线路索引
  Future<Map<String, dynamic>?> openFullscreenVideoPlayer({
    required String url,
    required String title,
    List<Map<String, String>> streams = const [],
    String? livingroomUrl,
    String? token,
    String? ssoCookie,
    String? zhiyunCookies,
    bool isLive = false,
    bool preferWeb = false,
    int initialPositionMs = 0,
    int initialStreamIndex = 0,
    int initialSpeedIndex = 1,
    bool autoPlay = true,
  }) async {
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.openFullscreenVideoPlayer(
        url: url,
        title: title,
        streams: streams,
        livingroomUrl: livingroomUrl,
        token: token,
        ssoCookie: ssoCookie,
        zhiyunCookies: zhiyunCookies,
        isLive: isLive,
        preferWeb: preferWeb,
        initialPositionMs: initialPositionMs,
        initialStreamIndex: initialStreamIndex,
        initialSpeedIndex: initialSpeedIndex,
        autoPlay: autoPlay,
      );
    }
    return null;
  }

  // ==================== Widget Routes & Native Tab ====================

  static void Function(String target)? _widgetRouteHandler;
  static void Function(int index)? _nativeTabHandler;
  static Future<bool> Function()? _backPressedHandler;
  static void Function()? _inAppVideoClosedHandler;
  static void Function(bool active)? _inAppVideoPipHandler;
  static void Function()? _sharedFilesAvailableHandler;
  static bool _routeHandlerInstalled = false;

  /// 注册小组件点击跳转回调（原生 -> Dart）。
  void installWidgetRouteHandler(void Function(String target) handler) {
    _widgetRouteHandler = handler;
    if (PlatformFeatures.usesFlutterPlugins) {
      MobileNativeService.instance.ensureWidgetHandler(handler);
    }
    _ensureIncomingHandlerInstalled();
  }

  /// 注册系统分享面板传入文件就绪通知回调（原生 -> Dart）。
  void installSharedFilesHandler(void Function() handler) {
    _sharedFilesAvailableHandler = handler;
    if (PlatformFeatures.usesFlutterPlugins) {
      MobileNativeService.instance.installSharedFilesHandler(handler);
    }
    _ensureIncomingHandlerInstalled();
  }

  /// 注册原生底栏 Tab 切换回调（原生 -> Dart）。
  void installNativeTabHandler(void Function(int index) handler) {
    _nativeTabHandler = handler;
    _ensureIncomingHandlerInstalled();
  }

  /// 注册返回手势回调（原生 -> Dart），返回 true 表示已消费（如关闭弹窗/回到上一级），false 表示在顶层允许退出应用。
  void installBackPressedHandler(Future<bool> Function() handler) {
    _backPressedHandler = handler;
    _ensureIncomingHandlerInstalled();
  }

  /// 注册原生内联播放器关闭回调（原生 -> Dart）。
  void installInAppVideoClosedHandler(void Function()? handler) {
    _inAppVideoClosedHandler = handler;
    _ensureIncomingHandlerInstalled();
  }

  /// 注册原生系统画中画状态回调（原生 -> Dart）。
  void installInAppVideoPipHandler(void Function(bool active)? handler) {
    _inAppVideoPipHandler = handler;
    _ensureIncomingHandlerInstalled();
  }

  /// 从系统画中画回到应用内原位置。
  Future<void> restoreInAppVideoFromPip() async {
    if (PlatformFeatures.usesFlutterPlugins) return;
    try {
      await _channel.invokeMethod('restoreInAppVideoFromPip');
    } on PlatformException {
      // ignore
    } on MissingPluginException {
      // ignore
    }
  }

  static void _ensureIncomingHandlerInstalled() {
    if (_routeHandlerInstalled) return;
    _routeHandlerInstalled = true;
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'onWidgetRoute':
          final args = call.arguments;
          if (args is Map && args['target'] is String) {
            _widgetRouteHandler?.call(args['target'] as String);
          }
          return null;
        case 'onNativeTabChanged':
          final args = call.arguments;
          if (args is Map && args['index'] is int) {
            _nativeTabHandler?.call(args['index'] as int);
          }
          return null;
        case 'onBackPressed':
          if (_backPressedHandler != null) {
            return await _backPressedHandler!();
          }
          return false;
        case 'onInAppVideoClosed':
          _inAppVideoClosedHandler?.call();
          return null;
        case 'onInAppVideoPipChanged':
          final pipArgs = call.arguments;
          if (pipArgs is Map) {
            _inAppVideoPipHandler?.call(pipArgs['active'] == true);
          }
          return null;
        case 'onSharedFilesAvailable':
          _sharedFilesAvailableHandler?.call();
          return null;
        default:
          throw MissingPluginException(
            'Unsupported native method: ${call.method}',
          );
      }
    });
  }

  /// 领取冷启动时由小组件传入的待处理路由。
  Future<String?> consumePendingRoute() async {
    if (PlatformFeatures.isDesktop) return null;
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.consumePendingRoute();
    }
    try {
      final route = await _channel.invokeMethod<String>('consumePendingRoute');
      if (route != null && route.isNotEmpty) {
        return route;
      }
      return null;
    } on PlatformException catch (e) {
      debugPrint('consumePendingRoute failed: $e');
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 领取冷启动或后台分享时由系统分享面板传入并已转存至沙箱的作业附件列表。
  Future<List<Map<String, dynamic>>> consumePendingSharedFiles() async {
    if (PlatformFeatures.isDesktop) return const [];
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.consumePendingSharedFiles();
    }
    try {
      final raw = await _channel.invokeMethod<List<dynamic>>(
        'consumePendingSharedFiles',
      );
      if (raw == null || raw.isEmpty) return const [];
      final out = <Map<String, dynamic>>[];
      for (final item in raw) {
        if (item is Map) {
          final name = item['name']?.toString() ?? '';
          final path = item['path']?.toString() ?? '';
          final size = (item['size'] as num?)?.toInt() ?? 0;
          if (name.isNotEmpty && path.isNotEmpty && size > 0) {
            out.add({'name': name, 'size': size, 'path': path});
          }
        }
      }
      return out;
    } on PlatformException catch (e) {
      debugPrint('consumePendingSharedFiles failed: $e');
      return const [];
    } on MissingPluginException {
      return const [];
    }
  }

  /// 获取或生成由系统安全密钥库（Android Keystore / iOS Keychain / OHOS HUKS）保护的 32 字节 Base64 主密钥。
  /// 桌面端返回 null，由 Dart 侧保持既有本机派生加密方案以兼容存量数据。
  Future<String?> getOrCreateVaultKey() async {
    if (PlatformFeatures.isDesktop) return null;
    if (PlatformFeatures.usesFlutterPlugins) {
      return MobileNativeService.instance.getOrCreateVaultKey();
    }
    try {
      final key = await _channel.invokeMethod<String>('getOrCreateVaultKey');
      if (key != null && key.trim().isNotEmpty) {
        return key.trim();
      }
      return null;
    } on PlatformException catch (e) {
      debugPrint('OhosNativeService getOrCreateVaultKey failed: $e');
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 请求原生端退出应用（关闭 Ability 并退回桌面）。
  Future<void> exitApp() async {
    if (PlatformFeatures.isDesktop) {
      await DesktopNativeService.instance.exitApp();
      return;
    }
    try {
      await _channel.invokeMethod('exitApp');
    } on PlatformException catch (e) {
      debugPrint('exitApp failed: $e');
    } on MissingPluginException {
      // ignore
    }
  }
}
