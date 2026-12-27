import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:hive/hive.dart';
import 'package:celechron/utils/json_utils.dart';

/// 内存缓存 `dbOriginalWebPage['courses_todo']` 的 JSON 解析结果与活动->课程映射，
/// 避免列表中每条 Todo、分享选择器与作业提交页反复执行全量 `jsonDecode`。
class CoursesTodoCache {
  CoursesTodoCache._();

  static String? _lastRawJson;
  static Map<String, dynamic>? _decoded;
  static Map<String, String> _activityCourseMap = const <String, String>{};
  static List<Todo>? _parsedTodos;

  static void invalidate() {
    _lastRawJson = null;
    _decoded = null;
    _activityCourseMap = const <String, String>{};
    _parsedTodos = null;
  }

  static void _ensureFresh() {
    try {
      if (!Hive.isBoxOpen('dbOriginalWebPage')) {
        invalidate();
        return;
      }
      final raw = Hive.box('dbOriginalWebPage').get('courses_todo');
      if (raw is! String || raw.trim().isEmpty) {
        invalidate();
        return;
      }
      if (raw == _lastRawJson && _decoded != null) return;
      final decoded = asStringMap(jsonDecode(raw));
      _lastRawJson = raw;
      _decoded = decoded;
      final map = <String, String>{};
      final list = asDynamicList(decoded?['todo_list']);
      if (list != null) {
        for (final item in list) {
          final m = asStringMap(item);
          if (m == null) continue;
          final id = m['id']?.toString() ?? '';
          final cid = m['course_id']?.toString() ?? '';
          if (id.isNotEmpty && cid.isNotEmpty) {
            map[id] = cid;
          }
        }
      }
      _activityCourseMap = map;
      _parsedTodos = null;
    } catch (e) {
      debugPrint('CoursesTodoCache decode failed: $e');
      invalidate();
    }
  }

  static String? lookupCourseId(String activityId) {
    if (activityId.isEmpty) return null;
    _ensureFresh();
    return _activityCourseMap[activityId];
  }

  static List<Todo> getCachedTodos() {
    _ensureFresh();
    if (_parsedTodos != null) return _parsedTodos!;
    final decoded = _decoded;
    if (decoded == null) return const <Todo>[];
    _parsedTodos = Todo.getAllFromCourses(decoded);
    return _parsedTodos!;
  }
}

enum HomeworkSubmissionStatus {
  unsubmitted, // 未提交
  submitted, // 已提交（待批改）
  graded, // 已批改（已出分）
  overdue, // 逾期未交
}

class Todo {
  String id;
  String name;
  String course;
  DateTime? endTime;
  String courseId;
  HomeworkSubmissionStatus submissionStatus;
  double? score;
  String? completeness;
  DateTime? submittedAt;

  String? type; // TronClass 活动类型：'homework' / 'quiz' / 'exam' / 'assessment' 等

  Todo.fromJson(Map<String, dynamic> json)
      : id = asString(json["id"]) ?? json["id"]?.toString() ?? '',
        name = asString(json["title"]) ?? '未命名作业',
        course = asString(json["course_name"]) ?? '未知课程',
        endTime = DateTime.tryParse(asString(json["end_time"]) ?? ''),
        courseId =
            asString(json["course_id"]) ?? json["course_id"]?.toString() ?? '',
        submissionStatus = _parseSubmissionStatus(json),
        score = (json["score"] as num?)?.toDouble(),
        completeness = asString(json["completeness"]),
        submittedAt = DateTime.tryParse(asString(json["submitted_at"]) ?? ''),
        type = asString(json["type"]) ?? asString(json["activity_type"]);

  static HomeworkSubmissionStatus _parseSubmissionStatus(
      Map<String, dynamic> json) {
    final statusStr = asString(json["submission_status"]);
    if (statusStr != null) {
      for (final s in HomeworkSubmissionStatus.values) {
        if (s.name == statusStr) return s;
      }
    }
    if (json["score"] != null) return HomeworkSubmissionStatus.graded;
    if (asString(json["completeness"]) == 'full') {
      return HomeworkSubmissionStatus.submitted;
    }
    return HomeworkSubmissionStatus.unsubmitted;
  }

  /// 是否为在线小测 / 随堂测验 / 在线考试
  bool get isQuiz {
    final t = (type ?? '').toLowerCase();
    if (t == 'quiz' || t == 'exam' || t == 'assessment' || t == 'test') {
      return true;
    }
    final n = name.toLowerCase();
    return n.contains('小测') ||
        n.contains('测验') ||
        n.contains('quiz') ||
        n.contains('随堂测') ||
        n.contains('随堂考') ||
        n.contains('在线测试') ||
        n.contains('线上测试');
  }

  /// 类别标签文案
  String get categoryBadgeText => isQuiz ? '小测' : '作业';

  /// 操作按钮文案
  String get actionButtonText => isQuiz ? '去作答' : '去提交';

  bool get isSubmitted =>
      submissionStatus == HomeworkSubmissionStatus.submitted ||
      submissionStatus == HomeworkSubmissionStatus.graded ||
      completeness == 'full' ||
      score != null;

  bool get isGraded =>
      submissionStatus == HomeworkSubmissionStatus.graded || score != null;

  HomeworkSubmissionStatus get effectiveStatus {
    if (isGraded) return HomeworkSubmissionStatus.graded;
    if (isSubmitted) return HomeworkSubmissionStatus.submitted;
    if (endTime != null && endTime!.isBefore(DateTime.now())) {
      return HomeworkSubmissionStatus.overdue;
    }
    return HomeworkSubmissionStatus.unsubmitted;
  }

  String get statusText {
    switch (effectiveStatus) {
      case HomeworkSubmissionStatus.graded:
        final scoreText = score != null
            ? (score! == score!.roundToDouble()
                ? score!.toInt().toString()
                : score!.toStringAsFixed(1))
            : '';
        return scoreText.isNotEmpty ? '已批改 · $scoreText分' : '已批改';
      case HomeworkSubmissionStatus.submitted:
        return isQuiz ? '已作答' : '已提交';
      case HomeworkSubmissionStatus.overdue:
        return isQuiz ? '逾期未测' : '逾期未交';
      case HomeworkSubmissionStatus.unsubmitted:
        return isQuiz ? '待作答' : '待提交';
    }
  }

  /// 优先使用当前 courseId；若历史缓存缺少该字段，从带内存缓存的原始响应映射中补全
  String get resolvedCourseId {
    if (courseId.isNotEmpty) return courseId;
    if (id.isEmpty) return '';
    final cid = CoursesTodoCache.lookupCourseId(id);
    if (cid != null && cid.isNotEmpty) {
      courseId = cid;
      return cid;
    }
    return '';
  }

  /// 学在浙大作业直达提交页（按 TronClass 格式定位到作业说明与文件上传提交区）
  /// 示例：https://courses.zju.edu.cn/course/99642/learning-activity#/1158609?view=scores
  String get submitUrl {
    final cid = resolvedCourseId;
    if (cid.isNotEmpty && id.isNotEmpty) {
      return 'https://courses.zju.edu.cn/course/$cid/learning-activity#/$id?view=scores';
    }
    return 'https://courses.zju.edu.cn/user/index#/todo';
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': name,
        'course_name': course,
        'end_time': endTime?.toIso8601String(),
        'course_id': courseId,
        'submission_status': submissionStatus.name,
        'score': score,
        'completeness': completeness,
        'submitted_at': submittedAt?.toIso8601String(),
        'type': type,
      };

  static List<Todo> getAllFromCourses(Map<String, dynamic> json) {
    final rawTodos = asDynamicList(json["todo_list"]) ?? const [];
    final todos = <Todo>[];
    for (final rawTodo in rawTodos) {
      final todoMap = asStringMap(rawTodo);
      if (todoMap == null || asBool(todoMap["is_student"]) != true) continue;
      try {
        final todo = Todo.fromJson(todoMap);
        if (todo.id.isNotEmpty) todos.add(todo);
      } catch (_) {
        // 单条作业字段异常不影响其它作业。
      }
    }
    return todos;
  }

  // TODO: 对于助教/老师，是否需要将批改作业当作 todo 来显示？

  bool isInOneDay() => endTime != null
      ? endTime!.subtract(const Duration(days: 1)).isBefore(DateTime.now())
      : false;

  bool isInOneWeek() => endTime != null
      ? endTime!.subtract(const Duration(days: 7)).isBefore(DateTime.now())
      : false;
}
