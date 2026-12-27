import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'package:celechron/services/homework_image_cache.dart';
import 'package:celechron/services/zhiyun_service.dart';

enum StorageCacheCategory {
  homeworkStaging,
  shareStore,
  updatePackages,
  mediaAndWebCache,
}

class StorageCacheEntry {
  final StorageCacheCategory category;
  final String title;
  final String description;
  final int bytes;
  final int itemCount;

  const StorageCacheEntry({
    required this.category,
    required this.title,
    required this.description,
    required this.bytes,
    required this.itemCount,
  });
}

class StorageCacheBreakdown {
  final List<StorageCacheEntry> entries;

  const StorageCacheBreakdown(this.entries);

  int get totalBytes => entries.fold<int>(0, (sum, e) => sum + e.bytes);
  int get totalCount => entries.fold<int>(0, (sum, e) => sum + e.itemCount);
}

/// 统一管理应用可回收缓存与临时暂存目录（绝不触碰登录凭据、学业数据、任务及用户已保存到下载目录的课件原文件）。
class StorageCacheService {
  StorageCacheService._();
  static final StorageCacheService instance = StorageCacheService._();

  static const List<String> _stagingSubDirs = <String>[
    'shared_homework',
    'picked_homework',
  ];

  static final RegExp _updatePackagePattern = RegExp(
    r'^Helechron_(?:update\.apk|.+\.(?:apk|exe|zip|dmg|tar\.gz|appimage))$',
    caseSensitive: false,
  );

  static String formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    final kb = bytes / 1024;
    if (kb < 1024) return '${kb.toStringAsFixed(kb >= 100 ? 0 : 1)} KB';
    final mb = kb / 1024;
    if (mb < 1024) return '${mb.toStringAsFixed(mb >= 100 ? 0 : 1)} MB';
    final gb = mb / 1024;
    return '${gb.toStringAsFixed(2)} GB';
  }

  Future<Directory> _resolveTempDir(Directory? override) async {
    return override ?? await getTemporaryDirectory();
  }

  Future<Directory> _resolveSupportDir(Directory? override) async {
    if (override != null) return override;
    try {
      return await getApplicationSupportDirectory();
    } catch (e) {
      debugPrint('StorageCacheService supportDir fallback to tempDir: $e');
      return await getTemporaryDirectory();
    }
  }

  String _normalizePath(String path) {
    return File(path).absolute.path.replaceAll('\\', '/').toLowerCase();
  }

  bool _isInsideDirectory(String targetPath, Directory dir) {
    final normTarget = _normalizePath(targetPath);
    var normDir = _normalizePath(dir.path);
    if (!normDir.endsWith('/')) normDir = '$normDir/';
    return normTarget.startsWith(normDir);
  }

  /// 启动时自动回收超过 [maxAge] 的作业分享/选取暂存副本及空槽位目录。
  Future<int> pruneStaleStagingFiles({
    Duration maxAge = const Duration(hours: 24),
    Directory? tempDirOverride,
  }) async {
    var freed = 0;
    try {
      final tempDir = await _resolveTempDir(tempDirOverride);
      final cutoff = DateTime.now().subtract(maxAge);
      for (final sub in _stagingSubDirs) {
        final dir = Directory('${tempDir.path}${Platform.pathSeparator}$sub');
        if (!await dir.exists()) continue;
        freed += await _pruneDirectoryRecursive(dir, cutoff);
      }
    } catch (e) {
      debugPrint('StorageCacheService.pruneStaleStagingFiles failed: $e');
    }
    return freed;
  }

  Future<int> _pruneDirectoryRecursive(Directory dir, DateTime cutoff) async {
    var freed = 0;
    try {
      final children = await dir.list(followLinks: false).toList();
      for (final entity in children) {
        if (entity is File) {
          try {
            final stat = await entity.stat();
            if (stat.modified.isBefore(cutoff)) {
              freed += stat.size;
              await entity.delete();
            }
          } catch (e) {
            debugPrint('StorageCacheService prune file failed: $e');
          }
        } else if (entity is Directory) {
          freed += await _pruneDirectoryRecursive(entity, cutoff);
          try {
            final remaining = await entity.list(followLinks: false).isEmpty;
            if (remaining) {
              await entity.delete();
            }
          } catch (e) {
            debugPrint('StorageCacheService remove empty dir failed: $e');
          }
        }
      }
    } catch (e) {
      debugPrint('StorageCacheService prune dir failed: $e');
    }
    return freed;
  }

  /// 若 [filePath] 位于受控的 `shared_homework` 或 `picked_homework` 暂存目录下，则删除该文件及其空父槽位目录。
  /// 绝不会删除用户在文稿/下载目录中的原始文件。
  Future<bool> deleteStagingFileIfManaged(
    String filePath, {
    Directory? tempDirOverride,
  }) async {
    if (filePath.trim().isEmpty) return false;
    try {
      final tempDir = await _resolveTempDir(tempDirOverride);
      final file = File(filePath);
      Directory? matchedRoot;
      for (final sub in _stagingSubDirs) {
        final root = Directory('${tempDir.path}${Platform.pathSeparator}$sub');
        if (_isInsideDirectory(file.path, root)) {
          matchedRoot = root;
          break;
        }
      }
      if (matchedRoot == null) return false;
      if (await file.exists()) {
        await file.delete();
      }
      var parent = file.parent;
      while (_normalizePath(parent.path) != _normalizePath(matchedRoot.path) &&
          _isInsideDirectory(parent.path, matchedRoot)) {
        if (await parent.exists() &&
            await parent.list(followLinks: false).isEmpty) {
          await parent.delete();
          parent = parent.parent;
        } else {
          break;
        }
      }
      return true;
    } catch (e) {
      debugPrint('StorageCacheService.deleteStagingFileIfManaged failed: $e');
      return false;
    }
  }

  Future<({int bytes, int count})> _measureDirectory(Directory dir) async {
    if (!await dir.exists()) return (bytes: 0, count: 0);
    var bytes = 0;
    var count = 0;
    try {
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          try {
            bytes += await entity.length();
            count++;
          } catch (e) {
            debugPrint('StorageCacheService stat failed: $e');
          }
        }
      }
    } catch (e) {
      debugPrint('StorageCacheService measure dir failed: $e');
    }
    return (bytes: bytes, count: count);
  }

  Future<int> _clearDirectoryContents(Directory dir) async {
    if (!await dir.exists()) return 0;
    final before = await _measureDirectory(dir);
    try {
      await for (final entity in dir.list(followLinks: false)) {
        try {
          await entity.delete(recursive: true);
        } catch (e) {
          debugPrint('StorageCacheService delete entry failed: $e');
        }
      }
    } catch (e) {
      debugPrint('StorageCacheService clear dir failed: $e');
    }
    return before.bytes;
  }

  Future<List<File>> _listTempUpdatePackages(Directory tempDir) async {
    final files = <File>[];
    if (!await tempDir.exists()) return files;
    try {
      await for (final entity in tempDir.list(followLinks: false)) {
        if (entity is File) {
          final name = entity.path
              .split(Platform.pathSeparator)
              .last
              .split('/')
              .last;
          if (_updatePackagePattern.hasMatch(name)) {
            files.add(entity);
          }
        }
      }
    } catch (e) {
      debugPrint('StorageCacheService list update packages failed: $e');
    }
    return files;
  }

  Future<StorageCacheBreakdown> inspect({
    Directory? tempDirOverride,
    Directory? supportDirOverride,
  }) async {
    final tempDir = await _resolveTempDir(tempDirOverride);
    final supportDir = await _resolveSupportDir(supportDirOverride);

    var stagingBytes = 0;
    var stagingCount = 0;
    for (final sub in _stagingSubDirs) {
      final res = await _measureDirectory(
        Directory('${tempDir.path}${Platform.pathSeparator}$sub'),
      );
      stagingBytes += res.bytes;
      stagingCount += res.count;
    }

    final shareStoreRes = await _measureDirectory(
      Directory(
        '${supportDir.path}${Platform.pathSeparator}celechron_share_store',
      ),
    );
    final legacyShareRes = await _measureDirectory(
      Directory('${tempDir.path}${Platform.pathSeparator}celechron_share'),
    );

    final pkgFiles = await _listTempUpdatePackages(tempDir);
    var pkgBytes = 0;
    for (final f in pkgFiles) {
      try {
        pkgBytes += await f.length();
      } catch (e) {
        debugPrint('StorageCacheService package length failed: $e');
      }
    }

    var imgMemBytes = HomeworkImageCache.instance.totalBytes;
    var imgMemCount = HomeworkImageCache.instance.entryCount;
    try {
      final paintingCache = PaintingBinding.instance.imageCache;
      imgMemBytes += paintingCache.currentSizeBytes;
      imgMemCount += paintingCache.currentSize;
    } catch (_) {
      // 非 Flutter UI 绑定测试环境跳过 PaintingBinding
    }

    return StorageCacheBreakdown([
      StorageCacheEntry(
        category: StorageCacheCategory.homeworkStaging,
        title: '作业暂存附件',
        description: '来自系统分享面板或文件选择器的临时附件副本（24 小时自动回收）',
        bytes: stagingBytes,
        itemCount: stagingCount,
      ),
      StorageCacheEntry(
        category: StorageCacheCategory.shareStore,
        title: '分享与打包副本',
        description: '课件、字幕与切片 ZIP 导出的沙盒分享缓存（不影响已保存到下载目录的文件）',
        bytes: shareStoreRes.bytes + legacyShareRes.bytes,
        itemCount: shareStoreRes.count + legacyShareRes.count,
      ),
      StorageCacheEntry(
        category: StorageCacheCategory.updatePackages,
        title: '更新安装包缓存',
        description: '应用内更新下载到临时目录的残留安装包',
        bytes: pkgBytes,
        itemCount: pkgFiles.length,
      ),
      StorageCacheEntry(
        category: StorageCacheCategory.mediaAndWebCache,
        title: '图文与智云解析缓存',
        description: '作业说明图片内存缓存及智云课堂接口缓存',
        bytes: imgMemBytes,
        itemCount: imgMemCount,
      ),
    ]);
  }

  Future<int> clearCategory(
    StorageCacheCategory category, {
    Directory? tempDirOverride,
    Directory? supportDirOverride,
  }) async {
    final tempDir = await _resolveTempDir(tempDirOverride);
    final supportDir = await _resolveSupportDir(supportDirOverride);
    switch (category) {
      case StorageCacheCategory.homeworkStaging:
        var freed = 0;
        for (final sub in _stagingSubDirs) {
          freed += await _clearDirectoryContents(
            Directory('${tempDir.path}${Platform.pathSeparator}$sub'),
          );
        }
        return freed;
      case StorageCacheCategory.shareStore:
        var freed = 0;
        freed += await _clearDirectoryContents(
          Directory(
            '${supportDir.path}${Platform.pathSeparator}celechron_share_store',
          ),
        );
        freed += await _clearDirectoryContents(
          Directory('${tempDir.path}${Platform.pathSeparator}celechron_share'),
        );
        return freed;
      case StorageCacheCategory.updatePackages:
        final files = await _listTempUpdatePackages(tempDir);
        var freed = 0;
        for (final f in files) {
          try {
            freed += await f.length();
            await f.delete();
          } catch (e) {
            debugPrint('StorageCacheService delete package failed: $e');
          }
        }
        return freed;
      case StorageCacheCategory.mediaAndWebCache:
        var freed = HomeworkImageCache.instance.totalBytes;
        HomeworkImageCache.instance.clear();
        try {
          final paintingCache = PaintingBinding.instance.imageCache;
          freed += paintingCache.currentSizeBytes;
          paintingCache.clear();
          paintingCache.clearLiveImages();
        } catch (_) {
          // 非 UI 绑定测试环境跳过
        }
        try {
          await ZhiyunService.clearCache();
        } catch (e) {
          debugPrint('StorageCacheService ZhiyunService.clearCache failed: $e');
        }
        return freed;
    }
  }

  Future<int> clearAll({
    Directory? tempDirOverride,
    Directory? supportDirOverride,
  }) async {
    var totalFreed = 0;
    for (final cat in StorageCacheCategory.values) {
      totalFreed += await clearCategory(
        cat,
        tempDirOverride: tempDirOverride,
        supportDirOverride: supportDirOverride,
      );
    }
    return totalFreed;
  }
}
