import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:local_notifier/local_notifier.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:celechron/services/desktop_window_service.dart';
import 'package:celechron/services/mobile_native_service.dart'
    show AelNotificationChannel;
import 'package:celechron/utils/platform_features.dart';

/// Windows / macOS / Linux 桌面端原生能力服务。
///
/// 负责桌面通知、文件/目录选择、系统默认程序打开文件、在文件管理器中定位文件，
/// 以及单窗口优雅退出。
class DesktopNativeService {
  DesktopNativeService._();
  static final DesktopNativeService instance = DesktopNativeService._();

  String? lastFilePickError;
  bool _notifierInitialized = false;

  // ==================== Notifications ====================

  Future<void> _ensureNotifierInitialized() async {
    if (_notifierInitialized || !PlatformFeatures.isDesktop) return;
    try {
      await localNotifier.setup(
        appName: 'Helechron',
        shortcutPolicy: ShortcutPolicy.requireCreate,
      );
      _notifierInitialized = true;
    } catch (e) {
      debugPrint('DesktopNativeService localNotifier.setup failed: $e');
    }
  }

  Future<bool> requestNotificationPermission() async {
    await _ensureNotifierInitialized();
    return _notifierInitialized;
  }

  Future<bool> isNotificationEnabled() async {
    await _ensureNotifierInitialized();
    return _notifierInitialized;
  }

  Future<bool> showNotification({
    required int id,
    required String title,
    required String text,
    String? additionalText,
    AelNotificationChannel channel = AelNotificationChannel.general,
  }) async {
    if (!PlatformFeatures.isDesktop) return false;
    try {
      await _ensureNotifierInitialized();
      final body = (additionalText != null && additionalText.trim().isNotEmpty)
          ? '$text\n${additionalText.trim()}'
          : text;
      final notification = LocalNotification(
        identifier: 'helechron_${channel.id}_$id',
        title: title,
        body: body,
      );
      notification.onClick = () {
        DesktopWindowService.instance.showAndFocus();
      };
      await notification.show();
      return true;
    } catch (e) {
      debugPrint('DesktopNativeService showNotification failed: $e');
      return false;
    }
  }

  Future<bool> cancelNotification(int id) async => true;

  Future<bool> cancelAllNotifications() async => true;

  // ==================== File Picker & System Open ====================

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
      debugPrint('DesktopNativeService pickTextFile failed: $e');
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
      debugPrint('DesktopNativeService pickAnyFiles failed: $e');
      return [];
    }
  }

  Future<String?> pickDirectory() async {
    try {
      lastFilePickError = null;
      final dir = await FilePicker.getDirectoryPath(dialogTitle: '选择保存文件夹');
      if (dir != null && dir.trim().isNotEmpty) {
        return dir.trim();
      }
      return null;
    } catch (e) {
      lastFilePickError = '$e';
      debugPrint('DesktopNativeService pickDirectory failed: $e');
      return null;
    }
  }

  Future<String?> saveFileDialog({
    required String fileName,
    required Uint8List bytes,
    String dialogTitle = '另存为',
  }) async {
    try {
      lastFilePickError = null;
      final uri = await FilePicker.saveFile(
        dialogTitle: dialogTitle,
        fileName: fileName,
        bytes: bytes,
      );
      if (uri == null) return null;
      final path = uri.isScheme('file') ? uri.toFilePath() : uri.toString();
      if (path.trim().isNotEmpty) {
        return path.trim();
      }
      return null;
    } catch (e) {
      lastFilePickError = '$e';
      debugPrint('DesktopNativeService saveFileDialog failed: $e');
      return null;
    }
  }

  Future<String?> copyFileToDirectory(
    String sourcePath,
    String targetDir,
    String fileName, {
    String? mimeType,
  }) async {
    try {
      final src = File(sourcePath);
      if (!await src.exists()) return null;
      final dir = Directory(targetDir);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final destPath = '${dir.path}${Platform.pathSeparator}$fileName';
      if (src.absolute.path != File(destPath).absolute.path) {
        await src.copy(destPath);
      }
      return destPath;
    } catch (e) {
      lastFilePickError = '$e';
      debugPrint('DesktopNativeService copyFileToDirectory failed: $e');
      return null;
    }
  }

  Future<bool?> checkSavedFileExists(String filePath) async {
    if (filePath.isEmpty) return false;
    try {
      final f = File(filePath);
      return await f.exists() && await f.length() > 0;
    } catch (_) {
      return null;
    }
  }

  Future<bool> copySavedFileToCache(String filePath, String destPath) async {
    if (filePath.isEmpty || destPath.isEmpty) return false;
    try {
      final src = File(filePath);
      if (!await src.exists()) return false;
      await src.copy(destPath);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 使用系统默认程序打开本地文件。
  Future<bool> openFileWithSystem(
    String filePath, {
    String? mimeType,
    String? title,
  }) async {
    if (filePath.isEmpty) return false;
    try {
      final normalized = File(filePath).absolute.path;
      if (Platform.isWindows) {
        await Process.start(
          'cmd',
          ['/c', 'start', '', normalized],
          runInShell: false,
          mode: ProcessStartMode.detached,
        );
        return true;
      }
      if (Platform.isMacOS) {
        final res = await Process.run('open', [normalized]);
        return res.exitCode == 0;
      }
      if (Platform.isLinux) {
        final res = await Process.run('xdg-open', [normalized]);
        return res.exitCode == 0;
      }
      return await launchUrl(Uri.file(normalized));
    } catch (e) {
      debugPrint('DesktopNativeService openFileWithSystem failed: $e');
      return false;
    }
  }

  /// 在系统文件管理器（资源管理器 / Finder / Linux 文件管理器）中定位并选中指定文件。
  Future<bool> revealInFileManager(String filePath) async {
    if (filePath.isEmpty) return false;
    try {
      final entity = File(filePath);
      final normalized = entity.absolute.path;
      if (Platform.isWindows) {
        final exists = await entity.exists();
        final args = exists
            ? ['/select,$normalized']
            : [entity.parent.absolute.path];
        await Process.start(
          'explorer.exe',
          args,
          mode: ProcessStartMode.detached,
        );
        return true;
      }
      if (Platform.isMacOS) {
        final exists = await entity.exists();
        final args = exists
            ? ['-R', normalized]
            : [entity.parent.absolute.path];
        final res = await Process.run('open', args);
        return res.exitCode == 0;
      }
      if (Platform.isLinux) {
        final dirPath = await Directory(normalized).exists()
            ? normalized
            : entity.parent.absolute.path;
        final res = await Process.run('xdg-open', [dirPath]);
        return res.exitCode == 0;
      }
      return false;
    } catch (e) {
      debugPrint('DesktopNativeService revealInFileManager failed: $e');
      return false;
    }
  }

  Future<void> exitApp() async {
    await DesktopWindowService.instance.exitApplication();
  }
}
