import 'dart:convert';

import 'package:celechron/http/zjuServices/exceptions.dart';
import 'package:celechron/model/scholar.dart';
import 'package:celechron/services/diagnostic_log_service.dart';
import 'package:celechron/services/exam_reminder_service.dart';
import 'package:celechron/services/ohos_native_service.dart';
import 'package:celechron/services/refresh_coordinator.dart';
import 'package:celechron/services/secure_storage_service.dart';
import 'package:celechron/utils/json_utils.dart';
import 'package:flutter/foundation.dart';

const String kGradeSnapshotStorageKey = 'gradeSnapshot_v1';

typedef NotificationSender =
    Future<bool> Function({
      required int id,
      required String title,
      required String text,
      String? additionalText,
      AelNotificationChannel channel,
    });

/// 单门课程的成绩快照记录，用于后台精确对比新出分课程与具体分数。
class GradeSnapshotItem {
  const GradeSnapshotItem({
    required this.id,
    required this.name,
    required this.original,
    required this.fivePoint,
    required this.credit,
  });

  final String id;
  final String name;
  final String original;
  final double fivePoint;
  final double credit;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': name,
    'original': original,
    'fivePoint': fivePoint,
    'credit': credit,
  };

  static GradeSnapshotItem? fromJson(String id, Map<String, dynamic> json) {
    final name = asString(json['name']);
    final original = asString(json['original']);
    if (name == null || original == null) return null;
    return GradeSnapshotItem(
      id: id,
      name: name,
      original: original,
      fivePoint: asDouble(json['fivePoint']) ?? 0.0,
      credit: asDouble(json['credit']) ?? 0.0,
    );
  }
}

/// 检测到的一次新出分或成绩更新事件。
class GradeReleaseChange {
  const GradeReleaseChange({required this.item, this.previousOriginal});

  final GradeSnapshotItem item;
  final String? previousOriginal;
}

/// 判断成绩字符串是否代表已正式出分（排除待录、缓考、弃修、无效及占位符）。
bool isReleasedGradeOriginal(String original) {
  final normalized = original.trim();
  if (normalized.isEmpty) return false;
  return !const {'待录', '缓考', '弃修', '无效', '--', '-'}.contains(normalized);
}

/// 从 [Scholar.grades] 展平提取每门课的成绩快照映射。
Map<String, GradeSnapshotItem> snapshotItemsFromScholar(Scholar scholar) {
  final result = <String, GradeSnapshotItem>{};
  for (final list in scholar.grades.values) {
    for (final grade in list) {
      if (grade.id.isEmpty) continue;
      result[grade.id] = GradeSnapshotItem(
        id: grade.id,
        name: grade.name,
        original: grade.original.trim(),
        fivePoint: grade.fivePoint,
        credit: grade.credit,
      );
    }
  }
  return result;
}

bool _hasLoginOrFatalError(List<String?> errors) {
  for (final e in errors) {
    if (e == null || isDegradedRefreshText(e)) continue;
    if (e.contains('无法登录') ||
        e.contains('未登录') ||
        e.contains('认证') ||
        e.contains('会话') ||
        e.contains('密码') ||
        e.contains('无法解析学号')) {
      return true;
    }
  }
  return false;
}

/// 判断本轮刷新是否真实、完整地获取到了成绩模块数据：
/// 必须已完成登录、未发生登录/成绩错误、更新了成绩时间戳，且返回非空成绩映射。
bool isGradeRefreshSuccessful(
  Scholar scholar,
  List<String?> refreshErrors,
  DateTime beforeGradeUpdate,
) {
  if (!scholar.isLogan) return false;
  if (_hasLoginOrFatalError(refreshErrors)) return false;
  final hasGradeError = refreshErrors
      .whereType<String>()
      .where((e) => !isDegradedRefreshText(e))
      .any((e) => e.contains('成绩'));
  if (hasGradeError) return false;
  if (!scholar.lastUpdateTimeGrade.isAfter(beforeGradeUpdate)) return false;
  return scholar.grades.isNotEmpty;
}

/// 对比前后快照，仅提取真正新出分或由待录转为正式成绩/分数发生变化的课程。
List<GradeReleaseChange> computeGradeReleaseChanges({
  required Map<String, GradeSnapshotItem> previous,
  required Map<String, GradeSnapshotItem> current,
}) {
  final changes = <GradeReleaseChange>[];
  for (final item in current.values) {
    if (!isReleasedGradeOriginal(item.original)) continue;
    final prev = previous[item.id];
    if (prev == null ||
        !isReleasedGradeOriginal(prev.original) ||
        prev.original.trim() != item.original.trim()) {
      changes.add(
        GradeReleaseChange(item: item, previousOriginal: prev?.original),
      );
    }
  }
  return changes;
}

String _formatCredit(double credit) {
  if (credit == credit.roundToDouble()) {
    return credit.toInt().toString();
  }
  return credit.toStringAsFixed(1);
}

/// 根据新出分课程列表生成带具体课程名与成绩的通知标题与正文。
({String title, String text}) formatGradeChangeNotification(
  List<GradeReleaseChange> changes,
) {
  if (changes.length == 1) {
    final c = changes.first.item;
    final details = <String>[
      '成绩 ${c.original}',
      if (c.fivePoint > 0) '绩点 ${c.fivePoint.toStringAsFixed(1)}',
      if (c.credit > 0) '${_formatCredit(c.credit)} 学分',
    ];
    return (title: '新出分课程：${c.name}', text: details.join(' · '));
  }

  if (changes.length <= 3) {
    final summary = changes
        .map((c) {
          final item = c.item;
          return item.fivePoint > 0
              ? '${item.name} ${item.original}（${item.fivePoint.toStringAsFixed(1)}）'
              : '${item.name} ${item.original}';
        })
        .join('、');
    return (title: '有 ${changes.length} 门新出分课程', text: summary);
  }

  final preview = changes
      .take(3)
      .map((c) => '${c.item.name} ${c.item.original}')
      .join('、');
  return (
    title: '有 ${changes.length} 门新出分课程',
    text: '$preview 等 ${changes.length} 门课程已出分，点此查看明细',
  );
}

({String? username, Map<String, GradeSnapshotItem> grades})?
_decodeGradeSnapshot(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return null;
    final username = asString(decoded['username']);
    final gradesRaw = asStringMap(decoded['grades']);
    if (gradesRaw == null) return null;
    final parsed = <String, GradeSnapshotItem>{};
    for (final entry in gradesRaw.entries) {
      final itemMap = asStringMap(entry.value);
      if (itemMap == null) continue;
      final item = GradeSnapshotItem.fromJson(entry.key, itemMap);
      if (item != null) {
        parsed[entry.key] = item;
      }
    }
    return (username: username, grades: parsed);
  } catch (_) {
    return null;
  }
}

Future<void> _writeGradeSnapshot(
  FlutterSecureStorage storage, {
  required String username,
  required Scholar scholar,
  required Map<String, GradeSnapshotItem> items,
}) async {
  final payload = <String, dynamic>{
    'username': username,
    'grades': {
      for (final entry in items.entries) entry.key: entry.value.toJson(),
    },
  };
  await storage.write(key: kGradeSnapshotStorageKey, value: jsonEncode(payload));
  await storage.write(key: 'gpa', value: scholar.gpa[0].toString());
  await storage.write(
    key: 'gradedCourseCount',
    value: scholar.gradedCourseCount.toString(),
  );
}

/// 前台主动刷新成功拿到成绩后同步本地基准快照，避免用户已查看的新成绩在后台重复推送。
Future<void> syncGradeSnapshotBaseline(
  Scholar scholar, {
  List<String?> refreshErrors = const [],
  FlutterSecureStorage? storage,
}) async {
  final username = scholar.username?.trim();
  if (username == null || username.isEmpty || !scholar.isLogan) return;
  if (_hasLoginOrFatalError(refreshErrors)) return;
  final hasGradeError = refreshErrors
      .whereType<String>()
      .where((e) => !isDegradedRefreshText(e))
      .any((e) => e.contains('成绩'));
  if (hasGradeError || scholar.grades.isEmpty) return;

  final current = snapshotItemsFromScholar(scholar);
  if (current.isEmpty) return;

  final targetStorage = storage ?? const FlutterSecureStorage();
  final existing = _decodeGradeSnapshot(
    await targetStorage.read(key: kGradeSnapshotStorageKey),
  );
  final merged = <String, GradeSnapshotItem>{
    if (existing != null && existing.username == username) ...existing.grades,
    ...current,
  };
  await _writeGradeSnapshot(
    targetStorage,
    username: username,
    scholar: scholar,
    items: merged,
  );
}

/// 退出登录时清理成绩通知基准快照，防止切换账号后误报或残留。
Future<void> clearGradeSnapshotBaseline({FlutterSecureStorage? storage}) async {
  final targetStorage = storage ?? const FlutterSecureStorage();
  await targetStorage.delete(key: kGradeSnapshotStorageKey);
  await targetStorage.delete(key: 'gpa');
  await targetStorage.delete(key: 'gradedCourseCount');
}

Future<void> refreshScholar({
  Scholar Function()? scholarBuilder,
  FlutterSecureStorage? secureStorage,
  NotificationSender? sendNotification,
  bool skipExamReminder = false,
}) async {
  if (await RefreshCoordinator.shouldYieldBackground()) {
    DiagnosticLogService.instance.record(
      module: 'refresh',
      operation: 'backgroundYield',
      message: '后台任务启动时检测到活跃前台，已正常让行',
      origin: RefreshOrigin.background,
    );
    return;
  }

  final notify = sendNotification ?? OhosNativeService.instance.showNotification;
  final storage = secureStorage ?? const FlutterSecureStorage();
  final scholar = scholarBuilder != null ? scholarBuilder() : Scholar();

  final username = await storage.read(key: 'username');
  final password = await storage.read(key: 'password');
  if (username == null ||
      username.trim().isEmpty ||
      password == null ||
      password.trim().isEmpty) {
    return;
  }
  final cleanUsername = username.trim();
  scholar.username = cleanUsername;
  scholar.password = password;

  final pushOnGradeChangeFuse = await storage.read(
    key: 'pushOnGradeChangeFuse',
  );
  final pushOnGradeChange = await storage.read(key: 'pushOnGradeChange');
  final pushOnDdlReminder = await storage.read(key: 'pushOnDdlReminder');
  final notifiedDdlIdsStr = await storage.read(key: 'notifiedDdlIds');

  try {
    final beforeGradeUpdate = scholar.lastUpdateTimeGrade;
    var backgroundYielded = false;
    final refreshErrors = await scholar.refresh(
      origin: RefreshOrigin.background,
      onBackgroundYield: () => backgroundYielded = true,
    );
    if (backgroundYielded) return;

    if (refreshErrors.whereType<String>().any(
      (error) =>
          isDegradedRefreshText(error) && shortErrorText(error).contains('刷新'),
    )) {
      return;
    }

    final loginOrFatalFailed = !scholar.isLogan || _hasLoginOrFatalError(refreshErrors);
    bool failed(String interfaceName) => refreshErrors
        .whereType<String>()
        .where((e) => !isDegradedRefreshText(e))
        .any((error) => shortErrorText(error).contains(interfaceName));

    // 成绩变动通知：仅在登录完整且成绩模块真实更新、非空返回时做逐门课程精确对比。
    if (pushOnGradeChange != 'false' &&
        isGradeRefreshSuccessful(scholar, refreshErrors, beforeGradeUpdate)) {
      final currentGrades = snapshotItemsFromScholar(scholar);
      if (currentGrades.isNotEmpty) {
        final storedSnapshot = _decodeGradeSnapshot(
          await storage.read(key: kGradeSnapshotStorageKey),
        );
        final hasValidSameUserBaseline =
            storedSnapshot != null &&
            storedSnapshot.username == cleanUsername &&
            storedSnapshot.grades.isNotEmpty;

        if (!hasValidSameUserBaseline) {
          // 首次建立或版本迁移/切换账号初始化基准快照：不把历史课程当成“新出分”误报。
          await _writeGradeSnapshot(
            storage,
            username: cleanUsername,
            scholar: scholar,
            items: currentGrades,
          );
          if (pushOnGradeChangeFuse == null) {
            await notify(
              id: 100,
              title: '首次成绩推送',
              text: '若有新出分的课程，Helechron 将会通知您。若不需要此功能，可在设置中关闭。',
              channel: AelNotificationChannel.grade,
            );
            await storage.write(key: 'pushOnGradeChangeFuse', value: '1');
          }
        } else {
          final changes = computeGradeReleaseChanges(
            previous: storedSnapshot.grades,
            current: currentGrades,
          );
          if (changes.isNotEmpty) {
            final msg = formatGradeChangeNotification(changes);
            await notify(
              id: 101,
              title: msg.title,
              text: msg.text,
              channel: AelNotificationChannel.grade,
            );
          }
          final mergedSnapshot = <String, GradeSnapshotItem>{
            ...storedSnapshot.grades,
            ...currentGrades,
          };
          await _writeGradeSnapshot(
            storage,
            username: cleanUsername,
            scholar: scholar,
            items: mergedSnapshot,
          );
        }
      }
    }

    // DDL 截止提醒：登录未失败且作业抓取未报错时才对比与清理已通知列表，防止空集合误删记录。
    if (pushOnDdlReminder != 'false' &&
        !loginOrFatalFailed &&
        !failed('作业')) {
      Set<String> notifiedDdlIds = {};
      if (notifiedDdlIdsStr != null && notifiedDdlIdsStr.isNotEmpty) {
        final decoded = jsonDecode(notifiedDdlIdsStr);
        notifiedDdlIds = (asDynamicList(decoded) ?? const [])
            .map(asString)
            .whereType<String>()
            .toSet();
      }

      final now = DateTime.now();
      final upcomingTodos = scholar.todos.where((todo) {
        if (todo.endTime == null) return false;
        final timeLeft = todo.endTime!.difference(now);
        return timeLeft.inHours >= 0 &&
            timeLeft.inHours <= 24 &&
            !notifiedDdlIds.contains(todo.id);
      }).toList();

      if (upcomingTodos.isNotEmpty) {
        var notificationId = 1000;
        for (final todo in upcomingTodos) {
          final hoursLeft = todo.endTime!.difference(now).inHours;
          final timeDesc = hoursLeft > 0 ? '$hoursLeft 小时后' : '即将';
          await notify(
            id: notificationId++,
            title: '作业截止提醒',
            text: '「${todo.course}」的作业「${todo.name}」将于$timeDesc截止',
            channel: AelNotificationChannel.ddl,
          );
          notifiedDdlIds.add(todo.id);
        }
      }

      notifiedDdlIds.removeWhere((id) {
        final todo = scholar.todos.where((t) => t.id == id);
        if (todo.isEmpty) return true;
        return todo.first.endTime != null && todo.first.endTime!.isBefore(now);
      });

      await storage.write(
        key: 'notifiedDdlIds',
        value: jsonEncode(notifiedDdlIds.toList()),
      );
    }

    // 考前 1 小时提醒通知
    if (!skipExamReminder && !loginOrFatalFailed) {
      await ExamReminderService.checkAndNotifyUpcomingExams(
        scholar,
        requestPermissionIfNeeded: false,
        force: true,
      );
    }
  } on Object catch (error, stackTrace) {
    if (kDebugMode) {
      debugPrint('后台学业刷新失败：${error.runtimeType}: $error\n$stackTrace');
    }
    DiagnosticLogService.instance.record(
      level: CelechronLogLevel.warning,
      module: '后台刷新',
      operation: 'refreshScholar',
      message: '后台学业刷新遇到未捕获异常',
      error: error,
      stackTrace: stackTrace,
    );
  }
}
