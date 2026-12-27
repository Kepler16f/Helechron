import 'dart:convert';
import 'package:get/get.dart';
import 'package:flutter/foundation.dart';

import 'package:celechron/http/zjuServices/exceptions.dart';
import 'package:celechron/utils/tuple.dart';
import 'package:celechron/page/option/option_controller.dart';
import 'package:celechron/services/diagnostic_log_service.dart';
import 'package:celechron/services/refresh_coordinator.dart';
import 'package:celechron/utils/json_utils.dart';
import 'package:celechron/model/practice_score_item.dart';

import 'period.dart';
import 'grade.dart';
import 'option.dart';
import 'semester.dart';
import 'todo.dart';
import 'package:celechron/utils/gpa_helper.dart';
import 'package:celechron/http/spider.dart';
import 'package:celechron/http/ugrs_spider.dart';
import 'package:celechron/http/grs_spider.dart';
import 'package:celechron/database/database_helper.dart';
import 'package:celechron/services/zhiyun_service.dart';
import 'package:celechron/http/zjuServices/zdbk.dart';
import 'package:celechron/model/curriculum_plan_models.dart';

class Scholar {
  Scholar();

  // 构造用户对象
  DatabaseHelper? _db;

  set db(DatabaseHelper? db) {
    _db = db;
  }

  // 登录状态
  bool isLogan = false;
  DateTime lastUpdateTimeGrade = DateTime.parse("20010101");
  DateTime lastUpdateTimeCourse = DateTime.parse("20010101");
  DateTime lastUpdateTimeHomework = DateTime.parse("20010101");

  // 爬虫区
  String? username;
  String? password;
  Spider? _spider;

  bool get hasCredentials =>
      (username?.trim().isNotEmpty ?? false) && (password?.isNotEmpty ?? false);

  bool get isGrs => !(username ?? '').startsWith('3');

  // 按学期整理好的学业信息，包括该学期的所有科目、考试、课表、均绩等
  List<Semester> semesters = <Semester>[];

  // 按课程号整理好的成绩单（方便算重修成绩）
  Map<String, List<Grade>> grades = {};

  // 保研 GPA, 四个数据依次为五分制、四分制（4.3 分制）、原始的四分制、百分制
  List<double> gpa = [0.0, 0.0, 0.0, 0.0];

  // 出国 GPA, 四个数据依次为五分制、四分制（4.3 分制）、原始的四分制、百分制
  List<double> aboardGpa = [0.0, 0.0, 0.0, 0.0];

  // 所获学分
  double credit = 0.0;

  // 主修成绩，两个数据依次为主修GPA，主修学分
  List<double> majorGpaAndCredit = [0.0, 0.0];

  // 特殊日期
  Map<DateTime, String> specialDates = {};

  // 作业（学在浙大）
  List<Todo> todos = [];

  // 素质拓展记点；Jf 是“记点”。
  double pt2 = 0.0; // 第二课堂记点
  double pt3 = 0.0; // 第三课堂记点
  double pt4 = 0.0; // 第四课堂记点
  bool isPracticeScoresGet = false; // 是否有可展示的二三四课堂记点
  List<PracticeScoreItem> practiceScoreItems = [];
  // 明细来源始终只描述 getSqjl，不与外层正式汇总混用。
  PracticeDataSource practiceDataSource = PracticeDataSource.unavailable;
  PracticeSummarySource practiceSummarySource =
      PracticeSummarySource.unavailable;
  DateTime? practiceUpdatedAt;
  DateTime? practiceDetailsUpdatedAt;
  bool practiceDetailsAvailable = false;
  bool practiceDetailsStale = false;
  bool practiceSummaryStale = false;
  bool? practiceMyPassed;
  bool? practiceLyPassed;

  /// 总记点只由第二、第三、第四课堂三个记点字段组成。
  double get practiceTotalJf => pt2 + pt3 + pt4;

  int get gradedCourseCount {
    return grades.values.fold(0, (p, e) => p + e.length);
  }

  List<Period> get periods {
    return semesters.fold(<Period>[], (p, e) => p + e.periods);
  }

  Semester semesterNamed(String? name) =>
      semesters.firstWhere((s) => s.name == name, orElse: () => thisSemester);

  Semester get thisSemester {
    if (semesters.isEmpty) return Semester('未刷新');
    final now = DateTime.now();
    // 预排课会插到列表头部，也可能没有任何节次。优先真实校历，
    // 未加载校历时 firstDay/lastDay 都退化为 now，不能据此选中预排课。
    for (final sem in semesters) {
      final first = sem.firstDay;
      final last = sem.lastDay;
      if (last.difference(first).inDays > 0 &&
          !now.isBefore(first) &&
          now.isBefore(last.add(const Duration(days: 15)))) {
        return sem;
      }
    }
    final year = now.month >= 9 ? now.year : now.year - 1;
    final term = now.month >= 2 && now.month <= 8 ? '春夏' : '秋冬';
    return semesters.firstWhere(
      (s) => s.name == '$year-${year + 1}$term',
      orElse: () => semesters.first,
    );
  }

  bool get isNearExamWeek {
    var thisSem = thisSemester;
    for (var exam in thisSem.exams) {
      var now = DateTime.now();
      if (now.isAfter(exam.time[0].subtract(const Duration(days: 3))) &&
          now.isBefore(exam.time[0].add(const Duration(days: 3)))) {
        return true;
      }
    }
    return false;
  }

  // 初始化以获取Cookies，并刷新数据
  Future<List<String?>> login({
    RefreshOrigin origin = RefreshOrigin.foreground,
  }) {
    return DiagnosticLogService.instance.runRefresh(
      origin: origin,
      action: () => RefreshCoordinator.run(
        account: username ?? '<unknown>',
        operation: 'login',
        origin: origin,
        refreshId: DiagnosticLogService.instance.currentRefreshId ?? 'unknown',
        action: _loginInternal,
      ),
    );
  }

  Future<List<String?>> _loginInternal() async {
    if (!hasCredentials) {
      return ["未登录"];
    }
    if (username == '3200000000') {
      _spider = MockSpider();
    } else if (!isGrs) {
      _spider = UgrsSpider(username!, password!);
    } else {
      _spider = GrsSpider(username!, password!);
    }
    _spider!.db = _db;
    await ZhiyunService.ensureAccountScope(username);
    var loginErrorMessage = await _spider!.login();
    if (loginErrorMessage.every((e) => e == null)) {
      isLogan = true;
      await _db?.setScholar(this);
    }
    return loginErrorMessage;
  }

  Future<bool> logout() async {
    username = "";
    password = "";
    semesters = [];
    grades = {};
    gpa = [0.0, 0.0, 0.0, 0.0];
    aboardGpa = [0.0, 0.0, 0.0, 0.0];
    credit = 0.0;
    majorGpaAndCredit = [0.0, 0.0];
    pt2 = 0.0;
    pt3 = 0.0;
    pt4 = 0.0;
    isPracticeScoresGet = false;
    practiceScoreItems = [];
    practiceDataSource = PracticeDataSource.unavailable;
    practiceSummarySource = PracticeSummarySource.unavailable;
    practiceUpdatedAt = null;
    practiceDetailsUpdatedAt = null;
    practiceDetailsAvailable = false;
    practiceDetailsStale = false;
    practiceSummaryStale = false;
    practiceMyPassed = null;
    practiceLyPassed = null;
    isLogan = false;
    lastUpdateTimeGrade = DateTime.parse("20010101");
    lastUpdateTimeCourse = DateTime.parse("20010101");
    lastUpdateTimeHomework = DateTime.parse("20010101");
    _spider?.logout();
    await _db?.removeScholar();
    await _db?.removeAllCachedWebPage();
    await ZhiyunService.clearCache();
    return true;
  }

  // 刷新数据
  Future<List<String?>> refresh({
    RefreshOrigin origin = RefreshOrigin.foreground,
    void Function()? onPartialUpdate,
    void Function(List<ModuleFetchStatus> statuses)? onFetchStatus,
    void Function()? onBackgroundYield,
  }) async {
    return DiagnosticLogService.instance.runRefresh(
      origin: origin,
      action: () => RefreshCoordinator.run(
        account: username ?? '<unknown>',
        operation: 'refresh',
        origin: origin,
        refreshId: DiagnosticLogService.instance.currentRefreshId ?? 'unknown',
        action: () async {
          // 从数据库恢复的 Scholar 只有缓存的登录标记，没有可持久化的 Spider
          // 会话。把会话重建纳入完整刷新，启动自动刷新与手动刷新才能共享
          // 同一个 refresh Future。
          if (!isLogan || _spider == null) {
            final loginErrors = await _loginInternal();
            if (loginErrors.any((error) => error != null)) {
              return loginErrors;
            }
          }
          // Workmanager 可能略早于前台 main isolate 启动。后台完成登录后
          // 再检查一次前台租约，避免继续发起整套模块抓取并长期占锁。
          if (origin == RefreshOrigin.background &&
              await RefreshCoordinator.shouldYieldBackground()) {
            DiagnosticLogService.instance.record(
              module: 'refresh',
              operation: 'backgroundYield',
              message: '后台刷新登录完成后检测到活跃前台，已正常让行',
            );
            onBackgroundYield?.call();
            return <String?>[];
          }
          return _refreshInternal(
            onPartialUpdate: onPartialUpdate,
            onFetchStatus: onFetchStatus,
          );
        },
        backgroundYieldResult: () {
          onBackgroundYield?.call();
          return <String?>[];
        },
      ),
    );
  }

  Future<List<String?>> _refreshInternal({
    void Function()? onPartialUpdate,
    void Function(List<ModuleFetchStatus> statuses)? onFetchStatus,
  }) async {
    if (!isLogan) {
      return ["未登录"];
    }
    try {
      // 异步刷新：每完成一部分抓取就先合并进内存并通知界面，
      // 全部完成后仍会走下面的完整合并（含实践学分、时间戳、持久化与报错）
      var useAsyncRefresh =
          onPartialUpdate != null && (_db?.getAsyncRefresh() ?? false);
      // 刷新状态文案：与数据合并解耦，只要有人监听就照常上报各模块进度，
      // 不受异步刷新开关影响；后台刷新两个回调都不传，行为与原来完全一致
      var fetchLabels = _spider?.fetchLabels ?? const <String>[];
      void emitStatuses(List<String?> fetchErrors) {
        if (onFetchStatus == null || fetchLabels.isEmpty) return;
        try {
          var statuses = moduleStatusesFromErrors(fetchErrors, fetchLabels);
          if (statuses.isNotEmpty) onFetchStatus(statuses);
        } catch (e) {
          // 状态上报失败不影响刷新本身
          // ignore: avoid_print
          debugPrint('fetch status error: $e');
        }
      }

      // 起始状态：全部「进行中」（覆盖登录阶段，此时尚无任何任务完成回调）
      if (onFetchStatus != null && fetchLabels.isNotEmpty) {
        onFetchStatus([
          for (var label in fetchLabels)
            ModuleFetchStatus(label, FetchModuleState.pending),
        ]);
      }
      var wantProgress = useAsyncRefresh || onFetchStatus != null;
      return await _spider
              ?.getEverything(
                onProgress: wantProgress
                    ? (partial) {
                        if (useAsyncRefresh) {
                          try {
                            final emptyGuardMessages = _applyFetchResult(
                              partial,
                              partial: true,
                            );
                            // 空课表保护的降级提示写入「课表」槽位后，
                            // 状态上报与“更新于”时间戳都按“课表未成功”处理
                            _injectEmptyGuardMessages(
                              partial.item2,
                              emptyGuardMessages,
                            );
                            // 已成功板块立即打上“更新于”时间戳；
                            // 未完成/失败的板块被 updateLastUpdateTime 的
                            // 关键字守卫（“查询进行中”/“查询出错”）拦下
                            if (partial.item1.every((e) => e == null)) {
                              updateLastUpdateTime(partial.item2);
                            }
                            onPartialUpdate();
                          } catch (e) {
                            // 中间态合并失败不影响整体刷新，最终合并会兜底
                            // ignore: avoid_print
                            debugPrint('partial refresh error: $e');
                          }
                        }
                        emitStatuses(partial.item2);
                      }
                    : null,
              )
              .then((value) async {
                final emptyGuardMessages = _applyFetchResult(value);
                _injectEmptyGuardMessages(value.item2, emptyGuardMessages);
                for (var e in value.item1) {
                  if (e != null) {
                    DiagnosticLogService.instance.record(
                      level: CelechronLogLevel.warning,
                      module: '登录',
                      operation: 'result',
                      message: e,
                    );
                  }
                }
                for (var e in value.item2) {
                  if (e != null) {
                    DiagnosticLogService.instance.record(
                      level: isDegradedRefreshText(e)
                          ? CelechronLogLevel.warning
                          : CelechronLogLevel.error,
                      module: '刷新聚合',
                      operation: 'moduleResult',
                      message: e,
                    );
                  }
                }
                if (value.item1.every((e) => e == null)) {
                  updateLastUpdateTime(value.item2);
                }

                // 终态补发：最后完成的模块不会触发 onProgress，只能在这里定论
                emitStatuses(value.item2);

                await _db?.setScholar(this);
                return value.item2;
              }) ??
          ['未登录'];
    } on Object catch (error, stackTrace) {
      // 网络异常等情况下保留已有数据，不清空
      final exception = exceptionFrom(
        error,
        context: '刷新聚合',
        stackTrace: stackTrace,
      );
      return [exception.toString()];
    }
  }

  // 把一次抓取结果合并进当前对象。partial 为 true 表示异步刷新的中间态：
  // 空数据、有报错或尚未抓完的部分会被 setScholar 的守卫拦下，保留原值；
  // 实践学分成功与否要等全部抓完才能判定，中间态一律保持不变。
  // 返回空课表保护触发的降级提示（通常为空或一条），由调用方注入抓取错误列表。
  List<String> _applyFetchResult(
    EverythingTuple value, {
    bool partial = false,
  }) {
    final emptyGuardMessages = <String>[];
    final tempGrades = <String, List<Grade>>{};
    final courseIdMappingList =
        Get.isRegistered<OptionController>(tag: 'optionController')
        ? Get.find<OptionController>(
            tag: 'optionController',
          ).courseIdMappingList
        : (Get.isRegistered<Option>(tag: 'option')
              ? Get.find<Option>(tag: 'option').courseIdMappingList
              : const <CourseIdMap>[]);
    final courseIdMappingMap = {
      for (final mapping in courseIdMappingList) mapping.id1: mapping.id2,
    };
    for (final grade in value.item4) {
      try {
        final matchClass = RegExp(r'(\(.*\)-(.*?))-.*').firstMatch(grade.id);
        if (matchClass == null && grade.id.length < 22) {
          throw const FormatException('成绩课程编号长度不足');
        }
        var key = matchClass?.group(2) ?? grade.id.substring(14, 22);
        if (key.startsWith('PPAE') || key.startsWith('401')) {
          key = matchClass?.group(1) ?? grade.id.substring(0, 22);
        }
        key = courseIdMappingMap[key] ?? key;
        tempGrades.putIfAbsent(key, () => <Grade>[]).add(grade);
      } on Object catch (error, stackTrace) {
        if (kDebugMode) {
          debugPrint(
            '跳过无法归类的成绩 ${grade.id}：${error.runtimeType}: $error\n$stackTrace',
          );
        }
      }
    }

    PracticeScoreSnapshot? tempPracticeSnapshot;
    if (!partial && _spider is UgrsSpider && !isGrs) {
      tempPracticeSnapshot = (_spider as UgrsSpider).practiceSnapshot;
    }

    setScholar(
      value.item2,
      value.item3,
      tempGrades,
      value.item5,
      value.item6,
      value.item7,
      tempPracticeSnapshot,
      emptyGuardMessages: emptyGuardMessages,
    );

    // 保研成绩，只取第一次
    var netGrades = grades.values.map((e) => e.first);
    if (netGrades.isNotEmpty) {
      gpa = GpaHelper.calculateGpa(netGrades).item1;
    }
    // 出国成绩，取最高的一次
    var aboardNetGrades = grades.values.map((e) {
      e.sort((a, b) => a.hundredPoint.compareTo(b.hundredPoint));
      return e.last;
    });
    if (aboardNetGrades.isNotEmpty) {
      var result = GpaHelper.calculateGpa(aboardNetGrades);
      aboardGpa = result.item1;
      // 所获学分，不包括挂科的。
      credit = result.item2;
    } else {
      credit = 0.0;
    }
    return emptyGuardMessages;
  }

  void updateLastUpdateTime(List<String?> errorMessage) {
    var errorItems = ["成绩", "课表", "作业"];
    var errorResult = [false, false, false];

    for (int i = 0; i < errorItems.length; i++) {
      for (var e in errorMessage) {
        if (e != null && e.contains(errorItems[i])) {
          errorResult[i] = true;
          break;
        }
      }
    }
    if (!errorResult[0]) {
      lastUpdateTimeGrade = DateTime.now();
    }
    if (!errorResult[1]) {
      lastUpdateTimeCourse = DateTime.now();
    }
    if (!errorResult[2]) {
      lastUpdateTimeHomework = DateTime.now();
    }
  }

  void setScholar(
    List<String?> errorMessage,
    List<Semester> tempSemesters,
    Map<String, List<Grade>> tempGrades,
    List<double> tempMajorGpaAndCredit,
    Map<DateTime, String> tempSpecialDates,
    List<Todo> tempTodos,
    PracticeScoreSnapshot? tempPracticeSnapshot, {
    List<String>? emptyGuardMessages,
  }) {
    // 各模块独立降级：某一来源失败时保留该模块旧数据，不阻断其它成功结果。
    var errorItems = ["成绩", "主修", "课表", "作业", "实践"];
    var errorResult = [false, false, false, false, false];

    for (int i = 0; i < errorItems.length; i++) {
      for (var e in errorMessage) {
        if (e != null &&
            !isDegradedRefreshText(e) &&
            e.contains(errorItems[i])) {
          errorResult[i] = true;
          break;
        }
      }
    }

    if (tempSpecialDates.isNotEmpty) {
      specialDates = tempSpecialDates;
    }
    if (errorResult[0] == false && tempGrades.isNotEmpty) {
      grades = tempGrades;
    }
    if (errorResult[1] == false && tempMajorGpaAndCredit.isNotEmpty) {
      majorGpaAndCredit = tempMajorGpaAndCredit;
    }
    if (errorResult[2] == false && tempSemesters.isNotEmpty) {
      semesters = _guardSemestersAgainstEmpty(
        tempSemesters,
        emptyGuardMessages,
      );
    } else if (tempSemesters.isNotEmpty) {
      // 降级刷新只合并可用片段，避免不完整新对象覆盖已有课表明细。
      for (final incoming in tempSemesters) {
        final existingIndex = semesters.indexWhere(
          (semester) => semester.name == incoming.name,
        );
        if (existingIndex < 0) {
          semesters.add(incoming);
        } else {
          semesters[existingIndex].mergePartialFrom(incoming);
        }
      }
      semesters.sort((a, b) => b.name.compareTo(a.name));
    }
    if (errorResult[3] == false) {
      todos = tempTodos;
    }
    if (tempPracticeSnapshot != null) {
      // 详情仍只采用 getSqjl；汇总独立采用 getMyInfo 的三级回退结果。
      final snapshot = tempPracticeSnapshot;
      if (snapshot.detailsAvailable) {
        practiceScoreItems = List<PracticeScoreItem>.from(snapshot.items);
        practiceDataSource = snapshot.source;
        practiceDetailsUpdatedAt = snapshot.updatedAt;
        practiceDetailsAvailable = true;
        practiceDetailsStale = snapshot.stale;
      } else if (snapshot.source == PracticeDataSource.unavailable) {
        // getSqjl 失败不能清空上一次成功明细。
        practiceDetailsAvailable = practiceScoreItems.isNotEmpty;
        practiceDetailsStale = true;
      }

      final summary = snapshot.summary;
      if (summary != null) {
        isPracticeScoresGet = true;
        practiceSummarySource = summary.source;
        practiceUpdatedAt = summary.updatedAt;
        practiceSummaryStale = summary.stale;
        practiceMyPassed = summary.myPassed;
        practiceLyPassed = summary.lyPassed;
        pt2 = summary.dektJf;
        pt3 = summary.dsktJf;
        pt4 = summary.dsiktJf;
      }
    }
  }

  /// 空课表保护：空数据不覆盖缓存。
  ///
  /// 教务网在选课期、限频或页面结构变化时可能对课表查询返回 200 + 空数据，
  /// 抓取流程不报错，但拼出的学期会缺失全部课程安排，甚至被当作空学期整段
  /// 丢弃（见上游 issue #174/#131/#129）。这里在整表替换前逐学期核对：
  /// - 新结果里某学期完全没有课程安排，而本地缓存有 → 沿用缓存对象，
  ///   并用 mergePartialFrom 吸收新结果里的成绩/考试等增量（只增不删）；
  /// - 新结果整段缺失某学期，而本地缓存有课 → 原样补回缓存对象。
  /// 全部退课导致的合法清空极为罕见，宁可短暂显示旧课表也不能清空用户课表。
  /// 触发时向 [emptyGuardMessages] 写入降级文案，由刷新链路注入「课表」槽位。
  List<Semester> _guardSemestersAgainstEmpty(
    List<Semester> incoming,
    List<String>? emptyGuardMessages,
  ) {
    if (semesters.isEmpty) return incoming;
    var kept = 0;
    var restored = 0;
    final guarded = <Semester>[];
    final incomingNames = incoming.map((e) => e.name).toSet();
    for (final cached in semesters) {
      if (cached.sessions.isNotEmpty && !incomingNames.contains(cached.name)) {
        guarded.add(cached);
        restored++;
      }
    }
    for (final fresh in incoming) {
      if (fresh.sessions.isEmpty) {
        Semester? cached;
        for (final e in semesters) {
          if (e.name == fresh.name) {
            cached = e;
            break;
          }
        }
        if (cached != null && cached.sessions.isNotEmpty) {
          cached.mergePartialFrom(fresh);
          guarded.add(cached);
          kept++;
          continue;
        }
      }
      guarded.add(fresh);
    }
    if (kept == 0 && restored == 0) {
      return incoming;
    }
    final parts = <String>[
      if (kept > 0) '$kept 个学期沿用本地课表',
      if (restored > 0) '$restored 个学期已从本地缓存补回',
    ];
    emptyGuardMessages?.add(
      degradedRefreshText('课表：教务网未返回课程数据，为防清空已保留缓存（${parts.join('，')}）'),
    );
    guarded.sort((a, b) => b.name.compareTo(a.name));
    return guarded;
  }

  /// 把空课表保护的降级提示写入抓取错误列表的「课表」槽位。
  /// moduleStatusesFromErrors 要求错误列表与 fetchLabels 等长，因此只覆盖不追加；
  /// 仅当槽位原本是“成功”（null）时写入，已有错误/降级文本时保留原始信息。
  void _injectEmptyGuardMessages(List<String?> errors, List<String> messages) {
    if (messages.isEmpty) return;
    final labels = _spider?.fetchLabels ?? const <String>[];
    final index = labels.indexOf('课表');
    if (index < 0 || index >= errors.length) return;
    if (errors[index] == null) {
      errors[index] = messages.first;
    }
  }

  Map<String, dynamic> toJson() {
    return {
      'semesters': semesters,
      'grades': grades,
      'gpa': gpa,
      'aboardGpa': aboardGpa,
      'credit': credit,
      'majorGpaAndCredit': majorGpaAndCredit,
      'specialDates': specialDates.map(
        (k, v) => MapEntry(k.toIso8601String(), v),
      ),
      'lastUpdateTimeGrade': lastUpdateTimeGrade.toIso8601String(),
      'lastUpdateTimeCourse': lastUpdateTimeCourse.toIso8601String(),
      'lastUpdateTimeHomework': lastUpdateTimeHomework.toIso8601String(),
      'todos': todos,
      'pt2': pt2,
      'pt3': pt3,
      'pt4': pt4,
      'isPracticeScoresGet': isPracticeScoresGet,
      'practiceScoreItems': practiceScoreItems
          .map((item) => item.toJson())
          .toList(),
      'practiceDataSource': practiceDataSource.name,
      'practiceSummarySource': practiceSummarySource.name,
      'practiceUpdatedAt': practiceUpdatedAt?.toIso8601String(),
      'practiceDetailsUpdatedAt': practiceDetailsUpdatedAt?.toIso8601String(),
      'practiceDetailsAvailable': practiceDetailsAvailable,
      'practiceDetailsStale': practiceDetailsStale,
      'practiceSummaryStale': practiceSummaryStale,
      'practiceMyPassed': practiceMyPassed,
      'practiceLyPassed': practiceLyPassed,
    };
  }

  Future<void> recalculateGpa() async {
    grades = grades.values.expand((e) => e).fold(<String, List<Grade>>{}, (
      p,
      e,
    ) {
      // 体育课
      var matchClass = RegExp(r'(\(.*\)-(.*?))-.*').firstMatch(e.id);
      var key = matchClass?.group(2) ?? e.id.substring(14, 22);
      if (key.startsWith('PPAE') || key.startsWith('401')) {
        key = matchClass?.group(1) ?? e.id.substring(0, 22);
      }
      var courseIdMappingList =
          Get.isRegistered<OptionController>(tag: 'optionController')
          ? Get.find<OptionController>(
              tag: 'optionController',
            ).courseIdMappingList
          : (Get.isRegistered<Option>(tag: 'option')
                ? Get.find<Option>(tag: 'option').courseIdMappingList
                : const <CourseIdMap>[]);
      var courseIdMappingMap = {
        for (var e in courseIdMappingList) e.id1: e.id2,
      };
      if (courseIdMappingMap.containsKey(key)) {
        key = courseIdMappingMap[key]!;
      }
      p.putIfAbsent(key, () => <Grade>[]).add(e);
      return p;
    });

    // 保研成绩，只取第一次
    var netGrades = grades.values.map((e) => e.first);
    if (netGrades.isNotEmpty) {
      gpa = GpaHelper.calculateGpa(netGrades).item1;
    }
    // 出国成绩，取最高的一次
    var aboardNetGrades = grades.values.map((e) {
      e.sort((a, b) => a.hundredPoint.compareTo(b.hundredPoint));
      return e.last;
    });
    if (aboardNetGrades.isNotEmpty) {
      var result = GpaHelper.calculateGpa(aboardNetGrades);
      aboardGpa = result.item1;
      // 所获学分，不包括挂科的。
      credit = result.item2;
    } else {
      credit = 0.0;
    }

    await _db?.setScholar(this);
  }

  Scholar.fromJson(Map<String, dynamic> json) {
    username = asString(json['username']); // <=0.2.6 Compatibility
    password = asString(json['password']); // <=0.2.6 Compatibility

    semesters = [];
    for (final rawSemester in asDynamicList(json['semesters']) ?? const []) {
      final semesterMap = asStringMap(rawSemester);
      if (semesterMap == null) continue;
      try {
        semesters.add(Semester.fromJson(semesterMap));
      } on Object catch (error, stackTrace) {
        if (kDebugMode) {
          debugPrint('跳过损坏的本地学期数据：${error.runtimeType}: $error\n$stackTrace');
        }
      }
    }

    grades = {};
    final rawGrades = asStringMap(json['grades']) ?? const {};
    for (final entry in rawGrades.entries) {
      final parsedGrades = <Grade>[];
      for (final rawGrade in asDynamicList(entry.value) ?? const []) {
        final gradeMap = asStringMap(rawGrade);
        if (gradeMap == null) continue;
        try {
          final grade = Grade.fromJson(gradeMap);
          if (grade.id.isNotEmpty) parsedGrades.add(grade);
        } on Object catch (error, stackTrace) {
          if (kDebugMode) {
            debugPrint('跳过损坏的本地成绩数据：${error.runtimeType}: $error\n$stackTrace');
          }
        }
      }
      if (parsedGrades.isNotEmpty) grades[entry.key] = parsedGrades;
    }

    List<double> numberList(Object? value, int expectedLength) {
      final parsed = (asDynamicList(value) ?? const [])
          .map(asDouble)
          .whereType<double>()
          .toList();
      if (expectedLength == 4 && parsed.length == 3) {
        parsed.insert(2, 0.0);
      }
      return parsed.length == expectedLength
          ? parsed
          : List<double>.filled(expectedLength, 0.0);
    }

    gpa = numberList(json['gpa'], 4);
    aboardGpa = numberList(json['aboardGpa'], 4);
    credit = asDouble(json['credit']) ?? 0.0;
    majorGpaAndCredit = numberList(json['majorGpaAndCredit'], 2);

    specialDates = {};
    for (final entry
        in (asStringMap(json['specialDates']) ?? const {}).entries) {
      final date = asDateTime(entry.key);
      final description = asString(entry.value);
      if (date != null && description != null) {
        specialDates[date] = description;
      }
    }
    lastUpdateTimeGrade =
        asDateTime(json['lastUpdateTimeGrade']) ?? DateTime(2001);
    lastUpdateTimeCourse =
        asDateTime(json['lastUpdateTimeCourse']) ?? DateTime(2001);
    lastUpdateTimeHomework =
        asDateTime(json['lastUpdateTimeHomework']) ?? DateTime(2001);

    todos = [];
    for (final rawTodo in asDynamicList(json['todos']) ?? const []) {
      final todoMap = asStringMap(rawTodo);
      if (todoMap == null) continue;
      try {
        final todo = Todo.fromJson(todoMap);
        if (todo.id.isNotEmpty) todos.add(todo);
      } on Object catch (error, stackTrace) {
        if (kDebugMode) {
          debugPrint('跳过损坏的本地作业数据：${error.runtimeType}: $error\n$stackTrace');
        }
      }
    }
    pt2 = asDouble(json['pt2']) ?? 0.0;
    pt3 = asDouble(json['pt3']) ?? 0.0;
    pt4 = asDouble(json['pt4']) ?? 0.0;
    isPracticeScoresGet = asBool(json['isPracticeScoresGet']) ?? false;
    // 字段是否存在用于区分旧版缓存与“新版缓存但项目为空”。
    final hasPracticeItemsField = json.containsKey('practiceScoreItems');
    practiceScoreItems = [];
    for (final rawItem
        in asDynamicList(json['practiceScoreItems']) ?? const []) {
      final itemMap = asStringMap(rawItem);
      if (itemMap == null) continue;
      try {
        final item = PracticeScoreItem.fromJson(itemMap);
        if (!item.deleted) practiceScoreItems.add(item);
      } on Object catch (error, stackTrace) {
        if (kDebugMode) {
          debugPrint('跳过损坏的本地实践项目数据：${error.runtimeType}: $error\n$stackTrace');
        }
      }
    }
    practiceDataSource = PracticeDataSource.fromJson(
      json['practiceDataSource'],
    );
    final hasPracticeSummarySource = json.containsKey('practiceSummarySource');
    practiceSummarySource = PracticeSummarySource.fromJson(
      json['practiceSummarySource'],
    );
    practiceUpdatedAt = asDateTime(json['practiceUpdatedAt'])?.toLocal();
    practiceDetailsUpdatedAt =
        asDateTime(json['practiceDetailsUpdatedAt'])?.toLocal() ??
        practiceUpdatedAt;
    practiceDetailsAvailable =
        asBool(json['practiceDetailsAvailable']) ??
        (hasPracticeItemsField && practiceScoreItems.isNotEmpty);
    practiceDetailsStale = asBool(json['practiceDetailsStale']) ?? false;
    practiceSummaryStale =
        asBool(json['practiceSummaryStale']) ?? hasPracticeSummarySource;
    practiceMyPassed = asBool(json['practiceMyPassed']);
    practiceLyPassed = asBool(json['practiceLyPassed']);
    if (!json.containsKey('practiceDataSource') && isPracticeScoresGet) {
      // 旧版本只保存教务网汇总，因此恢复为无明细且过期的兼容来源。
      practiceDataSource = PracticeDataSource.zdbkCache;
      practiceDetailsAvailable = false;
      practiceDetailsStale = true;
    }
    if (!hasPracticeSummarySource &&
        hasPracticeItemsField &&
        practiceDetailsAvailable) {
      // 旧版有明细时，其外层总分原本就是 getSqjl 项目合计。
      final totals = PracticeScoreItem.approvedTotals(practiceScoreItems);
      pt2 = totals[1] ?? 0;
      pt3 = totals[2] ?? 0;
      pt4 = totals[3] ?? 0;
      practiceSummarySource = PracticeSummarySource.calculatedFromSqjl;
      practiceSummaryStale = true;
    } else if (!hasPracticeSummarySource && isPracticeScoresGet) {
      practiceSummarySource = PracticeSummarySource.legacyPersisted;
      practiceSummaryStale = true;
    } else if (practiceSummarySource == PracticeSummarySource.networkMyInfo) {
      // 从 Scholar 持久化恢复后已不是本次网络结果，按缓存语义展示。
      practiceSummarySource = PracticeSummarySource.cachedMyInfo;
      practiceSummaryStale = true;
    }
    isLogan = true;
  }

  /// 确保后台 Spider 会话已初始化且登录态有效（支持由缓存恢复后的按需连接）
  Future<bool> ensureSession() async {
    if (!isLogan || username == null || password == null) return false;
    if (_spider == null) {
      final loginErrors = await _loginInternal();
      // 只要统一身份认证（CAS SSO）未报致命错误（第 0 项为空），即代表主账号鉴权成功
      if (loginErrors.isNotEmpty && loginErrors.first != null) {
        return false;
      }
    }
    return _spider != null;
  }

  /// 尝试从教务网（ZDBK）及 ETA 平台主动拉取用户主修专业/大类名称
  Future<String?> fetchStudentMajor() async {
    final ok = await ensureSession();
    if (!ok) return null;
    if (_spider is UgrsSpider) {
      final spider = _spider as UgrsSpider;
      try {
        final res = await spider.zdbk.getStudentMajor(
          spider.httpClient,
          studentId: username,
        );
        if (res.item2 != null && res.item2!.trim().isNotEmpty) {
          return res.item2!.trim();
        }
      } catch (e) {
        if (kDebugMode) {
          debugPrint('fetchStudentMajor 初次尝试失败: $e');
        }
      }

      // 若初次未能获得专业，尝试全量重登一次教务网再试
      try {
        await _loginInternal();
        final retryRes = await spider.zdbk.getStudentMajor(
          spider.httpClient,
          studentId: username,
        );
        if (retryRes.item2 != null && retryRes.item2!.trim().isNotEmpty) {
          return retryRes.item2!.trim();
        }
      } catch (e) {
        if (kDebugMode) {
          debugPrint('fetchStudentMajor 重登重试失败: $e');
        }
      }
    }
    return null;
  }

  /// 依据专业名称从教务网培养方案管理系统（pyfagl）拉取官方培养方案与学分要求
  Future<TrainingPlanInfo?> fetchTrainingPlan(
    String majorName, {
    String? grade,
  }) async {
    final ok = await ensureSession();
    if (!ok) return null;
    if (_spider is UgrsSpider) {
      final spider = _spider as UgrsSpider;
      final targetGrade = grade ?? Zdbk.inferGradeFromStudentId(username);
      try {
        final res = await spider.zdbk.getTrainingPlanForMajor(
          spider.httpClient,
          majorName,
          studentId: username,
          grade: targetGrade,
        );
        if (res.item2 != null) {
          return res.item2;
        }
      } catch (e) {
        if (kDebugMode) {
          debugPrint('fetchTrainingPlan 失败: $e');
        }
        try {
          await _loginInternal();
          final retryRes = await spider.zdbk.getTrainingPlanForMajor(
            spider.httpClient,
            majorName,
            studentId: username,
            grade: targetGrade,
          );
          if (retryRes.item2 != null) {
            return retryRes.item2;
          }
        } catch (_) {}
      }
    }
    return null;
  }

  /// 获取学生学籍画像（优先缓存；refresh=true 或缓存缺失时从教务网拉取并推导年级/行政班/学院）
  Future<StudentProfile?> fetchStudentProfile({bool refresh = false}) async {
    if (!refresh) {
      final cached = _db?.getCachedWebPage('zdbk_student_info');
      if (cached != null && cached.trim().startsWith('{')) {
        try {
          final parsed = StudentProfile.fromJson(
            jsonDecode(cached) as Map<String, dynamic>,
          );
          if (!parsed.isEmpty) return parsed;
        } catch (_) {}
      }
    }
    if (refresh || _spider == null) {
      final ok = await ensureSession();
      if (ok && _spider is UgrsSpider) {
        final spider = _spider as UgrsSpider;
        try {
          final res = await spider.zdbk.fetchStudentProfileMap(
            spider.httpClient,
            studentId: username,
          );
          if (res.item2.isNotEmpty) {
            final p = StudentProfile.fromJson(res.item2);
            if (!p.isEmpty) return p;
          }
        } catch (e) {
          if (kDebugMode) {
            debugPrint('fetchStudentProfile failed: $e');
          }
        }
      }
    }
    final majorCached = _db?.getCachedWebPage('zdbk_user_major')?.trim() ?? '';
    final idGrade = Zdbk.inferGradeFromStudentId(username) ?? '';
    if (majorCached.isNotEmpty || (username?.isNotEmpty ?? false)) {
      return StudentProfile(
        studentId: username ?? '',
        majorName: majorCached,
        grade: idGrade,
      );
    }
    return null;
  }

  /// 全量拉取教务系统培养方案目录（携带详细错误文本与本地缓存兜底）
  Future<Tuple<String?, List<PlanSummary>>> fetchPlanCatalogWithError({
    bool refresh = false,
  }) async {
    List<PlanSummary> parseCachedCatalog() {
      final cached = _db?.getCachedWebPage('zdbk_training_plans');
      if (cached == null || cached.trim().isEmpty) return const [];
      try {
        final decoded = jsonDecode(cached);
        final raw = decoded is Map ? decoded['items'] : decoded;
        if (raw is! List) return const [];
        return raw
            .whereType<Map>()
            .map((e) {
              final map = <String, dynamic>{};
              e.forEach((k, v) => map[k.toString()] = v);
              return PlanSummary.fromJson(map);
            })
            .where((p) => p.zymc.isNotEmpty || p.id.isNotEmpty)
            .toList();
      } catch (_) {
        return const [];
      }
    }

    if (!refresh) {
      final cached = parseCachedCatalog();
      if (cached.isNotEmpty) return Tuple(null, cached);
    }

    final ok = await ensureSession();
    if (!ok) {
      final cached = parseCachedCatalog();
      return Tuple('教务网尚未登录或会话已失效，请检查网络或重新登录学号', cached);
    }
    if (_spider is UgrsSpider) {
      final spider = _spider as UgrsSpider;
      try {
        final res = await spider.zdbk.getTrainingPlans(
          spider.httpClient,
          studentId: username,
        );
        final rawList = res.item2;
        if (rawList.isNotEmpty) {
          return Tuple(
            null,
            rawList.map((m) => PlanSummary.fromJson(m)).toList(),
          );
        }
        final cached = parseCachedCatalog();
        final errText = res.item1 != null
            ? shortErrorText(res.item1!)
            : '教务网返回的培养方案列表为空';
        return Tuple(errText, cached);
      } catch (e) {
        final cached = parseCachedCatalog();
        return Tuple('同步培养方案失败: $e', cached);
      }
    }
    return Tuple('当前账号非本科生教务会话，暂不支持培养方案同步', const []);
  }

  /// 全量拉取教务系统培养方案目录（~3000 条），支持客户端多层级语义打分匹配
  Future<List<PlanSummary>> fetchPlanCatalog() async {
    final res = await fetchPlanCatalogWithError();
    return res.item2;
  }

  /// 下载培养方案官方 PDF 字节（对应 Compass pyfayl_cxPyfaylPdf.html）
  Future<Tuple<String?, Uint8List?>> fetchPlanPdf(PlanSummary plan) async {
    final ok = await ensureSession();
    if (!ok) {
      return Tuple('教务网尚未登录或会话已失效', null);
    }
    if (_spider is! UgrsSpider) {
      return Tuple('当前账号非本科生教务会话', null);
    }
    final spider = _spider as UgrsSpider;
    String? lastErr;
    for (final candidateId in [plan.jxjhh.trim(), plan.id.trim()]) {
      if (candidateId.isEmpty) continue;
      final res = await spider.zdbk.fetchPlanPdf(
        spider.httpClient,
        candidateId,
        studentId: username,
      );
      if (res.item2 != null && res.item2!.isNotEmpty) {
        return Tuple(null, res.item2);
      }
      if (res.item1 != null) {
        lastErr = shortErrorText(res.item1!);
      }
    }
    return Tuple(lastErr ?? '教务网未返回该方案 PDF 文件', null);
  }

  /// 获取培养方案课程明细（best-effort）
  Future<List<Map<String, dynamic>>> fetchPlanCourseTable(
    PlanSummary plan,
  ) async {
    final ok = await ensureSession();
    if (!ok || _spider is! UgrsSpider) return const [];
    final spider = _spider as UgrsSpider;
    return spider.zdbk.fetchPlanCourseTable(
      spider.httpClient,
      jxjhh: plan.jxjhh,
      pyfaxxId: plan.id,
      studentId: username,
    );
  }

  /// 从素质拓展平台单独刷新第二/三/四课堂记点，并与本地持久化及看板保持同步
  Future<bool> refreshPracticeScores() async {
    final ok = await ensureSession();
    if (!ok || _spider is! UgrsSpider || isGrs) return false;
    final snapshot = await (_spider as UgrsSpider).refreshPracticeOnly();
    if (snapshot == null || !snapshot.hasAnyData) return false;
    if (snapshot.detailsAvailable) {
      practiceScoreItems = List<PracticeScoreItem>.from(snapshot.items);
      practiceDataSource = snapshot.source;
      practiceDetailsUpdatedAt = snapshot.updatedAt;
      practiceDetailsAvailable = true;
      practiceDetailsStale = snapshot.stale;
    }
    final summary = snapshot.summary;
    if (summary != null) {
      isPracticeScoresGet = true;
      practiceSummarySource = summary.source;
      practiceUpdatedAt = summary.updatedAt;
      practiceSummaryStale = summary.stale;
      practiceMyPassed = summary.myPassed;
      practiceLyPassed = summary.lyPassed;
      pt2 = summary.dektJf;
      pt3 = summary.dsktJf;
      pt4 = summary.dsiktJf;
    }
    await _db?.setScholar(this);
    return summary != null || snapshot.detailsAvailable;
  }
}
