import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter_miuix/miuix.dart' show MiuixPressFeedbackType;
import 'package:get/get.dart';

import 'package:celechron/database/database_helper.dart';
import 'package:celechron/design/components/ael_components.dart';
import 'package:celechron/design/icons/ael_icons.dart';
import 'package:celechron/design/theme/ael_theme.dart';
import 'package:celechron/design/tokens/ael_tokens.dart';
import 'package:celechron/http/zjuServices/courses.dart';
import 'package:celechron/http/zjuServices/network_defense.dart';
import 'package:celechron/model/scholar.dart';
import 'package:celechron/model/task.dart';
import 'package:celechron/model/todo.dart';
import 'package:celechron/page/scholar/todo/todo_card.dart';
import 'package:celechron/page/task/homework_submission_page.dart';
import 'package:celechron/services/ohos_native_service.dart';
import 'package:celechron/services/todo_task_sync.dart';
import 'package:celechron/utils/global.dart';

/// 候选作业目标模型（聚合自 Scholar.todos、持久化 courses_todo 缓存及已同步的任务列表）。
class SharedHomeworkCandidate {
  final String activityId;
  final String courseId;
  final String title;
  final String courseName;
  final DateTime? endTime;
  final String submitUrl;
  final bool isSubmitted;
  final bool isGraded;
  final double? score;
  final Todo? todo;
  final Task? task;

  const SharedHomeworkCandidate({
    required this.activityId,
    required this.courseId,
    required this.title,
    required this.courseName,
    required this.endTime,
    required this.submitUrl,
    required this.isSubmitted,
    required this.isGraded,
    this.score,
    this.todo,
    this.task,
  });

  bool isOverdueAt(DateTime now) =>
      !isSubmitted && !isGraded && endTime != null && endTime!.isBefore(now);
}

/// 移动端系统分享面板 -> 选择目标作业 -> 跳转作业提交页并自动挂载附件与确认提交协调服务。
class SharedHomeworkService {
  SharedHomeworkService._();
  static final SharedHomeworkService instance = SharedHomeworkService._();

  final List<Map<String, dynamic>> _queuedSharedFiles =
      <Map<String, dynamic>>[];
  final Map<String, ValueChanged<List<Map<String, dynamic>>>>
  _activePageReceivers = <String, ValueChanged<List<Map<String, dynamic>>>>{};
  String? _activeActivityId;
  bool _isPresentingPicker = false;
  bool _isDrainingNative = false;

  /// 安装原生分享文件就绪回调（在 `_bootstrap()` 中调用）。
  void install() {
    OhosNativeService.instance.installSharedFilesHandler(() {
      unawaited(consumeAndHandlePending());
    });
  }

  /// 注册当前停留在前台的作业提交页，供再次分享/拖入同一作业时直接追加附件而不重复入栈。
  void registerActivePage(
    String activityId,
    ValueChanged<List<Map<String, dynamic>>> onAppend,
  ) {
    if (activityId.isEmpty) return;
    _activeActivityId = activityId;
    _activePageReceivers[activityId] = onAppend;
  }

  void unregisterActivePage(
    String activityId,
    ValueChanged<List<Map<String, dynamic>>> onAppend,
  ) {
    if (identical(_activePageReceivers[activityId], onAppend)) {
      _activePageReceivers.remove(activityId);
    }
    if (_activeActivityId == activityId) {
      _activeActivityId = _activePageReceivers.isEmpty
          ? null
          : _activePageReceivers.keys.last;
    }
  }

  /// 统一入口：移动端系统分享或桌面端全局拖放文件均可直接调用。
  Future<void> handleIncomingFiles(List<Map<String, dynamic>> files) async {
    if (files.isEmpty) return;
    _enqueueFiles(files);
    if (_queuedSharedFiles.isNotEmpty && !_isPresentingPicker) {
      await _presentWhenNavigatorReady();
    }
  }

  /// 主动从原生通道拉取待处理的分享文件，并在导航栈就绪后弹出作业选择面板。
  Future<void> consumeAndHandlePending() async {
    if (_isDrainingNative) return;
    _isDrainingNative = true;
    try {
      final incoming = await OhosNativeService.instance
          .consumePendingSharedFiles();
      if (incoming.isNotEmpty) {
        _enqueueFiles(incoming);
      }
    } finally {
      _isDrainingNative = false;
    }

    if (_queuedSharedFiles.isNotEmpty && !_isPresentingPicker) {
      unawaited(_presentWhenNavigatorReady());
    }
  }

  @visibleForTesting
  void enqueueFilesForTesting(List<Map<String, dynamic>> files) {
    _enqueueFiles(files);
  }

  void _enqueueFiles(List<Map<String, dynamic>> incoming) {
    for (final item in incoming) {
      final name = item['name']?.toString().trim() ?? '';
      final path = item['path']?.toString().trim() ?? '';
      final size = (item['size'] as num?)?.toInt() ?? 0;
      if (name.isEmpty || (path.isEmpty && item['bytes'] == null)) continue;
      final dup = _queuedSharedFiles.any(
        (f) => f['name'] == name && f['size'] == size && f['path'] == path,
      );
      if (!dup) {
        _queuedSharedFiles.add(Map<String, dynamic>.from(item));
      }
    }
  }

  Future<void> _presentWhenNavigatorReady() async {
    if (_isPresentingPicker || _queuedSharedFiles.isEmpty) return;
    _isPresentingPicker = true;

    try {
      BuildContext? targetCtx;
      for (var attempt = 0; attempt < 25; attempt++) {
        final nav = navigatorKey.currentState;
        final ctx = nav?.overlay?.context ?? nav?.context ?? Get.overlayContext;
        if (nav != null && ctx != null && ctx.mounted) {
          targetCtx = ctx;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }

      if (targetCtx == null || !targetCtx.mounted) {
        return;
      }

      final batch = List<Map<String, dynamic>>.from(_queuedSharedFiles);
      _queuedSharedFiles.clear();

      if (Get.isRegistered<Rx<Scholar>>(tag: 'scholar')) {
        final scholar = Get.find<Rx<Scholar>>(tag: 'scholar').value;
        if (!scholar.isLogan && !scholar.hasCredentials) {
          await showAelAlertDialog(
            context: targetCtx,
            title: '请先登录浙大账号',
            message: '收到系统分享的文件附件，但当前尚未登录统一身份认证，请先在「设置」中登录学在浙大后再提交作业。',
            confirmLabel: '我知道了',
          );
          return;
        }
      }

      final selected = await showHomeworkPickerSheet(
        context: targetCtx,
        sharedFiles: batch,
      );
      if (selected == null) return;

      if (selected.isGraded && targetCtx.mounted) {
        final confirmed = await showAelConfirmDialog(
          context: targetCtx,
          title: '作业已批改出分',
          message: '「${selected.title}」已批改出分，确定要打开查看或尝试重新提交吗？',
          confirmLabel: '继续打开',
        );
        if (!confirmed) return;
      }

      // 若用户当前已停留在同一作业提交页，直接把新分享/拖入附件追加进去，避免重复压栈
      final receiver = _activePageReceivers[selected.activityId];
      if (receiver != null && _activeActivityId == selected.activityId) {
        receiver(batch);
        return;
      }

      final nav = navigatorKey.currentState;
      if (nav == null) return;

      await nav.push(
        AelPageRoute<void>(
          builder: (_) => HomeworkSubmissionPage(
            todo: selected.todo,
            task: selected.task,
            activityId: selected.activityId,
            courseId: selected.courseId.isNotEmpty ? selected.courseId : null,
            title: selected.title,
            submitUrl: selected.submitUrl,
            initialAttachments: batch,
            autoPromptSubmit: true,
          ),
        ),
      );
    } finally {
      _isPresentingPicker = false;
      if (_queuedSharedFiles.isNotEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          unawaited(_presentWhenNavigatorReady());
        });
      }
    }
  }

  /// 汇总并排序当前所有可提交作业（排除在线小测 `isQuiz == true`）。
  @visibleForTesting
  static List<SharedHomeworkCandidate> buildCandidates({
    Iterable<Todo> todos = const <Todo>[],
    Iterable<Task> tasks = const <Task>[],
    Map<String, Map<String, dynamic>?> Function(String activityId)?
    statusLookup,
    DateTime? now,
  }) {
    final currentTime = now ?? DateTime.now();
    final byId = <String, SharedHomeworkCandidate>{};

    Map<String, dynamic>? lookupRecorded(String aid) {
      if (statusLookup != null) {
        return statusLookup(aid)[aid];
      }
      return TodoTaskSync.getHomeworkStatus(aid);
    }

    for (final todo in todos) {
      if (todo.id.isEmpty) continue;
      final recorded = lookupRecorded(todo.id);
      if (todo.isQuiz || recorded?['is_quiz'] == true) continue;

      final recScore = (recorded?['score'] as num?)?.toDouble();
      final score = todo.score ?? recScore;
      final completeness =
          recorded?['completeness']?.toString() ?? todo.completeness;
      final isExplicitIncomplete =
          completeness != null && completeness != 'full' && score == null;
      final isGraded = score != null || todo.isGraded;
      final isSubmitted =
          !isExplicitIncomplete &&
          (isGraded || completeness == 'full' || todo.isSubmitted);

      byId[todo.id] = SharedHomeworkCandidate(
        activityId: todo.id,
        courseId: todo.resolvedCourseId,
        title: todo.name,
        courseName: todo.course,
        endTime: todo.endTime,
        submitUrl: todo.submitUrl,
        isSubmitted: isSubmitted,
        isGraded: isGraded,
        score: score,
        todo: todo,
      );
    }

    for (final task in tasks) {
      String? aid;
      if (task.fromUid != null && task.fromUid!.startsWith('courses-todo:')) {
        aid = task.fromUid!.substring('courses-todo:'.length);
      }
      String? rawUrl;
      final urlMatch = RegExp(
        r'https://courses\.zju\.edu\.cn\S+',
      ).firstMatch(task.description);
      if (urlMatch != null) {
        rawUrl = urlMatch.group(0);
      }
      String courseId = '';
      if (rawUrl != null) {
        final m = RegExp(r'/course[s]?/(\d+)/[^\d]*(\d+)').firstMatch(rawUrl);
        if (m != null) {
          courseId = m.group(1) ?? '';
          aid ??= m.group(2);
        }
      }
      if (aid == null || aid.isEmpty) continue;

      final recorded = lookupRecorded(aid);
      if (task.isQuiz || recorded?['is_quiz'] == true) continue;

      final existing = byId[aid];
      if (existing != null) {
        if (existing.task == null) {
          byId[aid] = SharedHomeworkCandidate(
            activityId: existing.activityId,
            courseId: existing.courseId.isNotEmpty
                ? existing.courseId
                : courseId,
            title: existing.title,
            courseName: existing.courseName,
            endTime: existing.endTime ?? task.endTime,
            submitUrl: existing.submitUrl,
            isSubmitted: existing.isSubmitted,
            isGraded: existing.isGraded,
            score: existing.score,
            todo: existing.todo,
            task: task,
          );
        }
        continue;
      }

      final score = (recorded?['score'] as num?)?.toDouble();
      final completeness = recorded?['completeness']?.toString();
      final isExplicitIncomplete =
          completeness != null && completeness != 'full' && score == null;
      final isGraded = score != null;
      final isSubmitted =
          !isExplicitIncomplete &&
          (isGraded ||
              completeness == 'full' ||
              task.status == TaskStatus.completed);

      final cleanTitle = task.summary.replaceFirst(RegExp(r'^(作业|小测)：'), '');
      String courseName = '学在浙大';
      for (final line in task.description.split('\n')) {
        if (line.startsWith('课程：')) {
          final parsed = line.substring(3).trim();
          if (parsed.isNotEmpty) courseName = parsed;
          break;
        }
      }

      final submitUrl =
          rawUrl ??
          (courseId.isNotEmpty
              ? 'https://courses.zju.edu.cn/course/$courseId/learning-activity#/$aid?view=scores'
              : 'https://courses.zju.edu.cn/user/index#/todo');

      byId[aid] = SharedHomeworkCandidate(
        activityId: aid,
        courseId: courseId,
        title: cleanTitle,
        courseName: courseName,
        endTime: task.endTime,
        submitUrl: submitUrl,
        isSubmitted: isSubmitted,
        isGraded: isGraded,
        score: score,
        task: task,
      );
    }

    final list = byId.values.toList();
    list.sort((a, b) => _compareCandidates(a, b, currentTime));
    return list;
  }

  static int _compareCandidates(
    SharedHomeworkCandidate a,
    SharedHomeworkCandidate b,
    DateTime now,
  ) {
    int bucket(SharedHomeworkCandidate c) {
      if (!c.isSubmitted && !c.isGraded) {
        return c.isOverdueAt(now) ? 1 : 0;
      }
      return c.isGraded ? 3 : 2;
    }

    final ba = bucket(a);
    final bb = bucket(b);
    if (ba != bb) return ba.compareTo(bb);

    final ea = a.endTime;
    final eb = b.endTime;
    if (ba == 0) {
      // 未逾期且待提交：截止时间越近越靠前
      if (ea != null && eb != null) return ea.compareTo(eb);
      if (ea != null) return -1;
      if (eb != null) return 1;
    } else {
      // 逾期或已提交：最近截止的排在前面，方便补交或撤回重交
      if (ea != null && eb != null) return eb.compareTo(ea);
      if (ea != null) return -1;
      if (eb != null) return 1;
    }
    return a.title.compareTo(b.title);
  }

  static List<SharedHomeworkCandidate> collectLocalCandidates() {
    final todos = <Todo>[];
    final seenTodoIds = <String>{};

    if (Get.isRegistered<Rx<Scholar>>(tag: 'scholar')) {
      for (final t in Get.find<Rx<Scholar>>(tag: 'scholar').value.todos) {
        if (t.id.isNotEmpty && seenTodoIds.add(t.id)) {
          todos.add(t);
        }
      }
    }

    try {
      for (final t in CoursesTodoCache.getCachedTodos()) {
        if (t.id.isNotEmpty && seenTodoIds.add(t.id)) {
          todos.add(t);
        }
      }
    } catch (e) {
      debugPrint('SharedHomeworkService collect cached todos failed: $e');
    }

    final tasks = Get.isRegistered<RxList<Task>>(tag: 'taskList')
        ? List<Task>.from(Get.find<RxList<Task>>(tag: 'taskList'))
        : const <Task>[];

    return buildCandidates(todos: todos, tasks: tasks);
  }

  static Future<SharedHomeworkCandidate?> showHomeworkPickerSheet({
    required BuildContext context,
    required List<Map<String, dynamic>> sharedFiles,
  }) {
    return showAelBottomSheet<SharedHomeworkCandidate>(
      context: context,
      title: '选择要提交的作业',
      subtitle: '选择后将自动挂载分享附件并确认提交',
      showCloseButton: true,
      maxHeightFactor: 0.86,
      builder: (sheetCtx) => _SharedHomeworkPickerContent(
        sharedFiles: sharedFiles,
        onSelect: (candidate) => Navigator.of(sheetCtx).pop(candidate),
      ),
    );
  }
}

class _SharedHomeworkPickerContent extends StatefulWidget {
  final List<Map<String, dynamic>> sharedFiles;
  final ValueChanged<SharedHomeworkCandidate> onSelect;

  const _SharedHomeworkPickerContent({
    required this.sharedFiles,
    required this.onSelect,
  });

  @override
  State<_SharedHomeworkPickerContent> createState() =>
      _SharedHomeworkPickerContentState();
}

class _SharedHomeworkPickerContentState
    extends State<_SharedHomeworkPickerContent> {
  final TextEditingController _searchController = TextEditingController();
  List<SharedHomeworkCandidate> _candidates = const <SharedHomeworkCandidate>[];
  bool _isRefreshing = false;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _candidates = SharedHomeworkService.collectLocalCandidates();
    // 打开弹窗时后台静默同步最新学在浙大待办，保证刚布置的新作业也能立即出现
    unawaited(_refreshFromRemote());
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _refreshFromRemote() async {
    if (_isRefreshing) return;
    setState(() => _isRefreshing = true);
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    applyZjuNetworkDefense(
      client,
      connectionTimeout: const Duration(seconds: 10),
    );
    try {
      final db = Get.isRegistered<DatabaseHelper>(tag: 'db')
          ? Get.find<DatabaseHelper>(tag: 'db')
          : null;
      final liveTodos = await Courses.fetchLiveTodosFast(client, db: db);
      if (liveTodos != null) {
        if (Get.isRegistered<Rx<Scholar>>(tag: 'scholar')) {
          final scholarRx = Get.find<Rx<Scholar>>(tag: 'scholar');
          scholarRx.value.todos = liveTodos;
          scholarRx.refresh();
        }
        TodoTaskSync.sync(liveTodos);
      }
    } catch (_) {
    } finally {
      client.close(force: true);
      if (mounted) {
        setState(() {
          _candidates = SharedHomeworkService.collectLocalCandidates();
          _isRefreshing = false;
        });
      }
    }
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  static String _formatDeadline(DateTime? endTime, bool isDone) {
    if (endTime == null) return '无截止时间';
    final now = DateTime.now();
    final mm = endTime.month.toString().padLeft(2, '0');
    final dd = endTime.day.toString().padLeft(2, '0');
    final hh = endTime.hour.toString().padLeft(2, '0');
    final mi = endTime.minute.toString().padLeft(2, '0');
    final base = '$mm-$dd $hh:$mi';
    if (isDone) return '截止 $base';
    final diff = endTime.difference(now);
    if (diff.isNegative) {
      return '截止 $base · 已逾期';
    }
    if (diff.inDays > 0) {
      return '截止 $base · 剩 ${diff.inDays} 天';
    }
    if (diff.inHours > 0) {
      return '截止 $base · 剩 ${diff.inHours} 小时';
    }
    return '截止 $base · 剩 ${diff.inMinutes.clamp(1, 59)} 分钟';
  }

  @override
  Widget build(BuildContext context) {
    final colors = AelTheme.colorsOf(context);
    final totalBytes = widget.sharedFiles.fold<int>(
      0,
      (sum, f) => sum + ((f['size'] as num?)?.toInt() ?? 0),
    );
    final fileSummary = widget.sharedFiles.length == 1
        ? '${widget.sharedFiles.first['name'] ?? '附件'}'
              '${totalBytes > 0 ? ' (${_formatBytes(totalBytes)})' : ''}'
        : '共 ${widget.sharedFiles.length} 个文件'
              '${totalBytes > 0 ? ' (${_formatBytes(totalBytes)})' : ''} · '
              '${widget.sharedFiles.map((f) => f['name']).join('、')}';

    final q = _query.trim().toLowerCase();
    final filtered = q.isEmpty
        ? _candidates
        : _candidates
              .where(
                (c) =>
                    c.title.toLowerCase().contains(q) ||
                    c.courseName.toLowerCase().contains(q),
              )
              .toList();

    final pendingList = filtered
        .where((c) => !c.isSubmitted && !c.isGraded)
        .toList();
    final submittedList = filtered
        .where((c) => c.isSubmitted || c.isGraded)
        .toList();

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 顶部已接收分享文件概览条
        Container(
          padding: const EdgeInsets.symmetric(
            horizontal: AelSpacing.md,
            vertical: AelSpacing.sm + 2,
          ),
          decoration: ShapeDecoration(
            color: colors.primaryContainer.withValues(alpha: 0.65),
            shape: AelShapes.squircle(AelRadius.tile),
          ),
          child: Row(
            children: [
              Icon(
                AelIcons.file,
                size: 16,
                color: colors.onPrimaryContainer,
              ),
              const SizedBox(width: AelSpacing.sm),
              Expanded(
                child: Text(
                  fileSummary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: colors.onPrimaryContainer,
                  ),
                ),
              ),
              const SizedBox(width: AelSpacing.sm),
              AelPressable(
                onPressed: _isRefreshing ? null : _refreshFromRemote,
                feedbackType: MiuixPressFeedbackType.sink,
                shape: AelShapes.squircle(AelRadius.pill),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 4,
                  ),
                  decoration: ShapeDecoration(
                    color: colors.cardBg.withValues(alpha: 0.85),
                    shape: AelShapes.squircle(AelRadius.pill),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_isRefreshing)
                        const CupertinoActivityIndicator(radius: 5.5)
                      else
                        Icon(
                          AelIcons.refresh,
                          size: 12,
                          color: colors.primary,
                        ),
                      const SizedBox(width: 4),
                      Text(
                        _isRefreshing ? '同步中' : '刷新',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: colors.primary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: AelSpacing.sm),

        // 搜索栏
        CupertinoTextField(
          controller: _searchController,
          placeholder: '搜索课程名或作业标题...',
          onChanged: (v) => setState(() => _query = v),
          padding: const EdgeInsets.symmetric(
            horizontal: AelSpacing.md,
            vertical: 9,
          ),
          prefix: Padding(
            padding: const EdgeInsets.only(left: AelSpacing.md),
            child: Icon(
              AelIcons.search,
              size: 15,
              color: colors.textTertiary,
            ),
          ),
          suffix: _query.isNotEmpty
              ? CupertinoButton(
                  padding: const EdgeInsets.only(right: AelSpacing.sm),
                  minimumSize: Size.zero,
                  onPressed: () {
                    _searchController.clear();
                    setState(() => _query = '');
                  },
                  child: Icon(
                    AelIcons.close,
                    size: 14,
                    color: colors.textTertiary,
                  ),
                )
              : null,
          style: TextStyle(fontSize: 13.5, color: colors.textPrimary),
          placeholderStyle: TextStyle(
            fontSize: 13.5,
            color: colors.textTertiary,
          ),
          decoration: BoxDecoration(
            color: colors.tonalTileBg,
            borderRadius: BorderRadius.circular(AelRadius.button),
          ),
        ),
        const SizedBox(height: AelSpacing.md),

        Flexible(
          child: filtered.isEmpty
              ? Padding(
                  padding: const EdgeInsets.symmetric(vertical: 28),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_isRefreshing) ...[
                        const CupertinoActivityIndicator(radius: 12),
                        const SizedBox(height: 10),
                        Text(
                          '正在从学在浙大同步作业列表...',
                          style: TextStyle(
                            fontSize: 13.5,
                            color: colors.textSecondary,
                          ),
                        ),
                      ] else ...[
                        Icon(
                          AelIcons.homework,
                          size: 28,
                          color: colors.textTertiary,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          _query.trim().isNotEmpty
                              ? '未找到匹配的课程作业'
                              : '当前暂无可提交的学在浙大作业',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: colors.textSecondary,
                          ),
                        ),
                      ],
                    ],
                  ),
                )
              : SingleChildScrollView(
                  physics: const BouncingScrollPhysics(),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (pendingList.isNotEmpty) ...[
                        _buildGroupHeader(
                          colors,
                          '待提交作业 (${pendingList.length})',
                        ),
                        const SizedBox(height: 6),
                        for (int i = 0; i < pendingList.length; i++) ...[
                          if (i > 0) const SizedBox(height: AelSpacing.sm),
                          _buildCandidateTile(colors, pendingList[i]),
                        ],
                      ],
                      if (submittedList.isNotEmpty) ...[
                        if (pendingList.isNotEmpty)
                          const SizedBox(height: AelSpacing.md),
                        _buildGroupHeader(
                          colors,
                          '已提交 · 可撤回重交 (${submittedList.length})',
                        ),
                        const SizedBox(height: 6),
                        for (int i = 0; i < submittedList.length; i++) ...[
                          if (i > 0) const SizedBox(height: AelSpacing.sm),
                          _buildCandidateTile(colors, submittedList[i]),
                        ],
                      ],
                      const SizedBox(height: AelSpacing.xs),
                    ],
                  ),
                ),
        ),
      ],
    );
  }

  Widget _buildGroupHeader(AelColorTokens colors, String label) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: colors.textSecondary,
        ),
      ),
    );
  }

  Widget _buildCandidateTile(
    AelColorTokens colors,
    SharedHomeworkCandidate item,
  ) {
    final isDone = item.isSubmitted || item.isGraded;
    final badgeStyle = resolveHomeworkBadgeStyle(
      colors: colors,
      isQuiz: false,
      isSubmitted: item.isSubmitted,
      isGraded: item.isGraded,
      score: item.score,
      endTime: item.endTime,
    );
    final isOverdue = item.isOverdueAt(DateTime.now());

    return AelPressable(
      onPressed: () => widget.onSelect(item),
      feedbackType: MiuixPressFeedbackType.sink,
      shape: AelShapes.squircle(AelRadius.tile),
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: AelSpacing.md + 2,
          vertical: AelSpacing.md,
        ),
        decoration: ShapeDecoration(
          color: colors.tonalTileBg,
          shape: AelShapes.squircle(AelRadius.tile),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    item.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: colors.textPrimary,
                    ),
                  ),
                ),
                const SizedBox(width: AelSpacing.sm),
                HomeworkStatusPill(style: badgeStyle),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Icon(AelIcons.book, size: 13, color: colors.textTertiary),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    item.courseName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: colors.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  _formatDeadline(item.endTime, isDone),
                  style: TextStyle(
                    fontSize: 11.5,
                    color: isOverdue ? colors.error : colors.textTertiary,
                    fontWeight: isOverdue ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
