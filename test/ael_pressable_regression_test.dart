import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart' show Theme;
import 'package:flutter_miuix/miuix.dart'
    show MiuixPressFeedbackType, MiuixTheme;
import 'package:flutter_test/flutter_test.dart';

import 'package:celechron/design/components/ael_components.dart';
import 'package:celechron/design/icons/ael_icons.dart';
import 'package:celechron/design/theme/ael_theme.dart';
import 'package:celechron/design/theme/ael_theme_config.dart';
import 'package:celechron/design/tokens/ael_tokens.dart';
import 'package:celechron/http/zjuServices/courses.dart';
import 'package:celechron/model/course.dart';
import 'package:celechron/page/scholar/course_detail/courseware_batch_page.dart';

ResolvedAelThemeBundle _resolveBundle(Brightness brightness) {
  return AelThemeEngine.resolve(
    brightness: brightness,
    source: ThemeColorSource.defaultBlue,
    customSeed: AelPalettePresets.defaultBlue,
    paletteStyle: ThemePaletteStyle.tonalSpot,
    contrastLevel: ThemeContrastLevel.standard,
  );
}

Widget _wrapTestApp(
  Widget child, {
  Brightness brightness = Brightness.light,
}) {
  final bundle = _resolveBundle(brightness);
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
  testWidgets(
    'Ael interactive controls render zero ClipRRect/ClipPath at rest, during press, and during CupertinoPageRoute transition',
    (tester) async {
      final bundle = _resolveBundle(Brightness.light);

      Widget buildControls() {
        return CupertinoPageScaffold(
          backgroundColor: bundle.aelTheme.colors.pageBg,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                AelSegmented<int>(
                  value: 0,
                  onChanged: (_) {},
                  stackedIcon: false,
                  items: const [
                    AelSegmentItem(value: 0, label: '课堂 PPT (0)'),
                    AelSegmentItem(value: 1, label: '语音字幕 (0)'),
                  ],
                ),
                const SizedBox(height: 12),
                AelChip(
                  label: '切换课节',
                  tone: AelChipTone.primary,
                  onTap: () {},
                ),
                const SizedBox(height: 12),
                AelButton(
                  label: '下载课件',
                  icon: AelIcons.download,
                  onPressed: () {},
                ),
                const SizedBox(height: 12),
                AelSectionCard(
                  title: '可点击卡片',
                  onTap: () {},
                  child: const Text('内容'),
                ),
                const SizedBox(height: 12),
                AelStatTile(label: '学分', value: '24.0', onTap: () {}),
                const SizedBox(height: 12),
                AelSwitchTile(
                  title: '切换开关',
                  value: true,
                  useTonalContainer: true,
                  onChanged: (_) {},
                ),
                const SizedBox(height: 12),
                AelListRow(title: '列表项', useTonalContainer: true, onTap: () {}),
                const SizedBox(height: 12),
                Row(
                  children: [
                    AelCircleIconButton(icon: AelIcons.back, onPressed: () {}),
                    const SizedBox(width: 12),
                    AelHeroButton(icon: AelIcons.check, onPressed: () {}),
                  ],
                ),
              ],
            ),
          ),
        );
      }

      late BuildContext rootContext;
      await tester.pumpWidget(
        _wrapTestApp(
          Builder(
            builder: (context) {
              rootContext = context;
              return buildControls();
            },
          ),
        ),
      );
      await tester.pump();

      // 1. At rest: zero ClipRRect, zero ClipPath, zero Transform wrappers inside AelPressable.
      for (final type in [
        AelSegmented<int>,
        AelChip,
        AelButton,
        AelSectionCard,
        AelStatTile,
        AelSwitchTile,
        AelListRow,
        AelCircleIconButton,
        AelHeroButton,
      ]) {
        final widgetFinder = find.byType(type);
        expect(widgetFinder, findsOneWidget, reason: '$type missing');
        expect(
          find.descendant(of: widgetFinder, matching: find.byType(ClipRRect)),
          findsNothing,
          reason: '$type must not wrap child in ClipRRect',
        );
        expect(
          find.descendant(of: widgetFinder, matching: find.byType(ClipPath)),
          findsNothing,
          reason: '$type must not wrap child in ClipPath',
        );
      }

      final pressables = find.byType(AelPressable);
      expect(pressables, findsWidgets);
      expect(
        find.descendant(of: pressables, matching: find.byType(Transform)),
        findsNothing,
        reason: 'Idle AelPressable must not wrap child in Transform.scale',
      );

      // 2. While pressed: Transform.scale becomes active, still zero ClipRRect/ClipPath.
      final gesture = await tester.startGesture(
        tester.getCenter(find.text('切换课节')),
      );
      // SingleChildScrollView holds the gesture arena until kPressTimeout (100ms).
      await tester.pump(const Duration(milliseconds: 110));
      await tester.pump(const Duration(milliseconds: 40));

      expect(
        find.descendant(
          of: find.byType(AelChip),
          matching: find.byType(Transform),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(AelChip),
          matching: find.byType(ClipRRect),
        ),
        findsNothing,
      );

      await gesture.up();
      await tester.pumpAndSettle();

      // Released: Transform.scale is removed again once settled back to 1.0.
      expect(
        find.descendant(
          of: find.byType(AelChip),
          matching: find.byType(Transform),
        ),
        findsNothing,
      );

      // 3. Mid-CupertinoPageRoute transition: still zero ClipRRect/ClipPath in destination controls.
      Navigator.of(
        rootContext,
      ).push(CupertinoPageRoute<void>(builder: (_) => buildControls()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(
        find.descendant(
          of: find.byType(AelSegmented<int>),
          matching: find.byType(ClipRRect),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(AelChip),
          matching: find.byType(ClipRRect),
        ),
        findsNothing,
      );
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'AelSegmented unselected segment uses neutralChipBg distinct from pageBg in light & dark mode',
    (tester) async {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        final bundle = _resolveBundle(brightness);
        final colors = bundle.aelTheme.colors;

        await tester.pumpWidget(
          _wrapTestApp(
            brightness: brightness,
            CupertinoPageScaffold(
              backgroundColor: colors.pageBg,
              child: Center(
                child: AelSegmented<int>(
                  value: 0,
                  onChanged: (_) {},
                  stackedIcon: false,
                  items: const [
                    AelSegmentItem(value: 0, label: '已选分栏'),
                    AelSegmentItem(value: 1, label: '未选分栏'),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(
          colors.neutralChipBg,
          isNot(equals(colors.pageBg)),
          reason: '$brightness neutralChipBg must contrast with pageBg',
        );

        final unselectedText = tester.widget<Text>(find.text('未选分栏'));
        expect(unselectedText.style?.color, equals(colors.onNeutralChip));

        final unselectedContainer = tester.widget<AnimatedContainer>(
          find
              .ancestor(
                of: find.text('未选分栏'),
                matching: find.byType(AnimatedContainer),
              )
              .first,
        );
        final decoration = unselectedContainer.decoration! as ShapeDecoration;
        expect(decoration.color, equals(colors.neutralChipBg));
      }
    },
  );

  testWidgets('AelButton variants and AelPressable callbacks behave cleanly', (
    tester,
  ) async {
    final bundle = _resolveBundle(Brightness.light);
    final colors = bundle.aelTheme.colors;
    final miuixColors = bundle.aelTheme.miuixColors;

    int primaryTaps = 0;
    int tonalTaps = 0;
    int destructiveTaps = 0;
    int pressableLongPresses = 0;
    int disabledPressableTaps = 0;

    await tester.pumpWidget(
      _wrapTestApp(
        CupertinoPageScaffold(
          backgroundColor: colors.pageBg,
          child: Column(
            children: [
              AelButton(
                label: '主按钮',
                variant: AelButtonVariant.primary,
                onPressed: () => primaryTaps++,
              ),
              AelButton(
                label: '次级按钮',
                variant: AelButtonVariant.tonal,
                onPressed: () => tonalTaps++,
              ),
              AelButton(
                label: '危险按钮',
                variant: AelButtonVariant.destructive,
                onPressed: () => destructiveTaps++,
              ),
              const AelButton(
                label: '禁用主按钮',
                variant: AelButtonVariant.primary,
                onPressed: null,
              ),
              AelPressable(
                onPressed: () {},
                onLongPress: () => pressableLongPresses++,
                feedbackType: MiuixPressFeedbackType.sink,
                shape: AelShapes.squircle(AelRadius.tile),
                child: const Text('长按区域'),
              ),
              AelPressable(
                enabled: false,
                onPressed: () => disabledPressableTaps++,
                feedbackType: MiuixPressFeedbackType.sink,
                shape: AelShapes.squircle(AelRadius.tile),
                child: const Text('禁用交互区域'),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    Color fillOf(String label) {
      final box = tester.widget<DecoratedBox>(
        find
            .ancestor(of: find.text(label), matching: find.byType(DecoratedBox))
            .first,
      );
      return (box.decoration as ShapeDecoration).color!;
    }

    expect(fillOf('主按钮'), equals(miuixColors.primary));
    expect(fillOf('次级按钮'), equals(colors.tonalTileBg));
    expect(fillOf('危险按钮'), equals(colors.errorContainer));
    expect(fillOf('禁用主按钮'), equals(miuixColors.disabledPrimaryButton));

    await tester.tap(find.text('主按钮'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('次级按钮'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('危险按钮'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('禁用主按钮'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('禁用交互区域'));
    await tester.pumpAndSettle();
    await tester.longPress(find.text('长按区域'));
    await tester.pumpAndSettle();

    expect(primaryTaps, 1);
    expect(tonalTaps, 1);
    expect(destructiveTaps, 1);
    expect(disabledPressableTaps, 0);
    expect(pressableLongPresses, 1);
  });

  testWidgets(
    'AelPressable never unmounts child State or RenderObject across mouse hover, press, and parent rebuilds',
    (tester) async {
      int initCount = 0;
      int disposeCount = 0;
      late StateSetter outerSetState;
      int rebuildCounter = 0;

      await tester.pumpWidget(
        _wrapTestApp(
          StatefulBuilder(
            builder: (context, setState) {
              outerSetState = setState;
              return CupertinoPageScaffold(
                child: Center(
                  child: AelPressable(
                    // Pass a fresh inline closure on every rebuild (same as list rows).
                    onPressed: () => rebuildCounter++,
                    feedbackType: MiuixPressFeedbackType.sink,
                    shape: AelShapes.squircle(AelRadius.tile),
                    child: _LifecycleProbe(
                      label: 'probe-$rebuildCounter',
                      onInit: () => initCount++,
                      onDispose: () => disposeCount++,
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      );
      await tester.pump();

      expect(initCount, 1);
      expect(disposeCount, 0);
      final initialRenderObject = tester.renderObject(
        find.byType(_LifecycleProbe),
      );

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();

      // Move mouse onto AelPressable -> triggers hover overlay alpha animation (0 -> 0.04).
      await mouse.moveTo(tester.getCenter(find.byType(_LifecycleProbe)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));
      await tester.pumpAndSettle();

      // Trigger parent rebuild with a brand new inline closure while hovered.
      outerSetState(() => rebuildCounter++);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 32));

      // Press down and release while hovered -> triggers scale sink animation.
      await mouse.down(tester.getCenter(find.byType(_LifecycleProbe)));
      await tester.pump(const Duration(milliseconds: 40));
      await mouse.up();
      await tester.pumpAndSettle();

      // Move mouse away -> hover exit alpha animation (0.04 -> 0).
      await mouse.moveTo(const Offset(2, 2));
      await tester.pump();
      await tester.pumpAndSettle();

      expect(
        initCount,
        1,
        reason: 'Child State must never be recreated during hover or press',
      );
      expect(
        disposeCount,
        0,
        reason: 'Child State must never be disposed during hover or press',
      );
      expect(
        tester.renderObject(find.byType(_LifecycleProbe)),
        same(initialRenderObject),
        reason: 'Child RenderObject identity must remain stable across hover/press',
      );
    },
  );

  testWidgets(
    'CoursewareBatchPage keeps keyed rows stable during desktop mouse hover, selection, and sorting with opaque selected fill',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final course = Course.fromJson({'name': '微积分（甲）Ⅰ', 'id': 'MATH101'});
      const items = [
        CoursewareItem(
          name: '第01讲_极限与连续.pdf',
          sectionTitle: '第一章',
          sizeBytes: 1024 * 640,
          uploadId: 201,
          source: '学在浙大',
        ),
        CoursewareItem(
          name: '第02讲_导数与微分.pdf',
          sectionTitle: '第二章',
          sizeBytes: 1024 * 820,
          uploadId: 202,
          source: '智云课堂',
        ),
      ];

      await tester.pumpWidget(
        _wrapTestApp(
          CoursewareBatchPage(
            course: course,
            itemsLoader: () async => items,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final row1TextFinder = find.text('第01讲_极限与连续.pdf');
      final row2TextFinder = find.text('第02讲_导数与微分.pdf');
      expect(row1TextFinder, findsOneWidget);
      expect(row2TextFinder, findsOneWidget);

      final initialRow1Render = tester.renderObject(row1TextFinder);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: const Offset(5, 5));
      await tester.pump();

      // Glide mouse across row 1 -> row 2 -> click row 1.
      await mouse.moveTo(tester.getCenter(row1TextFinder));
      await tester.pump(const Duration(milliseconds: 24));
      await mouse.moveTo(tester.getCenter(row2TextFinder));
      await tester.pump(const Duration(milliseconds: 24));
      await mouse.moveTo(tester.getCenter(row1TextFinder));
      await tester.pumpAndSettle();

      expect(tester.renderObject(row1TextFinder), same(initialRow1Render));

      // Select row 1 and verify opaque pre-blended card background (no translucent card overdraw).
      await tester.tap(row1TextFinder);
      await tester.pumpAndSettle();
      expect(find.text('已选 1/2'), findsOneWidget);

      final row1CardBox = tester.widget<DecoratedBox>(
        find
            .ancestor(of: row1TextFinder, matching: find.byType(DecoratedBox))
            .first,
      );
      final selectedColor = (row1CardBox.decoration as ShapeDecoration).color!;
      expect(selectedColor.a, closeTo(1.0, 0.0001));

      // Toggle sort order -> keyed rows preserve RenderObject identity cleanly.
      await tester.tap(find.text('正序'));
      await tester.pumpAndSettle();
      expect(tester.renderObject(row1TextFinder), same(initialRow1Render));
      expect(tester.takeException(), isNull);
    },
  );
}

class _LifecycleProbe extends StatefulWidget {
  const _LifecycleProbe({
    required this.label,
    required this.onInit,
    required this.onDispose,
  });

  final String label;
  final VoidCallback onInit;
  final VoidCallback onDispose;

  @override
  State<_LifecycleProbe> createState() => _LifecycleProbeState();
}

class _LifecycleProbeState extends State<_LifecycleProbe> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  void dispose() {
    widget.onDispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Text(widget.label),
    );
  }
}
