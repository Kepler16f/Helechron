import 'dart:convert';

import 'package:celechron/http/zjuServices/eta.dart';
import 'package:celechron/model/session.dart';
import 'package:celechron/page/scholar/course_list/course_list_controller.dart';
import 'package:celechron/page/scholar/course_schedule/course_schedule_controller.dart';
import 'package:get/get.dart';
import 'package:celechron/http/zjuServices/exceptions.dart';
import 'package:celechron/model/scholar.dart';
import 'package:celechron/model/semester.dart';
import 'package:flutter_test/flutter_test.dart';

Semester _semesterWithSession(String name, String courseName) {
  return Semester.fromJson({
    'name': name,
    'sessions': [
      {
        'id': '$name-$courseName',
        'name': courseName,
        'teacher': '测试教师',
        'confirmed': true,
        'firstHalf': true,
        'secondHalf': true,
        'oddWeek': true,
        'evenWeek': true,
        'day': 1,
        'time': [1, 2],
        'location': '紫金港测试楼',
      }
    ],
  });
}

/// 只有考试、没有课程安排的学期：模拟课表查询被清空、但成绩/考试仍可查的情况。
Semester _semesterWithExamOnly(String name, String examName) {
  return Semester.fromJson({
    'name': name,
    'exams': [
      {
        'id': '$name-$examName',
        'name': examName,
        'type': 0,
        'time': ['2026-01-20T15:30:00.000', '2026-01-20T17:30:00.000'],
        'location': '紫金港测试楼',
        'seat': '1',
      }
    ],
  });
}

void main() {
  group('ETA 备用课表', () {
    const name = '2026-2027秋冬';
    const key = '2026-2027-1';
    List<Session> fixture() => Eta.parseTimetable({
      '2': [
        {
          'ksj': '3',
          'ks': 2,
          'ke': [
            {
              'kcmc': '数学分析(甲)',
              'rkjs': '测试教师',
              'jsmc': 'A101',
              'sksj': '冬学期 周二第3-4节 单周',
              'xf': '3.5',
            },
            {'kcmc': '另一门课', 'rkjs': '乙', 'sksj': '秋学期'},
            {'kcmc': '错学期', 'sksj': '春学期'},
          ],
        },
        {
          'ksj': 13,
          'ks': 2,
          'ke': [
            {'kcmc': '超出范围'},
          ],
        },
      ],
    }, name);

    test('按学年学期匹配 ETA 返回值，不使用列表位置或猜测未知学期', () {
      expect(
        Eta.semesterName({'label': '2026-2027学年冬学期', 'xnxq': 'opaque'}),
        name,
      );
      expect(Eta.semesterName({'xnxq': '2026-2027-2'}), '2026-2027春夏');
      expect(Eta.semesterName({'label': '未知学期'}), isNull);
      expect(Eta.semesterName({'label': '2026-2029秋冬'}), isNull);
    });

    test('空教务课表补回同一时段的多门课，保留单双周、教室与学分，重复刷新不重复累计', () {
      final sem = Semester(name);
      final rows = fixture();
      expect(rows.length, 2);
      expect(Eta.needsTimetable(sem), isTrue);
      expect(Eta.supplement(sem, key, rows), 2);
      expect(sem.courseCount, 2);
      expect(sem.courseCredit, 3.5);
      final s = sem.secondHalfTimetable[2].single;
      expect(s.name, '数学分析（甲）');
      expect(s.time, [3, 4]);
      expect(s.oddWeek, isTrue);
      expect(s.evenWeek, isFalse);
      expect(s.location, 'A101');
      expect(sem.firstHalfTimetable[2].single.name, '另一门课');
      expect(Eta.supplement(sem, key, fixture()), 0);
      expect(sem.sessions, hasLength(2));
    });

    test('教务报错后增量合并 ETA，缓存课表和课程详情均补齐，空 ID 同时段不同课不丢失', () {
      final original = Semester(name);
      original.addSession(
        fixture().first
          ..teacher = '未知教师'
          ..location = null,
        key,
      );
      final cached = Semester.fromJson(jsonDecode(jsonEncode(original)));
      final incoming = Semester(name);
      final rows = fixture();
      rows.last.location = 'A101';
      Eta.supplement(incoming, key, rows, primaryFailed: true);
      cached.mergePartialFrom(incoming);
      cached.mergePartialFrom(incoming);
      expect(cached.sessions, hasLength(2));
      expect(cached.firstHalfTimetable[2].single.name, '另一门课');
      expect(cached.secondHalfTimetable[2].single.location, 'A101');
      final course = cached.courses.values.first;
      expect(course.teacher, '测试教师');
      expect(course.sessions.single.teacher, '测试教师');
      expect(course.sessions.single.location, 'A101');
      expect(cached.courseCredit, 3.5);
    });

    test('只填缺失教师，保护教务地点、学分和已退课名单', () {
      final sem = Semester(name);
      final s = fixture().first
        ..teacher = '未知教师'
        ..location = '教务教室';
      sem.addSession(s, key);
      sem.courses.values.single.credit = 4.0;
      expect(Eta.supplement(sem, key, fixture()), 1);
      expect(s.teacher, '测试教师');
      expect(s.location, '教务教室');
      expect(sem.courses.values.single.teacher, s.teacher);
      expect(sem.courseCredit, 4);
      expect(sem.courseCount, 1);
      expect(Eta.needsTimetable(sem), isFalse);
    });
  });

  test('课程、课表共用首页学期，插入预排学期或删除选中项不会导致索引越界', () {
    final scholar = Scholar();
    final current = Semester('2026-2027秋冬');
    final next = Semester('2026-2027春夏');
    next.addSession(
      Session.empty()
        ..name = '数学分析'
        ..teacher = '测试教师'
        ..time = [1, 2]
        ..firstHalf = true
        ..oddWeek = true,
      '2026-2027-2',
    );
    next.courses.values.single.credit = 3.5;
    scholar.semesters = [next, current];
    Get.put<Rx<Scholar>>(scholar.obs, tag: 'scholar');
    addTearDown(() => Get.reset());
    final selection = RxnString(current.name);
    final list = CourseListController(
      initialName: current.name,
      selectedName: selection,
    );
    final table = CourseScheduleController(
      initialName: current.name,
      initialFirstOrSecondSemester: true,
      initialHideCourseInfomation: false,
      selectedName: selection,
    );
    list.selectedName.value = next.name;
    scholar.semesters.insert(0, Semester('2027-2028秋冬'));
    final outside = scholar.semesterNamed(selection.value);
    expect(outside.courseCount, list.courses.length);
    expect(outside.courseCredit, 3.5);
    expect(table.sessionsByDayOfWeek[1].single.name, '数学分析');
    table.selectedName.value = current.name;
    expect(list.semester, same(current));
    scholar.semesters = [next];
    expect(list.semester, same(next));
    scholar.semesters = [];
    expect(list.courses, isEmpty);
  });

  test('空课表保护：缺失的学期补回，空学期沿用缓存并上报降级', () {
    final scholar = Scholar();
    scholar.setScholar(const [], [
      _semesterWithSession('2025-2026秋冬', '现行课'),
      _semesterWithSession('2024-2025春夏', '历史课'),
    ], {}, const [], {}, const [], null);
    expect(scholar.semesters.length, 2);

    // 模拟选课期空响应：当前学期整段被移除，历史学期只剩空对象
    final guards = <String>[];
    scholar.setScholar(const [], [
      Semester('2024-2025春夏'),
    ], {}, const [], {}, const [], null, emptyGuardMessages: guards);

    expect(guards.length, 1);
    expect(isDegradedRefreshText(guards.first), true);
    expect(guards.first.contains('课表'), true);

    expect(scholar.semesters.length, 2);
    final autumn =
        scholar.semesters.firstWhere((e) => e.name == '2025-2026秋冬');
    expect(autumn.sessions.map((e) => e.name), contains('现行课'));
    final spring =
        scholar.semesters.firstWhere((e) => e.name == '2024-2025春夏');
    expect(spring.sessions.map((e) => e.name), contains('历史课'));
  });

  test('空课表保护：沿用缓存的同时吸收新结果里的考试增量', () {
    final scholar = Scholar();
    scholar.setScholar(const [], [
      _semesterWithSession('2025-2026秋冬', '现行课'),
    ], {}, const [], {}, const [], null);

    final guards = <String>[];
    scholar.setScholar(const [], [
      _semesterWithExamOnly('2025-2026秋冬', '新发布的考试'),
    ], {}, const [], {}, const [], null, emptyGuardMessages: guards);

    expect(guards.length, 1);
    final autumn =
        scholar.semesters.firstWhere((e) => e.name == '2025-2026秋冬');
    expect(autumn.sessions.map((e) => e.name), contains('现行课'));
    expect(autumn.exams.map((e) => e.name), contains('新发布的考试'));
  });

  test('有课程数据时正常替换，不触发保护', () {
    final scholar = Scholar();
    scholar.setScholar(const [], [
      _semesterWithSession('2025-2026秋冬', '旧课'),
    ], {}, const [], {}, const [], null);

    final guards = <String>[];
    scholar.setScholar(const [], [
      _semesterWithSession('2025-2026秋冬', '新课'),
    ], {}, const [], {}, const [], null, emptyGuardMessages: guards);

    expect(guards, isEmpty);
    expect(scholar.semesters.single.sessions.map((e) => e.name), ['新课']);
  });

  test('首次登录无缓存时不触发保护', () {
    final scholar = Scholar();
    final guards = <String>[];
    scholar.setScholar(const [], [
      Semester('2025-2026秋冬'),
    ], {}, const [], {}, const [], null, emptyGuardMessages: guards);

    expect(guards, isEmpty);
    expect(scholar.semesters.single.name, '2025-2026秋冬');
    expect(scholar.semesters.single.sessions, isEmpty);
  });

  test('降级错误不阻止整表替换，守护仍然生效', () {
    final scholar = Scholar();
    scholar.setScholar(const [], [
      _semesterWithSession('2025-2026秋冬', '现行课'),
    ], {}, const [], {}, const [], null);

    final guards = <String>[];
    scholar.setScholar([
      degradedRefreshText('课表：使用缓存降级'),
    ], [
      Semester('2025-2026秋冬'),
    ], {}, const [], {}, const [], null, emptyGuardMessages: guards);

    expect(guards.length, 1);
    expect(
        scholar.semesters.single.sessions.map((e) => e.name), contains('现行课'));
  });

  test('非降级课表错误仍走增量合并分支，缓存保持不变', () {
    final scholar = Scholar();
    scholar.setScholar(const [], [
      _semesterWithSession('2025-2026秋冬', '现行课'),
    ], {}, const [], {}, const [], null);

    final guards = <String>[];
    scholar.setScholar([
      '课表查询出错：测试错误',
    ], [
      Semester('2025-2026秋冬'),
    ], {}, const [], {}, const [], null, emptyGuardMessages: guards);

    expect(guards, isEmpty);
    expect(
        scholar.semesters.single.sessions.map((e) => e.name), contains('现行课'));
  });
}
