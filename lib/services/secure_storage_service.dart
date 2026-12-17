import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';
import 'package:path_provider/path_provider.dart';

import 'package:celechron/utils/platform_features.dart';

/// 跨平台安全存储层实现：
/// - 桌面端（Windows / macOS / Linux）：使用 `HiveAesCipher` (AES-256) 对独立敏感 Box
///   进行强加密存储，密钥与本机用户环境绑定并存放在受限应用数据目录中，避免明文密码落盘，
///   同时零依赖 ATL (`atls.lib`)，完美兼容 Windows ARM64 (WOA) 与精简 Linux 环境。
/// - 移动端与鸿蒙端：沿用既有应用沙箱 Hive 独立 Box 存储。
class FlutterSecureStorage {
  static const String _boxName = 'celechron_secure_store';
  static const String _encryptedBoxName = 'celechron_secure_store_enc';

  static final Map<String, String> _mockStore = <String, String>{};
  static bool _useMock = false;
  static HiveAesCipher? _cachedDesktopCipher;
  static Future<HiveAesCipher>? _cipherFuture;
  static Future<Box<String>>? _openingBoxFuture;

  const FlutterSecureStorage();

  /// 测试辅助方法，模拟原始插件 API。
  static void setMockInitialValues(Map<String, String> values) {
    _useMock = true;
    _mockStore
      ..clear()
      ..addAll(values);
  }

  /// 测试辅助方法：切换回真实 Hive 存储层以验证并发读写与加密恢复逻辑。
  @visibleForTesting
  static void disableMockForTesting({HiveAesCipher? desktopCipher}) {
    _useMock = false;
    _openingBoxFuture = null;
    _cipherFuture = null;
    _cachedDesktopCipher = desktopCipher;
  }

  static Future<HiveAesCipher> _getOrCreateDesktopCipher() {
    if (_cachedDesktopCipher != null) {
      return Future<HiveAesCipher>.value(_cachedDesktopCipher!);
    }
    final pending = _cipherFuture;
    if (pending != null) return pending;
    final future = _createDesktopCipherInternal();
    _cipherFuture = future;
    return future.whenComplete(() {
      if (identical(_cipherFuture, future)) {
        _cipherFuture = null;
      }
    });
  }

  static Future<HiveAesCipher> _createDesktopCipherInternal() async {
    if (_cachedDesktopCipher != null) return _cachedDesktopCipher!;
    final supportDir = await getApplicationSupportDirectory();
    final keyFile = File(
      '${supportDir.path}${Platform.pathSeparator}.helechron_vault.key',
    );
    List<int> seedBytes;
    if (await keyFile.exists()) {
      seedBytes = await keyFile.readAsBytes();
      if (seedBytes.length < 32) {
        seedBytes = _generateRandomBytes(32);
        await keyFile.writeAsBytes(seedBytes, flush: true);
      }
    } else {
      if (!await keyFile.parent.exists()) {
        await keyFile.parent.create(recursive: true);
      }
      seedBytes = _generateRandomBytes(32);
      await keyFile.writeAsBytes(seedBytes, flush: true);
    }

    // 将随机密钥与当前操作系统用户/主机特征混合派生最终 32 字节 AES-256 密钥
    final hostTag =
        '${Platform.operatingSystem}|${Platform.localHostname}|'
        '${Platform.environment['USERNAME'] ?? Platform.environment['USER'] ?? ''}';
    final digest = sha256.convert(<int>[...seedBytes, ...utf8.encode(hostTag)]);
    _cachedDesktopCipher = HiveAesCipher(digest.bytes);
    return _cachedDesktopCipher!;
  }

  static List<int> _generateRandomBytes(int length) {
    final rng = Random.secure();
    return List<int>.generate(length, (_) => rng.nextInt(256));
  }

  static Future<Box<String>> _getBox() {
    if (PlatformFeatures.isDesktop && Hive.isBoxOpen(_encryptedBoxName)) {
      return Future<Box<String>>.value(Hive.box<String>(_encryptedBoxName));
    }
    if (!PlatformFeatures.isDesktop && Hive.isBoxOpen(_boxName)) {
      return Future<Box<String>>.value(Hive.box<String>(_boxName));
    }
    final pending = _openingBoxFuture;
    if (pending != null) return pending;
    final future = _openBoxInternal();
    _openingBoxFuture = future;
    return future.whenComplete(() {
      if (identical(_openingBoxFuture, future)) {
        _openingBoxFuture = null;
      }
    });
  }

  static Future<Box<String>> _openBoxInternal() async {
    if (PlatformFeatures.isDesktop) {
      if (Hive.isBoxOpen(_encryptedBoxName)) {
        return Hive.box<String>(_encryptedBoxName);
      }
      HiveAesCipher? cipher;
      try {
        cipher = await _getOrCreateDesktopCipher();
        final encBox = await Hive.openBox<String>(
          _encryptedBoxName,
          encryptionCipher: cipher,
        );
        await _migrateLegacyPlainBoxIfNeeded(encBox);
        return encBox;
      } catch (e) {
        debugPrint('Desktop encrypted secure box open failed, repairing: $e');
        if (cipher != null) {
          try {
            await Hive.deleteBoxFromDisk(_encryptedBoxName);
            final repairedBox = await Hive.openBox<String>(
              _encryptedBoxName,
              encryptionCipher: cipher,
            );
            await _migrateLegacyPlainBoxIfNeeded(repairedBox);
            return repairedBox;
          } catch (repairErr) {
            debugPrint(
              'Desktop encrypted secure box repair fallback: $repairErr',
            );
          }
        }
      }
    }
    if (Hive.isBoxOpen(_boxName)) {
      return Hive.box<String>(_boxName);
    }
    return await Hive.openBox<String>(_boxName);
  }

  static Future<void> _migrateLegacyPlainBoxIfNeeded(
    Box<String> targetEncryptedBox,
  ) async {
    if (targetEncryptedBox.isNotEmpty) return;
    try {
      if (!await Hive.boxExists(_boxName)) return;
      final legacyBox = Hive.isBoxOpen(_boxName)
          ? Hive.box<String>(_boxName)
          : await Hive.openBox<String>(_boxName);
      if (legacyBox.isNotEmpty) {
        final entries = <String, String>{};
        for (final entry in legacyBox.toMap().entries) {
          final k = entry.key.toString();
          final v = entry.value.toString();
          if (k.isNotEmpty && v.isNotEmpty) {
            entries[k] = v;
          }
        }
        if (entries.isNotEmpty) {
          await targetEncryptedBox.putAll(entries);
          await targetEncryptedBox.flush();
        }
      }
      await legacyBox.close();
      await Hive.deleteBoxFromDisk(_boxName);
    } catch (_) {}
  }

  Future<void> write({required String key, required String? value}) async {
    if (_useMock) {
      if (value == null) {
        _mockStore.remove(key);
      } else {
        _mockStore[key] = value;
      }
      return;
    }
    final box = await _getBox();
    if (value == null) {
      await box.delete(key);
    } else {
      await box.put(key, value);
    }
    await box.flush();
  }

  Future<String?> read({required String key}) async {
    if (_useMock) {
      return _mockStore[key];
    }
    final box = await _getBox();
    return box.get(key);
  }

  Future<Map<String, String>> readAll() async {
    if (_useMock) {
      return Map<String, String>.from(_mockStore);
    }
    final box = await _getBox();
    return box
        .toMap()
        .map((key, value) => MapEntry(key.toString(), value.toString()));
  }

  Future<void> delete({required String key}) async {
    if (_useMock) {
      _mockStore.remove(key);
      return;
    }
    final box = await _getBox();
    await box.delete(key);
    await box.flush();
  }

  Future<void> deleteAll() async {
    if (_useMock) {
      _mockStore.clear();
      return;
    }
    final box = await _getBox();
    await box.clear();
    await box.flush();
  }

  Future<bool> containsKey({required String key}) async {
    if (_useMock) {
      return _mockStore.containsKey(key);
    }
    final box = await _getBox();
    return box.containsKey(key);
  }
}
