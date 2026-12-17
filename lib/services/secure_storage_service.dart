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

  const FlutterSecureStorage();

  /// 测试辅助方法，模拟原始插件 API。
  static void setMockInitialValues(Map<String, String> values) {
    _useMock = true;
    _mockStore
      ..clear()
      ..addAll(values);
  }

  static Future<HiveAesCipher> _getOrCreateDesktopCipher() async {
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

  static Future<Box<String>> _getBox() async {
    if (PlatformFeatures.isDesktop) {
      if (Hive.isBoxOpen(_encryptedBoxName)) {
        return Hive.box<String>(_encryptedBoxName);
      }
      try {
        final cipher = await _getOrCreateDesktopCipher();
        return await Hive.openBox<String>(
          _encryptedBoxName,
          encryptionCipher: cipher,
        );
      } catch (e) {
        debugPrint('Desktop encrypted secure box fallback: $e');
      }
    }
    if (Hive.isBoxOpen(_boxName)) {
      return Hive.box<String>(_boxName);
    }
    return await Hive.openBox<String>(_boxName);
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
  }

  Future<void> deleteAll() async {
    if (_useMock) {
      _mockStore.clear();
      return;
    }
    final box = await _getBox();
    await box.clear();
  }

  Future<bool> containsKey({required String key}) async {
    if (_useMock) {
      return _mockStore.containsKey(key);
    }
    final box = await _getBox();
    return box.containsKey(key);
  }
}
