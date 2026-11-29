import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

// Part 07 p09: Back goes Home, double Back exits on Android, iOS edge swipe,
// mouse back / Alt+Left pop pushed pages.

AppDestination _dest(String id) => AppDestination(
  id: id,
  label: id,
  icon: Icons.home_filled,
  builder: (ctx) => Scaffold(
    body: Center(
      child: ElevatedButton(
        key: ValueKey<String>('push-$id'),
        onPressed: () => Navigator.of(ctx).push<void>(
          AppPageRoute<void>(
            builder: (_) =>
                const Scaffold(body: Text('pushed', key: ValueKey('pushed'))),
          ),
        ),
        child: Text('page-$id'),
      ),
    ),
  ),
);

Future<AppShellState> _pump(
  WidgetTester tester, {
  required Size size,
  required VoidCallback onExit,
  bool tv = false,
  bool exitOnRootBack = false,
}) async {
  await setLogicalSize(tester, size);
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: const [AppStrings.delegate],
      theme: AppTheme.dark(tv: tv),
      home: AdaptiveBehavior(
        capabilities: tv
            ? const PlatformCapabilities.directionalPad()
            : const PlatformCapabilities(),
        child: AppShell(
          activeId: 'home',
          exitOnRootBack: exitOnRootBack,
          onExitRequested: onExit,
          destinations: [_dest('home'), _dest('settings')],
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return tester.state<AppShellState>(find.byType(AppShell));
}

void _select(WidgetTester tester, String id) => tester
    .element(find.byKey(const ValueKey<String>('push-home')))
    .dependOnInheritedWidgetOfExactType<AppShellScope>()!
    .select!(id);

Future<void> _back(WidgetTester tester) async {
  await tester.binding.handlePopRoute();
  await tester.pumpAndSettle();
}

void main() {
  for (final tv in <bool>[false, true]) {
    final name = tv ? 'Android TV' : 'Android phone';
    testWidgets('$name: Back on Settings goes Home, then double Back exits', (
      tester,
    ) async {
      var exits = 0;
      final shell = await _pump(
        tester,
        size: tv ? const Size(1920, 1080) : const Size(400, 800),
        tv: tv,
        onExit: () => exits++,
      );
      _select(tester, 'settings');
      await tester.pumpAndSettle();
      expect(shell.activeId, 'settings');

      await _back(tester);
      expect(shell.activeId, 'home');
      expect(exits, 0);

      await _back(tester);
      expect(exits, 0);
      expect(find.text('Press back again to exit'), findsOneWidget);
      await _back(tester);
      expect(exits, 1);
      await tester.pump(const Duration(seconds: 6));
    });

    testWidgets('$name: a second Back after 2 s asks again', (tester) async {
      var exits = 0;
      await _pump(
        tester,
        size: tv ? const Size(1920, 1080) : const Size(400, 800),
        tv: tv,
        onExit: () => exits++,
      );
      await _back(tester);
      await tester.pump(const Duration(milliseconds: 2500));
      await _back(tester);
      expect(exits, 0);
      await tester.pump(const Duration(seconds: 6));
    });
  }

  testWidgets(
    'tvOS: Home root Back is left to the system (no toast, no exit)',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      var exits = 0;
      final shell = await _pump(
        tester,
        size: const Size(1920, 1080),
        tv: true,
        exitOnRootBack: true,
        onExit: () => exits++,
      );
      _select(tester, 'settings');
      await tester.pumpAndSettle();
      await _back(tester);
      expect(shell.activeId, 'home');
      expect(find.text('Press back again to exit'), findsNothing);
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets('iOS phone: left-edge drag pops a pushed page', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await _pump(tester, size: const Size(400, 800), onExit: () {});
    await tester.tap(find.byKey(const ValueKey<String>('push-home')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('pushed')), findsOneWidget);
    await tester.dragFrom(const Offset(5, 400), const Offset(380, 0));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('pushed')), findsNothing);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('desktop: mouse back button and Alt+Left pop a pushed page', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    await _pump(tester, size: const Size(1280, 800), onExit: () {});
    final pushed = find.byKey(const ValueKey<String>('pushed'));

    await tester.tap(find.byKey(const ValueKey<String>('push-home')));
    await tester.pumpAndSettle();
    expect(pushed, findsOneWidget);
    final mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      buttons: kBackMouseButton,
    );
    await mouse.down(const Offset(600, 400));
    await mouse.up();
    await tester.pumpAndSettle();
    expect(pushed, findsNothing);

    await tester.tap(find.byKey(const ValueKey<String>('push-home')));
    await tester.pumpAndSettle();
    expect(pushed, findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pumpAndSettle();
    expect(pushed, findsNothing);
    debugDefaultTargetPlatformOverride = null;
  });
}
