import 'package:celechron/design/components/ael_components.dart';
import 'package:celechron/design/icons/ael_icons.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('AelPageRoute desktop mode disables parallax, barrier, and snapshotting', () {
    final route = AelPageRoute<void>(
      builder: (_) => const SizedBox.shrink(),
      forceDesktopTransition: true,
    );
    final nextRoute = AelPageRoute<void>(
      builder: (_) => const SizedBox.shrink(),
      forceDesktopTransition: true,
    );

    expect(route.allowSnapshotting, isFalse);
    expect(route.barrierColor, isNull);
    expect(route.delegatedTransition, isNull);
    expect(route.canTransitionTo(nextRoute), isFalse);
    expect(route.canTransitionFrom(nextRoute), isFalse);
    expect(route.transitionDuration, const Duration(milliseconds: 180));
    expect(route.reverseTransitionDuration, const Duration(milliseconds: 140));
  });

  test('AelPageRoute mobile mode keeps Cupertino transition without snapshotting', () {
    final route = AelPageRoute<void>(
      builder: (_) => const SizedBox.shrink(),
      forceDesktopTransition: false,
    );
    final nextRoute = AelPageRoute<void>(
      builder: (_) => const SizedBox.shrink(),
      forceDesktopTransition: false,
    );

    expect(route.allowSnapshotting, isFalse);
    expect(route.delegatedTransition, isNotNull);
    expect(route.canTransitionTo(nextRoute), isTrue);
    expect(route.canTransitionFrom(nextRoute), isTrue);
    expect(
      route.transitionDuration,
      CupertinoRouteTransitionMixin.kTransitionDuration,
    );
    expect(
      route.reverseTransitionDuration,
      CupertinoRouteTransitionMixin.kTransitionDuration,
    );
  });

  testWidgets('AelPageRoute desktop push/pop uses FadeTransition and keeps root stationary', (
    tester,
  ) async {
    String? popResult;
    final navigatorKey = GlobalKey<NavigatorState>();
    const rootMarkerKey = ValueKey('root-marker');

    await tester.pumpWidget(
      CupertinoApp(
        navigatorKey: navigatorKey,
        initialRoute: '/',
        onGenerateRoute: (settings) => AelPageRoute<void>(
          settings: settings,
          forceDesktopTransition: true,
          builder: (_) => const CupertinoPageScaffold(
            child: Center(child: Text('Root Page', key: rootMarkerKey)),
          ),
        ),
      ),
    );

    final initialRootRect = tester.getRect(find.byKey(rootMarkerKey));

    final future = navigatorKey.currentState!.push<String>(
      AelPageRoute<String>(
        forceDesktopTransition: true,
        builder: (ctx) => CupertinoPageScaffold(
          child: Center(
            child: CupertinoButton(
              onPressed: () => Navigator.of(ctx).pop('done'),
              child: const Text('Pop Me'),
            ),
          ),
        ),
      ),
    );
    future.then((v) => popResult = v);

    // Mid-push: FadeTransition active, zero CupertinoPageTransition.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));
    expect(find.byType(CupertinoPageTransition), findsNothing);
    expect(find.byType(FadeTransition), findsWidgets);

    await tester.pumpAndSettle();
    expect(find.text('Pop Me'), findsOneWidget);

    // Tap pop button and check mid-pop state.
    await tester.tap(find.text('Pop Me'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 70));

    expect(find.byType(CupertinoPageTransition), findsNothing);
    // Underlying root page must stay completely stationary (zero horizontal parallax).
    expect(tester.getRect(find.byKey(rootMarkerKey)), initialRootRect);

    await tester.pumpAndSettle();
    expect(popResult, 'done');
    expect(find.text('Pop Me'), findsNothing);
    expect(find.text('Root Page'), findsOneWidget);
  });

  testWidgets('AelPageRoute mobile push/pop uses CupertinoPageTransition', (
    tester,
  ) async {
    String? popResult;
    final navigatorKey = GlobalKey<NavigatorState>();

    await tester.pumpWidget(
      CupertinoApp(
        navigatorKey: navigatorKey,
        initialRoute: '/',
        onGenerateRoute: (settings) => AelPageRoute<void>(
          settings: settings,
          forceDesktopTransition: false,
          builder: (_) => const CupertinoPageScaffold(
            child: Center(child: Text('Mobile Root')),
          ),
        ),
      ),
    );

    final future = navigatorKey.currentState!.push<String>(
      AelPageRoute<String>(
        forceDesktopTransition: false,
        builder: (ctx) => CupertinoPageScaffold(
          child: Center(
            child: CupertinoButton(
              onPressed: () => Navigator.of(ctx).pop('mobile-done'),
              child: const Text('Mobile Pop'),
            ),
          ),
        ),
      ),
    );
    future.then((v) => popResult = v);

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byType(CupertinoPageTransition), findsWidgets);

    await tester.pumpAndSettle();
    await tester.tap(find.text('Mobile Pop'));
    await tester.pumpAndSettle();

    expect(popResult, 'mobile-done');
    expect(find.text('Mobile Root'), findsOneWidget);
  });

  testWidgets('AelSideRail never mounts BackdropFilter even with immersiveLight', (
    tester,
  ) async {
    const items = [
      AelTabItem(label: '接下来', icon: AelIcons.tabFlow),
      AelTabItem(label: '日程', icon: AelIcons.tabCalendar),
      AelTabItem(label: '任务', icon: AelIcons.tabTask),
      AelTabItem(label: '学业', icon: AelIcons.tabScholar),
      AelTabItem(label: '设置', icon: AelIcons.tabOption),
    ];

    await tester.pumpWidget(
      CupertinoApp(
        home: CupertinoPageScaffold(
          child: Row(
            children: [
              AelSideRail(
                items: items,
                currentIndex: 0,
                onSelect: (_) {},
                floating: true,
                immersiveLight: true,
                captureActive: true,
              ),
              const Expanded(child: SizedBox.expand()),
            ],
          ),
        ),
      ),
    );

    expect(find.byType(BackdropFilter), findsNothing);
  });

  testWidgets('AelTabBar disables BackdropFilter when captureActive is false', (
    tester,
  ) async {
    const items = [
      AelTabItem(label: '接下来', icon: AelIcons.tabFlow),
      AelTabItem(label: '日程', icon: AelIcons.tabCalendar),
      AelTabItem(label: '任务', icon: AelIcons.tabTask),
      AelTabItem(label: '学业', icon: AelIcons.tabScholar),
      AelTabItem(label: '设置', icon: AelIcons.tabOption),
    ];

    Widget buildWithCapture(bool captureActive) => CupertinoApp(
      home: CupertinoPageScaffold(
        child: Align(
          alignment: Alignment.bottomCenter,
          child: AelTabBar(
            items: items,
            currentIndex: 0,
            onSelect: (_) {},
            floating: true,
            immersiveLight: true,
            captureActive: captureActive,
          ),
        ),
      ),
    );

    await tester.pumpWidget(buildWithCapture(true));
    expect(find.byType(BackdropFilter), findsOneWidget);

    await tester.pumpWidget(buildWithCapture(false));
    expect(find.byType(BackdropFilter), findsNothing);
  });
}
