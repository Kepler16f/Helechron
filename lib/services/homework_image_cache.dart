import 'dart:collection';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

/// 作业详情富文本网络图片的内存 LRU 缓存（同时受条目上限与字节预算约束，避免内存无限增长）。
class HomeworkImageCache {
  HomeworkImageCache({
    this.maxEntries = 48,
    this.maxBytes = 24 * 1024 * 1024,
  });

  static final HomeworkImageCache instance = HomeworkImageCache();

  final int maxEntries;
  final int maxBytes;

  final LinkedHashMap<String, Uint8List> _entries =
      LinkedHashMap<String, Uint8List>();
  int _totalBytes = 0;

  int get totalBytes => _totalBytes;
  int get entryCount => _entries.length;

  Uint8List? get(String key) {
    final existing = _entries.remove(key);
    if (existing == null) return null;
    // 移至末尾表示最近使用
    _entries[key] = existing;
    return existing;
  }

  bool containsKey(String key) => _entries.containsKey(key);

  void put(String key, Uint8List bytes) {
    if (bytes.isEmpty || bytes.length > maxBytes || maxEntries <= 0) {
      return;
    }
    final previous = _entries.remove(key);
    if (previous != null) {
      _totalBytes -= previous.length;
    }
    _entries[key] = bytes;
    _totalBytes += bytes.length;
    _evictIfNeeded();
  }

  void _evictIfNeeded() {
    while (_entries.length > maxEntries || _totalBytes > maxBytes) {
      if (_entries.isEmpty) break;
      final oldestKey = _entries.keys.first;
      final removed = _entries.remove(oldestKey);
      if (removed != null) {
        _totalBytes -= removed.length;
      }
    }
  }

  void clear() {
    _entries.clear();
    _totalBytes = 0;
  }

  @visibleForTesting
  List<String> get keysInLruOrder => _entries.keys.toList(growable: false);
}
