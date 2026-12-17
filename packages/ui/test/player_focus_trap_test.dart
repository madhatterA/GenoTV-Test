import 'package:contracts/fakes.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

void main() {
  mouseTests();
  testWidgets('a page under the player cannot take focus from the video', (
    tester,
  ) async {
    final poster = FocusNode(debugLabel: 'poster-behind');
    addTearDown(poster.dispose);
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        home: Scaffold(
          body: Focus(focusNode: poster, child: const Text('home')),
        ),
      ),
    );
    nav.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          body: PlayerGestureSurface(
            chromeVisible: false,
            onToggleChrome: () {},
            onRevealChrome: () {},
            onPlayPause: () {},
            onSeekBackward: () {},
            onSeekForward: () {},
            child: const SizedBox.expand(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'player-surface');

    poster.requestFocus();
    await tester.pump();
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'player-surface');
  });

  testWidgets(
    'N04: Desktop hidden HUD excludes controls from focus and returns focus to surface on hide',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 800));
      final controller = FakePlaybackController()
        ..setDuration(const Duration(minutes: 10))
        ..advanceTo(const Duration(seconds: 20));
      await controller.play();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: PlayerScreen(
            controller: controller,
            videoSurface: const FakeVideoSurface(),
            formFactor: FormFactor.desktop,
            setSystemUiMode: (_) async {},
            markers: const <UiMarker>[
              UiMarker(
                id: 'intro',
                kind: UiMarkerKind.intro,
                start: Duration(seconds: 5),
                end: Duration(seconds: 60),
              ),
            ],
          ),
        ),
      );
      await tester.pump();
      // Enter HUD controls via Down.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'player-play-pause',
      );
      // Let HUD auto-hide after 5s: focus returns cleanly to player-surface.
      await tester.pump(const Duration(seconds: 6));
      await tester.pump();
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'player-surface');
      // Hidden player-back and rail buttons must not accept focus while hidden.
      final backNode = FocusManager.instance.rootScope.descendants.firstWhere(
        (n) => n.debugLabel == 'player-back',
      );
      expect(backNode.canRequestFocus, isFalse);
    },
  );

  testWidgets(
    'N04: opening a panel excludes SkipMarkerButton and rail from focus on Desktop',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 800));
      final controller = FakePlaybackController()
        ..setDuration(const Duration(minutes: 10))
        ..advanceTo(const Duration(seconds: 20));
      await controller.play();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: PlayerScreen(
            controller: controller,
            videoSurface: const FakeVideoSurface(),
            formFactor: FormFactor.desktop,
            setSystemUiMode: (_) async {},
            markers: const <UiMarker>[
              UiMarker(
                id: 'intro',
                kind: UiMarkerKind.intro,
                start: Duration(seconds: 5),
                end: Duration(seconds: 60),
              ),
            ],
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('player-box-options')));
      await tester.pumpAndSettle();

      final skipNode = FocusManager.instance.rootScope.descendants
          .where((n) => n.debugLabel == 'skip-pill')
          .firstOrNull;
      expect(skipNode?.canRequestFocus ?? false, isFalse);
      final backNode = FocusManager.instance.rootScope.descendants.firstWhere(
        (n) => n.debugLabel == 'player-back',
      );
      expect(backNode.canRequestFocus, isFalse);
    },
  );
}

void mouseTests() {
  testWidgets('moving the mouse over the video reveals the hidden controls', (
    tester,
  ) async {
    var reveals = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: PlayerGestureSurface(
          chromeVisible: false,
          onToggleChrome: () {},
          onRevealChrome: () => reveals++,
          onPlayPause: () {},
          onSeekBackward: () {},
          onSeekForward: () {},
          child: const SizedBox.expand(),
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: const Offset(10, 10));
    await mouse.moveTo(const Offset(200, 200));
    expect(reveals, greaterThan(0));
  });
}
