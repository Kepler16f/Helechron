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
}
