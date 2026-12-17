import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Theme;
import 'package:flutter_miuix/miuix.dart' show MiuixTheme;
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

import 'package:celechron/design/theme/ael_theme.dart';
import 'package:celechron/design/theme/ael_theme_config.dart';
import 'package:celechron/design/tokens/ael_tokens.dart';
import 'package:celechron/model/course.dart';
import 'package:celechron/model/period.dart';
import 'package:celechron/model/scholar.dart';
import 'package:celechron/model/semester.dart';
import 'package:celechron/model/session.dart';
import 'package:celechron/page/scholar/course_detail/course_detail_view.dart';
import 'package:celechron/services/secure_storage_service.dart';
import 'package:celechron/services/zhiyun_service.dart';

Widget _wrapApp(Widget child) {
  final bundle = AelThemeEngine.resolve(
    brightness: Brightness.light,
    source: ThemeColorSource.defaultBlue,
    customSeed: AelPalettePresets.defaultBlue,
    paletteStyle: ThemePaletteStyle.tonalSpot,
    contrastLevel: ThemeContrastLevel.standard,
  );
  return CupertinoApp(
    theme: bundle.cupertinoTheme,
    builder: (context, inner) => CupertinoTheme(
      data: bundle.cupertinoTheme,
      child: MiuixTheme(
        data: bundle.miuixTheme,
        child: Theme(data: bundle.materialTheme, child: inner!),
      ),
    ),
    home: child,
  );
}

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  tearDown(() {
    Get.reset();
  });

  testWidgets('主页返回时间戳分组，重试后显示真实课节回放卡片', (tester) async {
    final start = DateTime(2026, 12, 15, 8);
    final course = Course.fromGrsSession(
      Session.empty()
        ..name = '线性代数'
        ..teacher = '测试教师'
        ..time = [1, 2],
    );
    var calls = 0;
    await tester.pumpWidget(
      _wrapApp(
        CupertinoPageScaffold(
          child: ZhiyunCard(
            course: course,
            period: Period(
              startTime: start,
              endTime: start.add(const Duration(minutes: 95)),
            ),
            loadDay: (date) async {
              if (++calls == 1) return [];
              return ZhiyunService.homeScheduleItems({
                'list': {
                  '${date.millisecondsSinceEpoch ~/ 1000}': {
                    'course': [
                      {
                        'id': 86957,
                        'sub_id': 2009484,
                        'status': 6,
                        'title': '课程别名',
                        'sub_title': '第十二讲',
                      },
                    ],
                  },
                },
              });
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('重新匹配'));
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(find.text('本节录播回放'), findsOneWidget);
    expect(find.text('未匹配到课节'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('未匹配时保留可见的重试入口，不显示可播放的假回放', (tester) async {
    final course = Course.fromGrsSession(
      Session.empty()
        ..name = '数学分析'
        ..teacher = '测试教师'
        ..time = [3, 4],
    );
    await tester.pumpWidget(
      _wrapApp(CupertinoPageScaffold(child: ZhiyunCard(course: course))),
    );
    await tester.pumpAndSettle();
    expect(find.text('未匹配到课节'), findsOneWidget);
    expect(find.text('本节录播回放'), findsNothing);
    await tester.tap(find.text('重新匹配'));
    await tester.pumpAndSettle();
    expect(find.text('手动绑定'), findsOneWidget);
  });

  test('无课号周课表按所选学期恢复实际上课时间，排除置顶预制课', () async {
    Semester fixture(String name, String teacher, int year) {
      final sem = Semester(name);
      sem.addZjuCalendar({
        'startEnd': [
          '$year-09-07',
          '$year-11-01',
          '$year-11-09',
          '$year-12-31',
        ],
        'sessionTime': [
          [],
          ['08:00', '08:45'],
          ['08:50', '09:35'],
        ],
      });
      sem.addSession(
        Session.empty()
          ..id = null
          ..name = '数学分析'
          ..teacher = teacher
          ..dayOfWeek = 2
          ..time = [1, 2]
          ..firstHalf = true
          ..secondHalf = true
          ..oddWeek = true
          ..evenWeek = true,
        name,
      );
      return sem;
    }

    final current = fixture('2026-2027秋冬', '甲', 2026);
    final future = fixture('2027-2028秋冬', '乙', 2027);
    final scholar = Scholar()..semesters = [future, current];
    Get.put<Rx<Scholar>>(scholar.obs, tag: 'scholar');
    final page = CourseDetailPage(
      courseId: null,
      courseName: '数学分析',
      semesterName: current.name,
      preferredHalfTag: 'winter',
    );
    expect(page.course, same(current.courses.values.first));
    final periods = ZhiyunService.coursePeriods(
      page.course!,
      semesterName: current.name,
      preferredHalfTag: 'winter',
    );
    expect(periods, isNotEmpty);
    expect(
      periods.every(
        (p) =>
            p.startTime.year == 2026 &&
            p.startTime.month >= 11 &&
            p.startTime.hour == 8,
      ),
      isTrue,
    );
    expect(periods.first.endTime.minute, 35);
    final match = await ZhiyunService.resolveHomeSession(
      course: page.course!,
      semesterName: current.name,
      preferredHalfTag: 'winter',
      loadDay: (date) async => [
        {
          'course_id': '88221',
          'start_at': date.millisecondsSinceEpoch,
          'sub_id': '112233',
        },
      ],
    );
    expect(match?['course_id'], '88221');
  });

  testWidgets(
    'CourseDetailPage opened from Flow/Calendar mounts ZhiyunCard during class, pre-class window, and fallback by period.summary',
    (tester) async {
      final now = DateTime.now();
      final semester = Semester('2026-2027秋冬');

      final session = Session.empty()
        ..id = 'COURSE_LINALG_01'
        ..name = '线性代数（甲）'
        ..teacher = '测试教师'
        ..dayOfWeek = now.weekday
        ..time = [3, 4]
        ..location = '紫金港东1A-101';
      final course = Course.fromGrsSession(session);
      semester.courses['COURSE_LINALG_01'] = course;

      final scholar = Scholar()..semesters = [semester];
      Get.put<Rx<Scholar>>(scholar.obs, tag: 'scholar');

      // 1. Ongoing class period (from Flow "正在进行")
      final ongoingPeriod = Period(
        uid: 'ongoing-1',
        fromUid: 'COURSE_LINALG_01',
        type: PeriodType.classes,
        summary: '线性代数（甲）',
        startTime: now.subtract(const Duration(minutes: 15)),
        endTime: now.add(const Duration(minutes: 30)),
      );
      final ongoingPage = CourseDetailPage(
        courseId: ongoingPeriod.fromUid,
        period: ongoingPeriod,
      );
      expect(ongoingPage.course?.name, equals('线性代数（甲）'));
      expect(
        ongoingPage.preferredHalfTag,
        anyOf(equals('autumn'), equals('winter')),
      );

      await tester.pumpWidget(_wrapApp(ongoingPage));
      await tester.pump();
      expect(find.byType(ZhiyunCard), findsOneWidget);

      // 2. Pre-class window (10 minutes before class starts, from Flow "即将开始")
      final preClassPeriod = Period(
        uid: 'pre-1',
        fromUid: null, // also verifies summary fallback when session.id is null
        type: PeriodType.classes,
        summary: '线性代数（甲）',
        startTime: now.add(const Duration(minutes: 10)),
        endTime: now.add(const Duration(minutes: 100)),
      );
      final preClassPage = CourseDetailPage(
        courseId: preClassPeriod.fromUid,
        period: preClassPeriod,
      );
      expect(preClassPage.course?.name, equals('线性代数（甲）'));

      await tester.pumpWidget(_wrapApp(preClassPage));
      await tester.pump();
      expect(find.byType(ZhiyunCard), findsOneWidget);
    },
  );

  testWidgets(
    'ZhiyunCard displays re-authentication prompt when scholar is logged in but local credentials are missing',
    (tester) async {
      final semester = Semester('2026-2027秋冬');
      final session = Session.empty()
        ..id = 'COURSE_CALC_01'
        ..name = '微积分（甲）Ⅰ'
        ..teacher = '测试教师'
        ..dayOfWeek = 2
        ..time = [1, 2]
        ..location = '紫金港东1A-201';
      final course = Course.fromGrsSession(session);
      semester.courses['COURSE_CALC_01'] = course;

      final scholar = Scholar()
        ..isLogan = true
        ..username = null
        ..password = null
        ..semesters = [semester];
      Get.put<Rx<Scholar>>(scholar.obs, tag: 'scholar');

      final pastPeriod = Period(
        uid: 'calc-past-1',
        fromUid: 'COURSE_CALC_01',
        type: PeriodType.classes,
        summary: '微积分（甲）Ⅰ',
        startTime: DateTime(2026, 12, 15, 8, 0),
        endTime: DateTime(2026, 12, 15, 9, 35),
      );

      await tester.pumpWidget(
        _wrapApp(
          CourseDetailPage(courseId: pastPeriod.fromUid, period: pastPeriod),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('智云课堂需重新验证'), findsOneWidget);
      expect(find.text('重新登录统一身份认证'), findsOneWidget);
    },
  );
}
