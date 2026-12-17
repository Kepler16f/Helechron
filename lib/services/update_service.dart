import 'dart:convert';
import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show LinearProgressIndicator;
import 'package:get/get.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:celechron/database/database_helper.dart';
import 'package:celechron/design/components/ael_components.dart';
import 'package:celechron/design/theme/ael_theme.dart';
import 'package:celechron/design/tokens/ael_tokens.dart';
import 'package:celechron/services/desktop_native_service.dart';
import 'package:celechron/services/mobile_native_service.dart';
import 'package:celechron/utils/platform_features.dart';
import 'package:celechron/worker/fuse.dart';

/// 远程 Release 信息模型
class ReleaseInfo {
  final String tagName;
  final String cleanVersion;
  final int buildNumber;
  final String title;
  final String body;
  final String htmlUrl;
  final String? apkDownloadUrl;
  final String? ipaDownloadUrl;
  final String? hapDownloadUrl;
  final String? desktopDownloadUrl;
  final String? desktopAssetName;
  final int? desktopAssetSize;
  final int? apkSize;
  final String? publishedAt;
  final bool isPrerelease;
  final bool hasUpdate;

  ReleaseInfo({
    required this.tagName,
    required this.cleanVersion,
    required this.buildNumber,
    required this.title,
    required this.body,
    required this.htmlUrl,
    this.apkDownloadUrl,
    this.ipaDownloadUrl,
    this.hapDownloadUrl,
    this.desktopDownloadUrl,
    this.desktopAssetName,
    this.desktopAssetSize,
    this.apkSize,
    this.publishedAt,
    this.isPrerelease = false,
    required this.hasUpdate,
  });
}

class UpdateService {
  UpdateService._();
  static final UpdateService instance = UpdateService._();

  final HttpClient _httpClient = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10);

  static const String _kAutoCheckUpdateKey = 'option_auto_check_update';

  bool get autoCheckUpdate {
    try {
      final db = Get.find<DatabaseHelper>(tag: 'db');
      final val = db.optionsBox.get(_kAutoCheckUpdateKey);
      if (val is bool) return val;
      return true; // 默认开启
    } catch (_) {
      return true;
    }
  }

  set autoCheckUpdate(bool val) {
    try {
      final db = Get.find<DatabaseHelper>(tag: 'db');
      db.optionsBox.put(_kAutoCheckUpdateKey, val);
    } catch (_) {}
  }

  /// 检查 GitHub 最新 Release
  Future<ReleaseInfo?> checkUpdate({bool force = false}) async {
    try {
      final fuse = Fuse();
      const apiUrl =
          'https://api.github.com/repos/Kepler16f/Helechron/releases/latest';

      final request = await _httpClient.getUrl(Uri.parse(apiUrl));
      request.headers.set(HttpHeaders.userAgentHeader, 'Helechron');
      request.headers.set(
        HttpHeaders.acceptHeader,
        'application/vnd.github+json',
      );

      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      if (response.statusCode != HttpStatus.ok) {
        return null;
      }

      final text = await response.transform(utf8.decoder).join();
      final data = jsonDecode(text) as Map<String, dynamic>;
      if (data['draft'] == true) return null;

      final tagName = data['tag_name']?.toString() ?? '';
      final title = data['name']?.toString() ?? tagName;
      final body = data['body']?.toString() ?? '暂无更新日志说明';
      final htmlUrl =
          data['html_url']?.toString() ??
          'https://github.com/Kepler16f/Helechron/releases';
      final publishedAt = data['published_at']?.toString();
      final isPrerelease = data['prerelease'] == true;

      // 解析版本与构建号，例如 v0.1.8+102 或 0.1.8_dev2
      final tagMatch = RegExp(
        r'^v?(\d+)\.(\d+)\.(\d+)(?:[+_](?:dev)?(\d+))?',
      ).firstMatch(tagName);
      List<int> remoteVer = [0, 0, 0];
      int remoteBuild = 0;
      if (tagMatch != null) {
        remoteVer = [
          int.tryParse(tagMatch.group(1) ?? '0') ?? 0,
          int.tryParse(tagMatch.group(2) ?? '0') ?? 0,
          int.tryParse(tagMatch.group(3) ?? '0') ?? 0,
        ];
        remoteBuild = int.tryParse(tagMatch.group(4) ?? '0') ?? 0;
      }

      // 解析资源下载链接
      String? apkUrl;
      String? ipaUrl;
      String? hapUrl;
      int? apkSize;
      String? desktopUrl;
      String? desktopName;
      int? desktopSize;

      final isArm64 = _isCurrentCpuArm64();
      final assets = data['assets'] as List? ?? [];
      for (final a in assets) {
        if (a is Map) {
          final rawName = a['name']?.toString() ?? '';
          final name = rawName.toLowerCase();
          final downloadUrl = a['browser_download_url']?.toString();
          final size = a['size'] as int?;
          if (name.endsWith('.apk')) {
            apkUrl = downloadUrl;
            apkSize = size;
          } else if (name.endsWith('.ipa')) {
            ipaUrl = downloadUrl;
          } else if (name.endsWith('.hap')) {
            hapUrl = downloadUrl;
          } else if (PlatformFeatures.isWindows &&
              _matchesWindowsAsset(name, isArm64: isArm64)) {
            if (desktopUrl == null || name.endsWith('.exe')) {
              desktopUrl = downloadUrl;
              desktopName = rawName;
              desktopSize = size;
            }
          } else if (PlatformFeatures.isMacOS && name.endsWith('.dmg')) {
            desktopUrl = downloadUrl;
            desktopName = rawName;
            desktopSize = size;
          } else if (PlatformFeatures.isLinux &&
              _matchesLinuxAsset(name, isArm64: isArm64)) {
            if (desktopUrl == null || name.endsWith('.appimage')) {
              desktopUrl = downloadUrl;
              desktopName = rawName;
              desktopSize = size;
            }
          }
        }
      }

      final hasUpdate = _isRemoteNewer(
        localVersion: fuse.version,
        localBuild: fuse.build,
        remoteVersion: remoteVer,
        remoteBuild: remoteBuild,
        currentDisplayVersion: fuse.displayVersion,
        remoteTag: tagName,
      );

      final cleanVer = tagName.replaceFirst(RegExp(r'^v'), '');

      return ReleaseInfo(
        tagName: tagName,
        cleanVersion: cleanVer,
        buildNumber: remoteBuild,
        title: title,
        body: body,
        htmlUrl: htmlUrl,
        apkDownloadUrl: apkUrl,
        ipaDownloadUrl: ipaUrl,
        hapDownloadUrl: hapUrl,
        desktopDownloadUrl: desktopUrl,
        desktopAssetName: desktopName,
        desktopAssetSize: desktopSize,
        apkSize: apkSize,
        publishedAt: publishedAt,
        isPrerelease: isPrerelease,
        hasUpdate: hasUpdate,
      );
    } catch (e) {
      debugPrint('UpdateService checkUpdate failed: $e');
      return null;
    }
  }

  bool _isRemoteNewer({
    required List<int> localVersion,
    required int localBuild,
    required List<int> remoteVersion,
    required int remoteBuild,
    required String currentDisplayVersion,
    required String remoteTag,
  }) {
    // 优先主次修订版本号比较
    for (var i = 0; i < 3; i++) {
      if (remoteVersion[i] > localVersion[i]) return true;
      if (remoteVersion[i] < localVersion[i]) return false;
    }
    // 主版本相同，比较 build 号
    if (remoteBuild > localBuild) return true;
    if (remoteBuild < localBuild) return false;

    // 若版本相同但 tag 包含 dev 且不相等
    final cleanTag = remoteTag.replaceFirst(RegExp(r'^v'), '').trim();
    if (cleanTag != currentDisplayVersion.trim() && cleanTag.isNotEmpty) {
      return true;
    }
    return false;
  }

  static bool _isCurrentCpuArm64() {
    final ver = Platform.version.toLowerCase();
    final envArch =
        (Platform.environment['PROCESSOR_ARCHITECTURE'] ?? '').toLowerCase();
    return ver.contains('arm64') ||
        ver.contains('aarch64') ||
        envArch.contains('arm64');
  }

  static bool _matchesWindowsAsset(String lowerName, {required bool isArm64}) {
    if (!lowerName.contains('windows') && !lowerName.contains('win')) {
      return false;
    }
    if (!lowerName.endsWith('.exe') && !lowerName.endsWith('.zip')) {
      return false;
    }
    final assetIsArm = lowerName.contains('arm64') || lowerName.contains('woa');
    return isArm64 ? assetIsArm : !assetIsArm;
  }

  static bool _matchesLinuxAsset(String lowerName, {required bool isArm64}) {
    if (!lowerName.contains('linux')) return false;
    if (!lowerName.endsWith('.appimage') && !lowerName.endsWith('.tar.gz')) {
      return false;
    }
    final assetIsArm =
        lowerName.contains('arm64') || lowerName.contains('aarch64');
    return isArm64 ? assetIsArm : !assetIsArm;
  }

  /// 下载更新安装包至临时缓存目录
  Future<File?> downloadPackage(
    String url, {
    required String fileName,
    void Function(int received, int total)? onProgress,
  }) async {
    try {
      final tempDir = await getTemporaryDirectory();
      final outFile = File(
        '${tempDir.path}${Platform.pathSeparator}$fileName',
      );
      if (await outFile.exists()) {
        await outFile.delete();
      }

      final request = await _httpClient.getUrl(Uri.parse(url));
      request.headers.set(HttpHeaders.userAgentHeader, 'Helechron');
      final response = await request.close();

      if (response.statusCode != HttpStatus.ok) {
        return null;
      }

      final total = response.contentLength;
      var received = 0;

      final sink = outFile.openWrite();
      await response.listen((chunk) {
        sink.add(chunk);
        received += chunk.length;
        if (onProgress != null && total > 0) {
          onProgress(received, total);
        }
      }).asFuture();

      await sink.flush();
      await sink.close();

      return outFile;
    } catch (e) {
      debugPrint('下载更新包失败: $e');
      return null;
    }
  }

  /// 下载 APK 文件至应用临时缓存区
  Future<File?> downloadApk(
    String url, {
    void Function(int received, int total)? onProgress,
  }) => downloadPackage(
    url,
    fileName: 'Helechron_update.apk',
    onProgress: onProgress,
  );

  /// 调用 Android 系统包安装器执行 APK 安装
  Future<bool> installApk(String filePath) async {
    return await MobileNativeService.instance.installApk(filePath);
  }

  /// 检查更新交互流程（弹窗提示并引导更新）
  Future<void> performCheckUpdateFlow(
    BuildContext context, {
    bool showLoading = true,
    bool silentIfNoUpdate = false,
  }) async {
    if (showLoading) {
      final colors = AelTheme.colorsOf(context);
      showAelDialog<void>(
        context: context,
        barrierDismissible: false,
        title: '检查更新',
        content: Padding(
          padding: const EdgeInsets.only(top: AelSpacing.sm),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const CupertinoActivityIndicator(),
              const SizedBox(width: AelSpacing.md),
              Text(
                '正在获取最新版本信息...',
                style: TextStyle(color: colors.textPrimary),
              ),
            ],
          ),
        ),
      );
    }

    final release = await checkUpdate(force: true);

    if (showLoading && context.mounted) {
      Navigator.of(context, rootNavigator: true).pop();
    }

    if (!context.mounted) return;

    if (release == null) {
      if (!silentIfNoUpdate) {
        showAelAlertDialog(
          context: context,
          title: '检查更新',
          message: '检查更新失败，请确保网络通畅后重试。',
        );
      }
      return;
    }

    if (!release.hasUpdate) {
      if (!silentIfNoUpdate) {
        showAelAlertDialog(
          context: context,
          title: '检查更新',
          message: '当前已是最新版本 (${Fuse().displayVersion})',
        );
      }
      return;
    }

    // 发现新版本：弹窗展示版本号、更新日志及更新操作
    _showUpdateDialog(context, release);
  }

  void _showUpdateDialog(BuildContext context, ReleaseInfo release) {
    showAelDialog<void>(
      context: context,
      barrierDismissible: false,
      title: '发现新版本 ${release.cleanVersion}',
      message: '当前版本：${Fuse().displayVersion}',
      content: Builder(
        builder: (dialogCtx) {
          final colors = AelTheme.colorsOf(dialogCtx);
          return Container(
            constraints: const BoxConstraints(maxHeight: 200),
            padding: const EdgeInsets.all(AelSpacing.md),
            decoration: ShapeDecoration(
              color: colors.tonalTileBg,
              shape: AelShapes.squircle(AelRadius.tile),
            ),
            child: SingleChildScrollView(
              child: Text(
                release.body.trim().isEmpty ? '性能优化与问题修复' : release.body.trim(),
                style: TextStyle(
                  fontSize: 13.5,
                  height: 1.45,
                  color: colors.textPrimary,
                ),
              ),
            ),
          );
        },
      ),
      actions: [
        const AelDialogAction<void>(
          label: '稍后',
          variant: AelButtonVariant.tonal,
        ),
        if (Platform.isAndroid && release.apkDownloadUrl != null)
          AelDialogAction<void>(
            label: '立即更新',
            variant: AelButtonVariant.primary,
            onPressed: () => _startDownloadAndInstall(context, release),
          )
        else if (PlatformFeatures.isDesktop &&
            release.desktopDownloadUrl != null)
          AelDialogAction<void>(
            label: '下载更新',
            variant: AelButtonVariant.primary,
            onPressed: () => _startDesktopDownloadAndOpen(context, release),
          )
        else
          AelDialogAction<void>(
            label: '前往下载',
            variant: AelButtonVariant.primary,
            onPressed: () => launchUrl(
              Uri.parse(release.htmlUrl),
              mode: LaunchMode.externalApplication,
            ),
          ),
      ],
    );
  }

  void _startDownloadAndInstall(BuildContext context, ReleaseInfo release) {
    final apkUrl = release.apkDownloadUrl;
    if (apkUrl == null) return;

    final receivedBytes = 0.obs;
    final totalBytes = (release.apkSize ?? 0).obs;
    final isDone = false.obs;

    showAelDialog<void>(
      context: context,
      barrierDismissible: false,
      title: '下载更新包',
      content: Obx(() {
        final rec = receivedBytes.value;
        final tot = totalBytes.value;
        final progress = tot > 0 ? (rec / tot).clamp(0.0, 1.0) : 0.0;
        final recMb = (rec / (1024 * 1024)).toStringAsFixed(1);
        final totMb = tot > 0 ? (tot / (1024 * 1024)).toStringAsFixed(1) : '未知';

        return Builder(
          builder: (progCtx) {
            final colors = AelTheme.colorsOf(progCtx);
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  isDone.value ? '下载完成' : '正在下载更新包...',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: colors.textPrimary,
                  ),
                ),
                const SizedBox(height: AelSpacing.md),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: LinearProgressIndicator(
                    value: tot > 0 ? progress : null,
                    backgroundColor: colors.tonalTileBg,
                    valueColor: AlwaysStoppedAnimation<Color>(colors.primary),
                  ),
                ),
                const SizedBox(height: AelSpacing.md),
                Text(
                  tot > 0
                      ? '$recMb MB / $totMb MB (${(progress * 100).toStringAsFixed(0)}%)'
                      : '$recMb MB',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12.5, color: colors.textSecondary),
                ),
                if (isDone.value) ...[
                  const SizedBox(height: AelSpacing.sm),
                  Text(
                    '正在启动系统安装程序，请按提示完成安装...',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: colors.textSecondary,
                    ),
                  ),
                ],
              ],
            );
          },
        );
      }),
      actions: [
        const AelDialogAction<void>(
          label: '取消',
          variant: AelButtonVariant.tonal,
        ),
      ],
    );

    downloadApk(
      apkUrl,
      onProgress: (received, total) {
        receivedBytes.value = received;
        totalBytes.value = total;
      },
    ).then((apkFile) async {
      isDone.value = true;
      if (context.mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
      if (apkFile != null && await apkFile.exists()) {
        final ok = await installApk(apkFile.path);
        if (!ok && context.mounted) {
          // 若直接安装调起失败，提示手动打开或通过系统打开方式安装
          showAelDialog<void>(
            context: context,
            title: '安装提示',
            message:
                '更新包已下载至：\n${apkFile.path}\n如果未自动弹出安装界面，请在文件管理器中点击该安装包进行安装。',
            actions: [
              AelDialogAction<void>(
                label: '选择打开方式',
                variant: AelButtonVariant.tonal,
                onPressed: () {
                  MobileNativeService.instance.openFileWithSystem(
                    apkFile.path,
                    mimeType: 'application/vnd.android.package-archive',
                    title: '安装更新',
                  );
                },
              ),
              const AelDialogAction<void>(
                label: '确定',
                variant: AelButtonVariant.primary,
              ),
            ],
          );
        }
      } else if (context.mounted) {
        showAelDialog<void>(
          context: context,
          title: '下载失败',
          message: '下载更新包时遇到问题，您可选择前往 GitHub 页面手动下载。',
          actions: [
            const AelDialogAction<void>(
              label: '取消',
              variant: AelButtonVariant.tonal,
            ),
            AelDialogAction<void>(
              label: '前往 GitHub',
              variant: AelButtonVariant.primary,
              onPressed: () => launchUrl(
                Uri.parse(release.htmlUrl),
                mode: LaunchMode.externalApplication,
              ),
            ),
          ],
        );
      }
    });
  }

  void _startDesktopDownloadAndOpen(BuildContext context, ReleaseInfo release) {
    final url = release.desktopDownloadUrl;
    if (url == null) return;
    final fileName =
        release.desktopAssetName ?? 'Helechron_${release.cleanVersion}_setup.exe';
    final receivedBytes = 0.obs;
    final totalBytes = (release.desktopAssetSize ?? 0).obs;

    showAelDialog<void>(
      context: context,
      barrierDismissible: false,
      title: '下载桌面更新包',
      content: Obx(() {
        final rec = receivedBytes.value;
        final tot = totalBytes.value;
        final progress = tot > 0 ? (rec / tot).clamp(0.0, 1.0) : 0.0;
        final recMb = (rec / (1024 * 1024)).toStringAsFixed(1);
        final totMb = tot > 0 ? (tot / (1024 * 1024)).toStringAsFixed(1) : '未知';
        return Builder(
          builder: (progCtx) {
            final colors = AelTheme.colorsOf(progCtx);
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  fileName,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: colors.textSecondary),
                ),
                const SizedBox(height: AelSpacing.md),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: LinearProgressIndicator(
                    value: tot > 0 ? progress : null,
                    backgroundColor: colors.tonalTileBg,
                    valueColor: AlwaysStoppedAnimation<Color>(colors.primary),
                  ),
                ),
                const SizedBox(height: AelSpacing.md),
                Text(
                  tot > 0
                      ? '$recMb MB / $totMb MB (${(progress * 100).toStringAsFixed(0)}%)'
                      : '$recMb MB',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12.5, color: colors.textSecondary),
                ),
              ],
            );
          },
        );
      }),
      actions: const [
        AelDialogAction<void>(label: '后台下载', variant: AelButtonVariant.tonal),
      ],
    );

    downloadPackage(
      url,
      fileName: fileName,
      onProgress: (r, t) {
        receivedBytes.value = r;
        totalBytes.value = t;
      },
    ).then((pkgFile) async {
      if (context.mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
      if (pkgFile != null && await pkgFile.exists()) {
        if (fileName.toLowerCase().endsWith('.exe') ||
            fileName.toLowerCase().endsWith('.dmg')) {
          await DesktopNativeService.instance.openFileWithSystem(pkgFile.path);
        } else {
          await DesktopNativeService.instance.revealInFileManager(pkgFile.path);
        }
      } else if (context.mounted) {
        showAelDialog<void>(
          context: context,
          title: '下载失败',
          message: '下载桌面更新包失败，可前往 GitHub 页面手动下载。',
          actions: [
            const AelDialogAction<void>(
              label: '取消',
              variant: AelButtonVariant.tonal,
            ),
            AelDialogAction<void>(
              label: '前往 GitHub',
              variant: AelButtonVariant.primary,
              onPressed: () => launchUrl(
                Uri.parse(release.htmlUrl),
                mode: LaunchMode.externalApplication,
              ),
            ),
          ],
        );
      }
    });
  }
}
