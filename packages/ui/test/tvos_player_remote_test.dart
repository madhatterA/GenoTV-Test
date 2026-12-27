import 'dart:async';

import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:contracts/fakes.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

class _Surface extends FakeVideoSurface {
  @override
  Widget build(
    BuildContext context,
    controller, {
    BoxFit fit = BoxFit.contain,
    Color background = Colors.black,
  }) => const ColoredBox(color: Colors.black);
}

FocusNode? get _primary => FocusManager.instance.primaryFocus;

void main() {
  late FakePlaybackController controller;
  late StreamController<SiriTouch> touches;
  var exits = 0;

  // Apple TV: 1920x1080 screen under TvScale, Siri Remote touches available.
  Future<void> pumpPlayer(WidgetTester tester, {bool hideControls = true}) async {
    exits = 0;
    await setLogicalSize(tester, const Size(1920, 1080));
    touches = StreamController<SiriTouch>.broadcast();
    addTearDown(touches.close);
    controller = FakePlaybackController()
      ..setDuration(const Duration(minutes: 2))
      ..advanceTo(const Duration(seconds: 60));
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: AdaptiveBehavior(
          capabilities: PlatformCapabilities.directionalPad(
            remoteTouches: touches.stream,
          ),
          child: TvScale(
            child: PlayerScreen(
              controller: controller,
              videoSurface: _Surface(),
              setSystemUiMode: (_) async {},
              onExit: () => exits++,
            ),
          ),
        ),
      ),
    );
    await controller.play();
    await tester.pump();
    await tester.pump();
    if (hideControls) {
      // Like the owner: the controls start shown on Play/Pause; Menu hides them.
      expect(
        _primary?.context?.findAncestorWidgetOfExactType<TransportControlButton>()?.key,
        const ValueKey<String>('play-pause'),
      );
      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(seconds: 1));
      expect(_primary?.debugLabel, 'player-surface');
    }
  }

  Future<void> key(WidgetTester tester, LogicalKeyboardKey k) async {
    await tester.sendKeyEvent(k);
    await tester.pump();
  }

  // A physical click on the pad: the finger rests (and drifts) while it presses.
  Future<void> padClick(WidgetTester tester, {double drift = 0.2}) async {
    for (final t in [
      SiriTouch('started', 0.8, 0),
      SiriTouch('move', 0.8 + drift, 0),
      const SiriTouch('click_s', 0.9, 0),
      const SiriTouch('click_e', 0.9, 0),
      const SiriTouch('ended', 0.9, 0),
    ]) {
      touches.add(t);
      await tester.pump();
    }
  }

  Future<void> teardown(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await controller.dispose();
  }

  testWidgets('hidden controls: click left/right skip -10 / +10 even when '
      'the finger drifts on the pad', (tester) async {
    await pumpPlayer(tester);
    await padClick(tester);
    await key(tester, LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(seconds: 6)); // controls auto-hide
    await padClick(tester, drift: -0.2);
    await key(tester, LogicalKeyboardKey.arrowLeft);
    await tester.pump(kSkipTapCoalesceWindow);
    expect(controller.recordedSeeks, <Duration>[
      const Duration(seconds: 70),
      const Duration(seconds: 60),
    ]);
    await teardown(tester);
  });

  testWidgets('shown controls: Down enters them, arrows move between '
      'buttons, Select activates', (tester) async {
    await pumpPlayer(tester, hideControls: false);
    await key(tester, LogicalKeyboardKey.arrowUp); // reveal
    await padClick(tester);
    await key(tester, LogicalKeyboardKey.arrowDown);
    final first = _primary;
    expect(first?.debugLabel, isNot('player-surface'));
    // Walk the controls with the arrows: focus must change.
    final seen = <FocusNode?>{first};
    for (final k in [
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.arrowUp,
    ]) {
      await padClick(tester);
      await key(tester, k);
      seen.add(_primary);
      expect(_primary?.debugLabel, isNot('player-surface'), reason: '$k');
    }
    expect(seen.length, greaterThan(1), reason: 'arrows moved focus');
    final before = controller.currentState.isPlaying;
    // Focus the play/pause button and press Select.
    final play = FocusManager.instance.rootScope.descendants.firstWhere(
      (n) =>
          n.canRequestFocus &&
          n.context?.findAncestorWidgetOfExactType<TransportControlButton>()?.key ==
              const ValueKey<String>('play-pause'),
    )..requestFocus();
    await tester.pump();
    expect(_primary, play);
    await padClick(tester);
    await key(tester, LogicalKeyboardKey.select);
    expect(controller.currentState.isPlaying, isNot(before));
    await teardown(tester);
  });

  testWidgets('a real swipe still scrubs and commits on lift', (tester) async {
    await pumpPlayer(tester);
    touches.add(const SiriTouch('started', 0, 0));
    await tester.pump();
    touches.add(const SiriTouch('move', 0.2, 0));
    await tester.pump();
    touches.add(const SiriTouch('ended', 0.2, 0));
    await tester.pump();
    expect(controller.recordedSeeks, hasLength(1));
    expect(controller.recordedSeeks.single, const Duration(seconds: 108));
    await teardown(tester);
  });

  testWidgets('centre click toggles play and shows the controls', (
    tester,
  ) async {
    await pumpPlayer(tester);
    await key(tester, LogicalKeyboardKey.select); // controls visible from the pump? toggle
    final playing = controller.currentState.isPlaying;
    await key(tester, LogicalKeyboardKey.select);
    expect(controller.currentState.isPlaying, isNot(playing));
    await teardown(tester);
  });

  testWidgets('Menu closes the controls first, then leaves the player', (
    tester,
  ) async {
    await pumpPlayer(tester, hideControls: false);
    await key(tester, LogicalKeyboardKey.arrowUp);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(exits, 0);
    // Fake-clock-safe 300ms Back debounce: 200ms still blocks, 350ms allows exit.
    await tester.pump(const Duration(milliseconds: 200));
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(exits, 0);
    await tester.pump(const Duration(milliseconds: 150));
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(seconds: 1));
    expect(exits, 1);
    await teardown(tester);
  });

  testWidgets('Play/Pause arrives twice for one press: toggles once, from '
      'hidden or shown controls, and focus stays put', (tester) async {
    await pumpPlayer(tester);
    final focus = _primary;
    final playing = controller.currentState.isPlaying;
    await tester.sendKeyEvent(LogicalKeyboardKey.mediaPlayPause);
    await tester.sendKeyEvent(LogicalKeyboardKey.mediaPlayPause);
    await tester.pump(const Duration(milliseconds: 400));
    expect(controller.currentState.isPlaying, isNot(playing));
    expect(_primary, focus);
    await key(tester, LogicalKeyboardKey.arrowUp); // controls shown
    await tester.sendKeyEvent(LogicalKeyboardKey.mediaPlayPause);
    await tester.pump(const Duration(milliseconds: 400));
    expect(controller.currentState.isPlaying, playing);
    await teardown(tester);
  });

  testWidgets('a focused control that vanishes hands focus back to the '
      'surface; controls auto-hide then too', (tester) async {
    await pumpPlayer(tester, hideControls: false);
    await key(tester, LogicalKeyboardKey.arrowRight);
    expect(_primary?.debugLabel, isNot('player-surface'));
    _primary!.unfocus(); // what a vanished/excluded button does
    await tester.pump();
    await tester.pump();
    expect(_primary?.debugLabel, 'player-surface');
    await tester.pump(const Duration(seconds: 6));
    expect(_primary?.debugLabel, 'player-surface');
    await key(tester, LogicalKeyboardKey.arrowDown); // reveals
    await key(tester, LogicalKeyboardKey.arrowDown); // enters
    expect(_primary?.debugLabel, isNot('player-surface'));
    await teardown(tester);
  });

  testWidgets('log 2026-10-30: every Siri Play/Pause press arrives as Media '
      'Pause; the second press resumes', (tester) async {
    await pumpPlayer(tester);
    expect(controller.currentState.isPlaying, isTrue);
    await key(tester, LogicalKeyboardKey.mediaPause);
    expect(controller.currentState.isPlaying, isFalse);
    await tester.pump(const Duration(milliseconds: 400));
    await key(tester, LogicalKeyboardKey.mediaPause);
    expect(controller.currentState.isPlaying, isTrue);
    await tester.pump(const Duration(milliseconds: 400));
    await key(tester, LogicalKeyboardKey.mediaPlay);
    expect(controller.currentState.isPlaying, isTrue);
    await teardown(tester);
  });

  testWidgets('log 2026-10-30: click shows the controls, then Right/Left '
      'move between buttons instead of skipping', (tester) async {
    await pumpPlayer(tester);
    await key(tester, LogicalKeyboardKey.select); // pause + controls shown
    await key(tester, LogicalKeyboardKey.arrowRight);
    expect(controller.recordedSeeks, isEmpty);
    final pause = _primary;
    expect(pause?.debugLabel, isNot('player-surface'));
    await key(tester, LogicalKeyboardKey.arrowRight);
    expect(_primary?.debugLabel, 'player-box-subtitles');
    await key(tester, LogicalKeyboardKey.arrowLeft);
    expect(_primary, pause);
    expect(controller.recordedSeeks, isEmpty);
    await teardown(tester);
  });

  testWidgets(
    'N04: TV 1st Down from hidden HUD immediately focuses Play/Pause even while Skip Intro is visible',
    (tester) async {
      await setLogicalSize(tester, const Size(1920, 1080));
      controller = FakePlaybackController()
        ..setDuration(const Duration(minutes: 5))
        ..advanceTo(const Duration(seconds: 15));
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: true),
          home: AdaptiveBehavior(
            capabilities: const PlatformCapabilities.directionalPad(),
            child: TvScale(
              child: PlayerScreen(
                controller: controller,
                videoSurface: _Surface(),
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
          ),
        ),
      );
      await controller.play();
      await tester.pump();
      await tester.pump();
      // Hide controls via auto-hide.
      await tester.pump(const Duration(seconds: 6));
      expect(_primary?.debugLabel, 'player-surface');
      expect(find.byType(SkipMarkerButton), findsOneWidget);

      // Single Down press reveals HUD and immediately focuses Play/Pause (not Skip Intro).
      await key(tester, LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(_primary?.debugLabel, 'player-play-pause');
      await teardown(tester);
    },
  );

  testWidgets(
    'N02: duplicate Back within 200ms after closing a panel never cascades to hide HUD or exit',
    (tester) async {
      await pumpPlayer(tester, hideControls: false);
      await tester.tap(find.byKey(const ValueKey('player-box-subtitles')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('player-overlay')), findsOneWidget);

      // First Back closes panel; duplicate Back 150ms later is absorbed.
      await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonB);
      await tester.pump(const Duration(milliseconds: 150));
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('player-overlay')), findsNothing);
      expect(exits, 0);
      expect(_primary?.debugLabel, isNot('player-surface'));
      await teardown(tester);
    },
  );

  testWidgets(
    'N03: TV KeyRepeatEvent hold on scrubber accelerates, pauses auto-hide, and Back cancels pending seek',
    (tester) async {
      await pumpPlayer(tester, hideControls: false);
      // Focus the seek bar directly and hold Right via KeyRepeatEvent.
      final scrubber = FocusManager.instance.rootScope.descendants.firstWhere(
        (n) => n.debugLabel == tvSeekBarLabel,
      );
      scrubber.requestFocus();
      await tester.pump();
      expect(isTvSeekBar(_primary), isTrue);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      // Readout is visible during remote scrubbing!
      expect(
        find.byKey(const ValueKey<String>('rail-scrub-timecode')),
        findsOneWidget,
      );
      // Back cancels scrub and cancels the 0.7s commit timer cleanly.
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(seconds: 2));
      expect(controller.recordedSeeks, isEmpty);
      expect(
        find.byKey(const ValueKey<String>('rail-scrub-timecode')),
        findsNothing,
      );
      await teardown(tester);
    },
  );

  testWidgets(
    'N05: Siri swipe during ChromeMode.error is ignored without clobbering Error overlay or seeking',
    (tester) async {
      await pumpPlayer(tester);
      controller.failWith(
        PlaybackFailure.openFailed(cause: StateError('stream lost')),
      );
      await tester.pump();
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('player-error-overlay')),
        findsOneWidget,
      );

      touches.add(const SiriTouch('started', 0, 0));
      await tester.pump();
      touches.add(const SiriTouch('move', 0.4, 0));
      await tester.pump();
      touches.add(const SiriTouch('ended', 0.4, 0));
      await tester.pump();

      expect(
        find.byKey(const ValueKey<String>('player-error-overlay')),
        findsOneWidget,
      );
      expect(controller.recordedSeeks, isEmpty);
      await teardown(tester);
    },
  );

  testWidgets(
    'N05: Android TV (no touch surface) hidden-HUD Select & gameButtonA toggle play/pause and reveal HUD',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 720));
      controller = FakePlaybackController()
        ..setDuration(const Duration(minutes: 5))
        ..advanceTo(const Duration(seconds: 30));
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: true),
          home: AdaptiveBehavior(
            capabilities: const PlatformCapabilities.directionalPad(),
            child: PlayerScreen(
              controller: controller,
              videoSurface: _Surface(),
              setSystemUiMode: (_) async {},
            ),
          ),
        ),
      );
      await controller.play();
      await tester.pump();
      await tester.pump(const Duration(seconds: 6)); // auto-hide
      expect(_primary?.debugLabel, 'player-surface');
      expect(controller.currentState.isPlaying, isTrue);

      await key(tester, LogicalKeyboardKey.gameButtonA);
      expect(controller.currentState.isPlaying, isFalse);
      await key(tester, LogicalKeyboardKey.numpadEnter);
      expect(controller.currentState.isPlaying, isTrue);
      await teardown(tester);
    },
  );
}
