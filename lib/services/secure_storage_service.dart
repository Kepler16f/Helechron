import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';
import 'package:path_provider/path_provider.dart';

import 'package:celechron/services/ohos_native_service.dart';
import 'package:celechron/utils/platform_features.dart';

/// 跨平台安全存储层实现：
/// - 全平台统一使用 `HiveAesCipher` (AES-256) 对独立敏感 Box (`celechron_secure_store_enc`) 加密落盘。
/// - 桌面端（Windows / macOS / Linux）：沿用应用数据目录随机种子 + 本机用户/主机特征混合派生的 AES-256 密钥，
///   零依赖 ATL (`atls.lib`)，兼容 Windows ARM64 (WOA) 与存量用户数据。
/// - 移动端与鸿蒙端（Android / iOS / HarmonyOS）：优先通过系统安全密钥库（Android Keystore /
///   iOS Keychain / OHOS HUKS）获取受保护的 32 字节主密钥，并自动将历史明文 `celechron_secure_store`
///   无感迁移到加密 Box 后删除明文文件。
class FlutterSecureStorage {
  static const String _boxName = 'celechron_secure_store';
  static const String _encryptedBoxName = 'celechron_secure_store_enc';

  static final Map<String, String> _mockStore = <String, String>{};
  static bool _useMock = false;
  static HiveAesCipher? _cachedCipher;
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
    _cachedCipher = desktopCipher;
  }

  static Future<HiveAesCipher> _getOrCreateCipher() {
    if (_cachedCipher != null) {
      return Future<HiveAesCipher>.value(_cachedCipher!);
    }
    final pending = _cipherFuture;
    if (pending != null) return pending;
    final future = _createCipherInternal();
    _cipherFuture = future;
    return future.whenComplete(() {
      if (identical(_cipherFuture, future)) {
        _cipherFuture = null;
      }
    });
  }

  static Future<HiveAesCipher> _createCipherInternal() async {
    if (_cachedCipher != null) return _cachedCipher!;

    // 移动端与鸿蒙端优先使用系统硬件/Keystore/Keychain/HUKS 保护的主密钥
    if (!PlatformFeatures.isDesktop) {
      try {
        final nativeKeyB64 = await OhosNativeService.instance
            .getOrCreateVaultKey();
        if (nativeKeyB64 != null && nativeKeyB64.isNotEmpty) {
          final decoded = base64Decode(nativeKeyB64);
          if (decoded.length == 32) {
            _cachedCipher = HiveAesCipher(decoded);
            return _cachedCipher!;
          }
        }
      } catch (e) {
        debugPrint('Native vault key unavailable, falling back to local seed: $e');
      }
    }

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
    _cachedCipher = HiveAesCipher(digest.bytes);
    return _cachedCipher!;
  }

  static List<int> _generateRandomBytes(int length) {
    final rng = Random.secure();
    return List<int>.generate(length, (_) => rng.nextInt(256));
  }

  static Future<Box<String>> _getBox() {
    if (Hive.isBoxOpen(_encryptedBoxName)) {
      return Future<Box<String>>.value(Hive.box<String>(_encryptedBoxName));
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
    if (Hive.isBoxOpen(_encryptedBoxName)) {
      return Hive.box<String>(_encryptedBoxName);
    }
    HiveAesCipher? cipher;
    try {
      cipher = await _getOrCreateCipher();
      final encBox = await Hive.openBox<String>(
        _encryptedBoxName,
        encryptionCipher: cipher,
      );
      await _migrateLegacyPlainBoxIfNeeded(encBox);
      return encBox;
    } catch (e) {
      debugPrint('Encrypted secure box open failed, repairing: $e');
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
          debugPrint('Encrypted secure box repair fallback: $repairErr');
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
    try {
      if (!await Hive.boxExists(_boxName)) return;
      final legacyBox = Hive.isBoxOpen(_boxName)
          ? Hive.box<String>(_boxName)
          : await Hive.openBox<String>(_boxName);
      if (targetEncryptedBox.isEmpty && legacyBox.isNotEmpty) {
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
    } catch (e) {
      debugPrint('Legacy secure box migration error: $e');
    }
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
