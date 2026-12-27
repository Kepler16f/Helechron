import 'dart:io';

import 'package:device_calendar/device_calendar.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/timezone.dart' as tz;

/// 本地通知渠道分类，用于 Android 端区分成绩出分、作业截止与考前提醒。
enum AelNotificationChannel {
  general('aelechron_default', '综合提醒'),
  grade('helechron_grade', '成绩出分提醒'),
  ddl('helechron_ddl', '作业与任务截止提醒'),
  exam('helechron_exam', '考前提醒');

  const AelNotificationChannel(this.id, this.label);

  final String id;
  final String label;
}

/// Android / iOS 上的原生能力实现（基于 Flutter 插件）。
///
/// 接口形态与 [OhosNativeService] 中对应方法保持一致，
/// 由 OhosNativeService 在非鸿蒙平台自动转发到这里。
class MobileNativeService {
  MobileNativeService._();
  static final MobileNativeService instance = MobileNativeService._();

  static const String calendarName = 'Helechron课表';

  String? lastCalendarError;
  String? lastFilePickError;

  // ==================== Calendar ====================

  final DeviceCalendarPlugin _calendar = DeviceCalendarPlugin();

  Future<bool> checkCalendarPermission() async {
    try {
      final r = await _calendar.hasPermissions();
      return r.isSuccess && (r.data ?? false);
    } catch (e) {
      debugPrint('checkCalendarPermission failed: $e');
      return false;
    }
  }

  Future<bool> requestCalendarPermission() async {
    try {
      final r = await _calendar.requestPermissions();
      return r.isSuccess && (r.data ?? false);
    } catch (e) {
      debugPrint('requestCalendarPermission failed: $e');
      return false;
    }
  }

  Future<Calendar?> _findCalendar() async {
    final r = await _calendar.retrieveCalendars();
    if (!r.isSuccess) return null;
    for (final c in r.data ?? const <Calendar>[]) {
      if (c.name == calendarName || c.name == 'Aelechron课表') return c;
    }
    return null;
  }

  Future<String?> _getOrCreateCalendarId() async {
    final existing = await _findCalendar();
    if (existing?.id != null) return existing!.id;
    final created = await _calendar.createCalendar(
      calendarName,
      localAccountName: 'Helechron',
    );
    if (created.isSuccess && created.data != null) return created.data;
    // 创建失败时回退到任意可写日历
    final all = await _calendar.retrieveCalendars();
    for (final c in all.data ?? const <Calendar>[]) {
      if (c.isReadOnly == false && c.id != null) return c.id;
    }
    lastCalendarError = created.errors.map((e) => e.errorMessage).join('; ');
    return null;
  }

  Future<int> syncCalendarEvents(
    List<Map<String, dynamic>> events, {
    int reminderMinutes = 15,
    bool useAlarm = false,
  }) async {
    try {
      lastCalendarError = null;
      if (!await checkCalendarPermission() &&
          !await requestCalendarPermission()) {
        lastCalendarError = '未授予日历权限';
        return 0;
      }
      // 先清掉旧的，避免重复
      await clearCalendarEvents();
      final calendarId = await _getOrCreateCalendarId();
      if (calendarId == null) {
        lastCalendarError ??= '无法创建或找到可写日历';
        return 0;
      }
      var added = 0;
      for (final e in events) {
        final start = tz.TZDateTime.fromMillisecondsSinceEpoch(
          tz.UTC,
          (e['startTime'] as num).toInt(),
        );
        final end = tz.TZDateTime.fromMillisecondsSinceEpoch(
          tz.UTC,
          (e['endTime'] as num).toInt(),
        );
        final event = Event(
          calendarId,
          title: e['summary']?.toString(),
          description: e['description']?.toString(),
          location: e['location']?.toString(),
          start: start,
          end: end,
          reminders: [Reminder(minutes: reminderMinutes)],
        );
        final r = await _calendar.createOrUpdateEvent(event);
        if (r?.isSuccess ?? false) {
          added++;
        } else {
          lastCalendarError ??=
              r?.errors.map((x) => x.errorMessage).join('; ') ?? '写入失败';
        }
      }
      return added;
    } catch (e) {
      lastCalendarError = '$e';
      debugPrint('syncCalendarEvents failed: $e');
      return 0;
    }
  }

  static final RegExp _helechronEventPrefix = RegExp(
    r'^\[(20\d{2}-20\d{2}[^\]]*|任务|作业|DDL|日程|课程|考试)\]',
  );

  bool _isHelechronEvent(Event e) {
    final title = e.title ?? '';
    return _helechronEventPrefix.hasMatch(title);
  }

  Future<int> clearCalendarEvents() async {
    try {
      var count = 0;
      while (true) {
        final c = await _findCalendar();
        if (c?.id == null) break;
        final r = await _calendar.deleteCalendar(c!.id!);
        if (!(r.isSuccess && (r.data ?? false))) break;
        count++;
      }
      // 部分 Android 机型禁止创建独立日历而回退写入默认可写日历，需按前缀清理残留日程
      final all = await _calendar.retrieveCalendars();
      final start = DateTime.now().subtract(const Duration(days: 60));
      final end = DateTime.now().add(const Duration(days: 240));
      for (final c in all.data ?? const <Calendar>[]) {
        if (c.isReadOnly != false || c.id == null) continue;
        final eventsRes = await _calendar.retrieveEvents(
          c.id,
          RetrieveEventsParams(startDate: start, endDate: end),
        );
        for (final e in eventsRes.data ?? const <Event>[]) {
          if (_isHelechronEvent(e) && e.eventId != null) {
            final del = await _calendar.deleteEvent(c.id, e.eventId);
            if (del.isSuccess && (del.data ?? false)) {
              count++;
            }
          }
        }
      }
      return count;
    } catch (e) {
      debugPrint('clearCalendarEvents failed: $e');
      return 0;
    }
  }

  Future<bool> hasSyncedCalendar() async {
    try {
      if ((await _findCalendar()) != null) return true;
      if (!await checkCalendarPermission()) return false;
      final all = await _calendar.retrieveCalendars();
      final start = DateTime.now().subtract(const Duration(days: 30));
      final end = DateTime.now().add(const Duration(days: 180));
      for (final c in all.data ?? const <Calendar>[]) {
        if (c.isReadOnly != false || c.id == null) continue;
        final eventsRes = await _calendar.retrieveEvents(
          c.id,
          RetrieveEventsParams(startDate: start, endDate: end),
        );
        if ((eventsRes.data ?? const <Event>[]).any(_isHelechronEvent)) {
          return true;
        }
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<String> calendarDiagnostics() async {
    try {
      final r = await _calendar.retrieveCalendars();
      final list = r.data ?? const <Calendar>[];
      final mine = list.where((c) => c.name == calendarName).length;
      return '日历总数=${list.length}，Helechron 日历=$mine';
    } catch (e) {
      return 'diagnostics failed: $e';
    }
  }

  Future<String> calendarSelfTest() async {
    final perm = await checkCalendarPermission();
    return 'permission=$perm, ${await calendarDiagnostics()}';
  }

  // ==================== Notifications ====================

  final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();
  bool _notificationsInitialized = false;

  Future<void> _ensureNotificationsInitialized() async {
    if (_notificationsInitialized) return;
    await _notifications.initialize(
      const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        iOS: DarwinInitializationSettings(
          requestAlertPermission: false,
          requestBadgePermission: false,
          requestSoundPermission: false,
        ),
      ),
    );
    _notificationsInitialized = true;
  }

  Future<bool> requestNotificationPermission() async {
    try {
      await _ensureNotificationsInitialized();
      if (Platform.isAndroid) {
        final impl = _notifications
            .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin
            >();
        return await impl?.requestNotificationsPermission() ?? false;
      }
      final impl = _notifications
          .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin
          >();
      return await impl?.requestPermissions(
            alert: true,
            badge: true,
            sound: true,
          ) ??
          false;
    } catch (e) {
      debugPrint('requestNotificationPermission failed: $e');
      return false;
    }
  }

  Future<bool> isNotificationEnabled() async {
    try {
      await _ensureNotificationsInitialized();
      if (Platform.isAndroid) {
        final impl = _notifications
            .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin
            >();
        return await impl?.areNotificationsEnabled() ?? false;
      }
      final impl = _notifications
          .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin
          >();
      final p = await impl?.checkPermissions();
      return p?.isEnabled ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> showNotification({
    required int id,
    required String title,
    required String text,
    String? additionalText,
    AelNotificationChannel channel = AelNotificationChannel.general,
  }) async {
    try {
      await _ensureNotificationsInitialized();
      final body = (additionalText != null && additionalText.trim().isNotEmpty)
          ? '$text\n${additionalText.trim()}'
          : text;
      await _notifications.show(
        id,
        title,
        body,
        NotificationDetails(
          android: AndroidNotificationDetails(
            channel.id,
            channel.label,
            importance: Importance.high,
            priority: Priority.high,
          ),
          iOS: const DarwinNotificationDetails(),
        ),
      );
      return true;
    } catch (e) {
      debugPrint('showNotification failed: $e');
      return false;
    }
  }

  Future<bool> cancelNotification(int id) async {
    try {
      await _ensureNotificationsInitialized();
      await _notifications.cancel(id);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> cancelAllNotifications() async {
    try {
      await _ensureNotificationsInitialized();
      await _notifications.cancelAll();
      return true;
    } catch (_) {
      return false;
    }
  }

  // ==================== File Picker ====================

  Future<Map<String, String>?> pickTextFile() async {
    try {
      lastFilePickError = null;
      final files = await FilePicker.pickFiles(type: FileType.any);
      if (files.isEmpty) return null;
      final f = files.first;
      final path = f.path;
      if (path == null) return null;
      final content = await File(path).readAsString();
      if (content.isEmpty) return null;
      return {'name': f.name, 'content': content};
    } catch (e) {
      lastFilePickError = '$e';
      debugPrint('pickTextFile failed: $e');
      return null;
    }
  }

  Future<List<Map<String, dynamic>>> pickAnyFiles({int maxCount = 10}) async {
    try {
      lastFilePickError = null;
      final files = await FilePicker.pickFiles(type: FileType.any);
      final list = <Map<String, dynamic>>[];
      for (final f in files.take(maxCount)) {
        final path = f.path;
        if (path == null || path.isEmpty) continue;
        final entity = File(path);
        if (!await entity.exists()) continue;
        final len = await entity.length();
        if (len <= 0) continue;
        list.add({'name': f.name, 'size': len, 'path': path});
      }
      return list;
    } catch (e) {
      lastFilePickError = '$e';
      debugPrint('pickAnyFiles failed: $e');
      return [];
    }
  }

  Future<String?> pickDirectory() async {
    lastFilePickError = null;
    try {
      final dir = await _widgetChannel.invokeMethod<String>('pickDirectory');
      if (dir != null && dir.trim().isNotEmpty) {
        return dir.trim();
      }
      return null;
    } on MissingPluginException {
      try {
        final dir = await FilePicker.getDirectoryPath();
        if (dir != null && dir.trim().isNotEmpty) {
          return dir.trim();
        }
        return null;
      } catch (e) {
        lastFilePickError = '$e';
        debugPrint('pickDirectory fallback failed: $e');
        return null;
      }
    } on PlatformException catch (e) {
      lastFilePickError = e.message ?? e.code;
      debugPrint('pickDirectory failed: $e');
      return null;
    } catch (e) {
      lastFilePickError = '$e';
      debugPrint('pickDirectory failed: $e');
      return null;
    }
  }

  /// 将已下载的临时文件写入用户通过原生选择器授权的目录（适配 Android SAF / iOS 安全作用域）
  Future<String?> copyFileToDirectory(
    String sourcePath,
    String targetDir,
    String fileName, {
    String? mimeType,
  }) async {
    try {
      final result = await _widgetChannel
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
    } on MissingPluginException {
      return null;
    } on PlatformException catch (e) {
      lastFilePickError = e.message ?? e.code;
      debugPrint('copyFileToDirectory failed: $e');
      return null;
    } catch (e) {
      lastFilePickError = '$e';
      debugPrint('copyFileToDirectory failed: $e');
      return null;
    }
  }

  Future<bool> openFileWithSystem(
    String filePath, {
    String? mimeType,
    String? title,
  }) async {
    try {
      final result = await _widgetChannel.invokeMethod<bool>(
        'openFileWithSystem',
        {
          'filePath': filePath,
          'mimeType': mimeType ?? '',
          'title': title ?? '',
        },
      );
      return result ?? false;
    } catch (e) {
      debugPrint('MobileNativeService openFileWithSystem failed: $e');
      return false;
    }
  }

  /// 调用系统原生分享面板（Android 使用 ACTION_SEND/ACTION_SEND_MULTIPLE，iOS 使用 UIActivityViewController）
  Future<bool> shareFiles(
    List<String> filePaths, {
    List<String>? mimeTypes,
    String? subject,
    String? text,
  }) async {
    if ((!Platform.isAndroid && !Platform.isIOS) || filePaths.isEmpty) {
      return false;
    }
    try {
      final result = await _widgetChannel.invokeMethod<bool>('shareFiles', {
        'paths': filePaths,
        'mimeTypes': mimeTypes ?? const <String>[],
        'subject': subject ?? '',
        'text': text ?? '',
      });
      return result ?? false;
    } on MissingPluginException {
      return false;
    } catch (e) {
      debugPrint('MobileNativeService shareFiles failed: $e');
      return false;
    }
  }

  /// 检查已保存文件是否存在（true=存在，false=明确不存在，null=外部存储受限无法直接探测）
  Future<bool?> checkSavedFileExists(String filePath) async {
    if ((!Platform.isAndroid && !Platform.isIOS) || filePath.isEmpty) {
      return null;
    }
    try {
      return await _widgetChannel.invokeMethod<bool?>('checkSavedFileExists', {
        'filePath': filePath,
      });
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 通过原生 SAF/URI/安全作用域通道把已保存文件复制到应用分享缓存路径，避免重新网络下载
  Future<bool> copySavedFileToCache(String filePath, String destPath) async {
    if ((!Platform.isAndroid && !Platform.isIOS) ||
        filePath.isEmpty ||
        destPath.isEmpty) {
      return false;
    }
    try {
      final ok = await _widgetChannel.invokeMethod<bool>(
        'copySavedFileToCache',
        {'filePath': filePath, 'destPath': destPath},
      );
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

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
  }) async {
    try {
      final result = await _widgetChannel.invokeMethod<bool>(
        'openInAppVideoPlayer',
        {
          'url': url,
          'title': title,
          'streams': streams,
          'isLive': isLive,
          'preferWeb': preferWeb,
          if (livingroomUrl != null && livingroomUrl.isNotEmpty)
            'livingroomUrl': livingroomUrl,
          if (token != null && token.isNotEmpty) 'token': token,
          if (ssoCookie != null && ssoCookie.isNotEmpty) 'ssoCookie': ssoCookie,
          if (zhiyunCookies != null && zhiyunCookies.isNotEmpty)
            'zhiyunCookies': zhiyunCookies,
        },
      );
      return result ?? false;
    } catch (e) {
      debugPrint('MobileNativeService openInAppVideoPlayer failed: $e');
      return false;
    }
  }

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
    try {
      final result = await _widgetChannel.invokeMethod<dynamic>(
        'openFullscreenVideoPlayer',
        {
          'url': url,
          'title': title,
          'streams': streams,
          'isLive': isLive,
          'preferWeb': preferWeb,
          'initialPositionMs': initialPositionMs,
          'initialStreamIndex': initialStreamIndex,
          'initialSpeedIndex': initialSpeedIndex,
          'autoPlay': autoPlay,
          if (livingroomUrl != null && livingroomUrl.isNotEmpty)
            'livingroomUrl': livingroomUrl,
          if (token != null && token.isNotEmpty) 'token': token,
          if (ssoCookie != null && ssoCookie.isNotEmpty) 'ssoCookie': ssoCookie,
          if (zhiyunCookies != null && zhiyunCookies.isNotEmpty)
            'zhiyunCookies': zhiyunCookies,
        },
      );
      if (result is Map) {
        return Map<String, dynamic>.from(result);
      }
      return null;
    } catch (e) {
      debugPrint('MobileNativeService openFullscreenVideoPlayer failed: $e');
      return null;
    }
  }

  // ==================== Desktop Widgets ====================

  static const MethodChannel _widgetChannel = MethodChannel(
    'top.celechron.celechron/widget',
  );
  bool _widgetHandlerInstalled = false;
  void Function(String target)? _widgetRouteCallback;
  void Function()? _sharedFilesAvailableCallback;

  void _ensureIncomingWidgetChannelInstalled() {
    if (_widgetHandlerInstalled) return;
    _widgetHandlerInstalled = true;
    _widgetChannel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'onWidgetRoute':
          final args = call.arguments;
          if (args is Map && args['target'] is String) {
            _widgetRouteCallback?.call(args['target'] as String);
          }
          return null;
        case 'onSharedFilesAvailable':
          _sharedFilesAvailableCallback?.call();
          return null;
      }
      return null;
    });
  }

  void ensureWidgetHandler(void Function(String target) handler) {
    _widgetRouteCallback = handler;
    _ensureIncomingWidgetChannelInstalled();
  }

  void installSharedFilesHandler(void Function() handler) {
    _sharedFilesAvailableCallback = handler;
    _ensureIncomingWidgetChannelInstalled();
  }

  Future<List<Map<String, dynamic>>> consumePendingSharedFiles() async {
    if (!Platform.isAndroid && !Platform.isIOS) return const [];
    try {
      final raw = await _widgetChannel.invokeMethod<List<dynamic>>(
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
    } on PlatformException {
      return const [];
    } on MissingPluginException {
      return const [];
    }
  }

  Future<void> updateCourseWidget({
    required String coursesJson,
    required int leadWindowMinutes,
  }) async {
    try {
      await _widgetChannel.invokeMethod('updateCourseWidget', {
        'coursesJson': coursesJson,
        'leadWindowMinutes': leadWindowMinutes,
      });
    } on PlatformException catch (e) {
      debugPrint('MobileNativeService updateCourseWidget failed: $e');
    } on MissingPluginException {}
  }

  Future<void> updatePaymentCodeWidget({
    required String code,
    String displayName = '付款码',
  }) async {
    try {
      await _widgetChannel.invokeMethod('updatePaymentCodeWidget', {
        'paymentCode': code,
        'displayName': displayName,
      });
    } on PlatformException catch (e) {
      debugPrint('MobileNativeService updatePaymentCodeWidget failed: $e');
    } on MissingPluginException {}
  }

  Future<void> setWidgetData(String key, String value) async {
    try {
      await _widgetChannel.invokeMethod('setWidgetData', {
        'key': key,
        'value': value,
      });
    } on PlatformException catch (e) {
      debugPrint('MobileNativeService setWidgetData failed: $e');
    } on MissingPluginException {}
  }

  Future<String?> consumePendingRoute() async {
    try {
      final result = await _widgetChannel.invokeMethod<String>(
        'consumePendingRoute',
      );
      return result;
    } on PlatformException catch (_) {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 获取或生成由 Android Keystore / iOS Keychain 硬件保护的 32 字节 Base64 密钥。
  Future<String?> getOrCreateVaultKey() async {
    try {
      final key = await _widgetChannel.invokeMethod<String>(
        'getOrCreateVaultKey',
      );
      if (key != null && key.trim().isNotEmpty) {
        return key.trim();
      }
      return null;
    } on PlatformException catch (e) {
      debugPrint('MobileNativeService getOrCreateVaultKey failed: $e');
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<bool> installApk(String filePath) async {
    if (!Platform.isAndroid) return false;
    try {
      final res = await _widgetChannel.invokeMethod<bool>('installApk', {
        'filePath': filePath,
      });
      return res ?? false;
    } on PlatformException catch (e) {
      debugPrint('MobileNativeService installApk failed: $e');
      return false;
    } on MissingPluginException {
      return false;
    }
  }
}
