import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:celechron/database/database_helper.dart';
import 'package:celechron/http/zjuServices/courses.dart';
import 'package:celechron/http/zjuServices/network_defense.dart';
import 'package:celechron/model/option.dart';
import 'package:celechron/model/scholar.dart';
import 'package:celechron/model/task.dart';
import 'package:celechron/services/ohos_native_service.dart';
import 'package:celechron/services/todo_task_sync.dart';

class TaskController extends GetxController with WidgetsBindingObserver {
  final taskList = Get.find<RxList<Task>>(tag: 'taskList');
  final taskListLastUpdate = Get.find<Rx<DateTime>>(tag: 'taskListLastUpdate');
  final _db = Get.find<DatabaseHelper>(tag: 'db');
  Timer? _timer;
  DateTime? _lastDdlReminderCheck;
  bool _isForeground = true;

  final lastChangeIsHomeworkOnly = false.obs;
  final isRefreshingHomework = false.obs;

  List<Task> get todoHomeworkList => taskList
      .where((element) => (element.type == TaskType.homework &&
          (element.status == TaskStatus.running ||
              element.status == TaskStatus.suspended ||
              element.status == TaskStatus.failed)))
      .toList();

  List<Task> get todoDeadlineList => taskList
      .where((element) => (element.type == TaskType.deadline &&
          (element.status == TaskStatus.running ||
              element.status == TaskStatus.suspended ||
              element.status == TaskStatus.failed)))
      .toList();

  List<Task> get doneDeadlineList => taskList
      .where((element) => ((element.type == TaskType.deadline ||
              element.type == TaskType.homework) &&
          element.status == TaskStatus.completed))
      .toList();

  List<Task> get fixedDeadlineList =>
      taskList.where((element) => (element.type == TaskType.fixed)).toList();

  @override
  void onInit() {
    super.onInit();
    WidgetsBinding.instance.addObserver(this);
    updateDeadlineList();
    _checkDdlReminders();
    _scheduleNextTick();
  }

  @override
  void onClose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _timer = null;
    super.onClose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _isForeground = true;
      updateDeadlineList();
      _checkDdlReminders();
      _scheduleNextTick();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _isForeground = false;
      _timer?.cancel();
      _timer = null;
    }
  }

  /// 按最近即将到期任务动态调度下一次刷新（1s ~ 30s），避免无到期任务时每秒空转。
  void _scheduleNextTick() {
    _timer?.cancel();
    _timer = null;
    if (!_isForeground) return;

    final now = DateTime.now();
    var delay = const Duration(seconds: 30);
    for (final task in taskList) {
      final isActive =
          (task.type == TaskType.deadline ||
              task.type == TaskType.homework ||
              task.type == TaskType.fixed) &&
          task.status != TaskStatus.completed &&
          task.status != TaskStatus.deleted &&
          task.status != TaskStatus.outdated;
      if (!isActive) continue;
      final remaining = task.endTime.difference(now);
      if (remaining <= Duration.zero) {
        delay = const Duration(seconds: 1);
        break;
      }
      if (remaining < delay) {
        delay = remaining;
      }
    }
    if (delay < const Duration(seconds: 1)) {
      delay = const Duration(seconds: 1);
    }

    _timer = Timer(delay, () {
      if (!_isForeground) return;
      updateDeadlineList();
      _checkDdlReminders();
      _scheduleNextTick();
    });
  }

  Future<void> saveDeadlineListToDb() async {
    await _db.setTaskList(taskList);
    await _db.setTaskListUpdateTime(taskListLastUpdate.value);
  }

  void loadDeadlineListLastUpdate() {
    taskListLastUpdate.value = _db.getTaskListUpdateTime();
  }

  void updateDeadlineListTime() {
    taskListLastUpdate.value = DateTime.now();
    // 所有改字段不改列表结构的用户操作（标记完成、暂停/继续等）都经过这里，即时落盘
    saveDeadlineListToDb();
    _scheduleNextTick();
  }

  /// 刷新任务状态（过期判定、固定日程滚动等）。返回是否有数据变化。
  /// 只在真正有变化时执行 RxList 操作和写库，避免每秒空转通知 UI、全量写 Hive。
  bool updateDeadlineList() {
    var changed = false;

    if (taskList.any((element) => element.status == TaskStatus.deleted)) {
      taskList.removeWhere((element) => element.status == TaskStatus.deleted);
      changed = true;
    }

    Set<String> existingUid = {};
    List<Task> newDeadlineList = [];
    for (var deadline in taskList) {
      final oldStatus = deadline.status;
      final oldEndTime = deadline.endTime;
      deadline.refreshStatus();
      if (deadline.type == TaskType.deadline) {
        if (deadline.timeSpent >= deadline.timeNeeded) {
          deadline.status = TaskStatus.completed;
          if (deadline.repeatType != TaskRepeatType.norepeat) {
            Task temp = deadline.copyWith(
              repeatType: TaskRepeatType.norepeat,
              fromUid: deadline.uid,
            );
            if (deadline.setToNextPeriod()) {
              temp.genUid();
              newDeadlineList.add(temp);
            }
          }
        } else if (deadline.status != TaskStatus.completed &&
            deadline.endTime.isBefore(DateTime.now())) {
          if (deadline.repeatType != TaskRepeatType.norepeat) {
            while (deadline.endTime.isBefore(DateTime.now()) &&
                deadline.status != TaskStatus.outdated) {
              Task temp = deadline.copyWith(
                status: TaskStatus.failed,
                repeatType: TaskRepeatType.norepeat,
                fromUid: deadline.uid,
              );
              if (deadline.setToNextPeriod()) {
                temp.genUid();
                newDeadlineList.add(temp);
              } else {
                deadline.status = TaskStatus.failed;
                break;
              }
            }
          } else {
            deadline.status = TaskStatus.failed;
          }
        }
      } else if (deadline.type == TaskType.fixed) {
        deadline.refreshStatus();
        existingUid.add(deadline.uid);
        while (deadline.endTime.isBefore(DateTime.now()) &&
            deadline.status != TaskStatus.outdated) {
          Task temp = deadline.copyWith(
            summary: '${deadline.summary}（过去日程）',
            type: TaskType.fixedlegacy,
            repeatType: TaskRepeatType.norepeat,
            fromUid: deadline.uid,
          );
          if (deadline.setToNextPeriod()) {
            temp.genUid();
            newDeadlineList.add(temp);
          } else {
            break;
          }
        }
      }
      if (deadline.status != oldStatus || deadline.endTime != oldEndTime) {
        changed = true;
      }
    }
    if (newDeadlineList.isNotEmpty) {
      taskList.addAll(newDeadlineList);
      changed = true;
    }
    if (taskList.any((element) =>
        element.type == TaskType.fixedlegacy &&
        !existingUid.contains(element.fromUid))) {
      taskList.removeWhere((element) =>
          element.type == TaskType.fixedlegacy &&
          !existingUid.contains(element.fromUid));
      changed = true;
    }

    // 视图可能直接 taskList.add 了新任务或改了 endTime，用顺序守卫兜底
    if (!changed) {
      changed = !_isSortedByEndTime();
    }

    if (changed) {
      // sort 无条件通知，兼作纯状态翻转（无 RxList 结构操作）时的 UI 通知
      taskList.sort((a, b) => a.endTime.compareTo(b.endTime));
      saveDeadlineListToDb();
    }
    return changed;
  }

  bool _isSortedByEndTime() {
    for (var i = 1; i < taskList.length; i++) {
      if (taskList[i - 1].endTime.isAfter(taskList[i].endTime)) {
        return false;
      }
    }
    return true;
  }

  void removeCompletedDeadline(context) {
    taskList.removeWhere((element) =>
        (element.type == TaskType.deadline ||
            element.type == TaskType.homework) &&
        element.status == TaskStatus.completed);
    saveDeadlineListToDb();
  }

  void removeFailedDeadline(context) {
    taskList.removeWhere((element) =>
        (element.type == TaskType.deadline ||
            element.type == TaskType.homework) &&
        element.status == TaskStatus.failed);
    saveDeadlineListToDb();
  }

  int suspendAllDeadline(context) {
    int count = 0;
    for (var x in taskList) {
      if (x.type == TaskType.deadline && x.status == TaskStatus.running) {
        x.status = TaskStatus.suspended;
        count++;
      }
    }
    return count;
  }

  int continueAllDeadline(context) {
    int count = 0;
    for (var x in taskList) {
      if (x.type == TaskType.deadline && x.status == TaskStatus.suspended) {
        x.status = TaskStatus.running;
        count++;
      }
    }
    return count;
  }

  void _checkDdlReminders() {
    final now = DateTime.now();
    if (_lastDdlReminderCheck != null &&
        now.difference(_lastDdlReminderCheck!).inSeconds < 60) {
      return;
    }
    _lastDdlReminderCheck = now;

    try {
      bool pushEnabled = true;
      if (Get.isRegistered<Option>(tag: 'option')) {
        pushEnabled = Get.find<Option>(tag: 'option').pushOnDdlReminder.value;
      }
      if (!pushEnabled) return;

      final nativeService = OhosNativeService.instance;
      Set<String> notifiedSet = {};
      if (Hive.isBoxOpen('dbOptions')) {
        final box = Hive.box('dbOptions');
        final raw = box.get('notified_task_ddl_uids', defaultValue: <String>[]);
        if (raw is List) {
          notifiedSet = raw.map((e) => e.toString()).toSet();
        }
      }

      for (final task in [...todoDeadlineList, ...todoHomeworkList]) {
        if (task.status == TaskStatus.completed ||
            task.status == TaskStatus.deleted) {
          continue;
        }
        final timeLeft = task.endTime.difference(now);
        if (timeLeft.isNegative) continue;

        // 截止前 24 小时以内发送提醒
        if (timeLeft.inHours <= 24 && !notifiedSet.contains(task.uid)) {
          final hoursLeft = timeLeft.inHours;
          final minutesLeft = timeLeft.inMinutes % 60;
          final timeDesc = hoursLeft > 0
              ? '$hoursLeft 小时 $minutesLeft 分钟后'
              : '$minutesLeft 分钟后';
          final isHomework = task.type == TaskType.homework;
          nativeService.showNotification(
            id: (task.uid.hashCode & 0x7FFFFFFF),
            title: isHomework ? '课程作业截止提醒' : '任务截止提醒',
            text: '「${task.summary}」将于 $timeDesc 截止，请尽快完成！',
            channel: AelNotificationChannel.ddl,
          );
          notifiedSet.add(task.uid);
        }
      }

      if (Hive.isBoxOpen('dbOptions')) {
        final box = Hive.box('dbOptions');
        box.put('notified_task_ddl_uids', notifiedSet.toList());
      }
    } catch (e) {
      debugPrint('TaskController._checkDdlReminders error: $e');
    }
  }

  /// 刷新学在浙大作业列表并同步至任务
  Future<void> refreshHomework() async {
    if (isRefreshingHomework.value) return;
    isRefreshingHomework.value = true;
    try {
      // 优先通过 Courses 直接高频探测作业列表与最新提交/撤回状态
      try {
        if (Courses.cachedSession != null) {
          final result = await withZjuHttpClient(
            (client) {
              final courses = Courses()..db = _db;
              return courses.getTodo(client);
            },
            connectionTimeout: const Duration(seconds: 8),
          );
          if (result.item2.isNotEmpty) {
            TodoTaskSync.sync(result.item2);
            if (Get.isRegistered<Rx<Scholar>>(tag: 'scholar')) {
              Get.find<Rx<Scholar>>(tag: 'scholar').value.todos = result.item2;
              Get.find<Rx<Scholar>>(tag: 'scholar').refresh();
            }
          }
        }
      } catch (fastError) {
        debugPrint('Direct courses refresh error: $fastError');
      }

      if (Get.isRegistered<Rx<Scholar>>(tag: 'scholar')) {
        final scholar = Get.find<Rx<Scholar>>(tag: 'scholar');
        await scholar.value.refresh();
        scholar.refresh();
        TodoTaskSync.syncFromScholar();
      }
      lastChangeIsHomeworkOnly.value = true;
      updateDeadlineList();
      taskList.refresh();
    } catch (e) {
      debugPrint('TaskController.refreshHomework error: $e');
    } finally {
      isRefreshingHomework.value = false;
    }
  }
}
