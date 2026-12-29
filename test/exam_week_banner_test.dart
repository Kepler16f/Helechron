import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Theme;
import 'package:flutter_miuix/miuix.dart' show MiuixTheme;
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

import 'package:celechron/design/theme/ael_theme.dart';
import 'package:celechron/design/theme/ael_theme_config.dart';
import 'package:celechron/design/tokens/ael_tokens.dart';
import 'package:celechron/model/exam.dart';
import 'package:celechron/model/scholar.dart';
import 'package:celechron/model/semester.dart';
import 'package:celechron/page/flow/exam_week_banner.dart';

Exam _exam(
  String name,
  DateTime start,
  Duration length, {
  String location = '紫金港东1A-201',
  String seat = '18',
  ExamType type = ExamType.finalExam,
}) {
  final e = Exam.empty()
    ..id = name
    ..name = name
    ..location = location
    ..seat = seat
    ..type = type
    ..time = [start, start.add(length)];
  return e;
}

Scholar _scholarWithExams(List<Exam> exams) {
  final sem = Semester('2026-2027秋冬');
  sem.exams.addAll(exams);
  return Scholar()..semesters = [sem];
}

Widget _wrapBanner({
  required double width,
  required double height,
  required Widget child,
}) {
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
    home: CupertinoPageScaffold(
      backgroundColor: bundle.aelTheme.colors.pageBg,
      child: Align(
        alignment: Alignment.topCenter,
        child: SizedBox(width: width, height: height, child: child),
      ),
    ),
  );
}

void main() {
  final now = DateTime(2026, 1, 10, 9, 0);

  tearDown(() {
    Get.reset();
  });

  test('只保留未结束且 14 天内开考的考试，并按开考时间排序', () {
    final later = _exam('later', now.add(const Duration(days: 5)), const Duration(hours: 2));
    final sooner = _exam('sooner', now.add(const Duration(days: 1)), const Duration(hours: 2));
    final tooFar = _exam('tooFar', now.add(const Duration(days: 30)), const Duration(hours: 2));
    final finished = _exam('finished', now.subtract(const Duration(days: 1)), const Duration(hours: 2));
    final running = _exam('running', now.subtract(const Duration(minutes: 30)), const Duration(hours: 2));

    final result = ExamWeekBanner.upcomingExams(
        [later, tooFar, finished, sooner, running], now);

    expect(result.map((e) => e.name), ['running', 'sooner', 'later']);
  });

  test('倒计时文案：开考前按天/小时/分钟，考试中显示剩余时间', () {
    final inTwoDays =
        _exam('a', now.add(const Duration(days: 2, hours: 3)), const Duration(hours: 2));
    final inNinety =
        _exam('b', now.add(const Duration(minutes: 90)), const Duration(hours: 2));
    final inTen =
        _exam('c', now.add(const Duration(minutes: 10)), const Duration(hours: 2));
    final running =
        _exam('d', now.subtract(const Duration(minutes: 30)), const Duration(hours: 2));

    expect(ExamWeekBanner.countdownText(inTwoDays, now), '距开考 2 天 3 小时');
    expect(ExamWeekBanner.countdownText(inNinety, now), '距开考 1 小时 30 分钟');
    expect(ExamWeekBanner.countdownText(inTen, now), '距开考 10 分钟');
    expect(ExamWeekBanner.countdownText(running, now), '考试进行中 · 剩余 1 小时 30 分钟');
  });

  testWidgets('宽屏横屏下 ExamWeekBanner 采用双栏紧凑布局且无溢出', (tester) async {
    final exams = List.generate(
      5,
      (i) => _exam(
        '微积分（甲）I 第${i + 1}场',
        now.add(Duration(days: i + 1, hours: 2)),
        const Duration(hours: 2),
      ),
    );
    Get.put<Rx<Scholar>>(_scholarWithExams(exams).obs, tag: 'scholar');
    final rxNow = now.obs;

    // 先测窄屏竖排基准高度
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      _wrapBanner(
        width: 390,
        height: 900,
        child: SingleChildScrollView(child: ExamWeekBanner(now: rxNow)),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('后续考试（4）'), findsNothing);
    final narrowHeight = tester.getSize(find.byType(ExamWeekBanner)).height;

    // 再测桌面默认宽屏 (1100px body)
    tester.view.physicalSize = const Size(1100, 760);
    await tester.pumpWidget(
      _wrapBanner(
        width: 1100,
        height: 760,
        child: SingleChildScrollView(child: ExamWeekBanner(now: rxNow)),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('后续考试（4）'), findsOneWidget);
    final wideHeight = tester.getSize(find.byType(ExamWeekBanner)).height;

    expect(wideHeight, lessThan(narrowHeight * 0.72));
    expect(wideHeight, lessThan(300));

    // 再测宽屏最小断点 (720px body)
    tester.view.physicalSize = const Size(720, 480);
    await tester.pumpWidget(
      _wrapBanner(
        width: 720,
        height: 480,
        child: SingleChildScrollView(child: ExamWeekBanner(now: rxNow)),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('后续考试（4）'), findsOneWidget);
  });

  testWidgets('宽屏单场考试下 ExamWeekBanner 横向展开且极紧凑', (tester) async {
    final exams = [
      _exam('线性代数（甲）', now.add(const Duration(days: 1)), const Duration(hours: 2)),
    ];
    Get.put<Rx<Scholar>>(_scholarWithExams(exams).obs, tag: 'scholar');
    final rxNow = now.obs;

    tester.view.physicalSize = const Size(1100, 760);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      _wrapBanner(
        width: 1100,
        height: 760,
        child: SingleChildScrollView(child: ExamWeekBanner(now: rxNow)),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('线性代数（甲）'), findsOneWidget);
    expect(find.textContaining('后续考试'), findsNothing);
    expect(tester.getSize(find.byType(ExamWeekBanner)).height, lessThan(200));
  });

  testWidgets('置于 CustomScrollView 内的 ExamWeekBanner 可随页面上滑滚出视口', (tester) async {
    final exams = List.generate(
      5,
      (i) => _exam(
        '概率论与数理统计 第${i + 1}场',
        now.add(Duration(days: i + 1, hours: 2)),
        const Duration(hours: 2),
      ),
    );
    Get.put<Rx<Scholar>>(_scholarWithExams(exams).obs, tag: 'scholar');
    final rxNow = now.obs;

    tester.view.physicalSize = const Size(1100, 560);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      _wrapBanner(
        width: 1100,
        height: 560,
        child: CustomScrollView(
          slivers: [
            SliverToBoxAdapter(child: ExamWeekBanner(now: rxNow)),
            const SliverToBoxAdapter(child: SizedBox(height: 1200)),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('考试周'), findsOneWidget);

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -450));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('考试周'), findsNothing);
  });
}
