import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:contracts/fakes.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

// Part 07 p12: desktop player keys, fullscreen, seek badge, truthful volume,
// TV skip step and one-time hint.

class _Fake extends FakePlaybackController {
  final volumes = <double>[];
  @override
  Future<void> setVolume(double volume) async => volumes.add(volume);
}

class _Surface extends FakeVideoSurface {}

class _Prefs {
  double volume = 1;
  final saved = <double>[];
  final fullscreen = ValueNotifier<bool>(false);
  final seen = <String>{};
}

Future<_Fake> _open(
  WidgetTester tester,
  _Prefs prefs, {
  bool tv = false,
  Size size = const Size(1280, 800),
  VoidCallback? onExit,
}) async {
  await setLogicalSize(tester, size);
  final controller = _Fake();
  controller.setDuration(const Duration(minutes: 10));
  controller.advanceTo(const Duration(minutes: 5));
  await controller.play();
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppStrings.localizationsDelegates,
      supportedLocales: AppStrings.supportedLocales,
      theme: AppTheme.dark(tv: tv),
      home: AdaptiveBehavior(
        capabilities: tv
            ? const PlatformCapabilities.directionalPad()
            : const PlatformCapabilities(),
        child: HintsScope(
          seen: prefs.seen.contains,
          markSeen: prefs.seen.add,
          child: PlayerPrefsScope(
            volume: () => prefs.volume,
            saveVolume: (v) {
              prefs.volume = v;
              prefs.saved.add(v);
            },
            fullscreen: prefs.fullscreen,
            setFullscreen: (on) => prefs.fullscreen.value = on,
            child: PlayerScreen(
              controller: controller,
              videoSurface: _Surface(),
              setSystemUiMode: (_) async {},
              onExit: onExit,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 100));
  return controller;
}

Future<void> _hideControls(WidgetTester tester) =>
    tester.pump(const Duration(seconds: 6));

Future<void> _key(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pump(const Duration(milliseconds: 100));
}

final _badge = find.byKey(const ValueKey<String>('player-badge'));

void main() {
  testWidgets('F, double-click, button and Esc order for fullscreen', (
    tester,
  ) async {
    final prefs = _Prefs();
    var exits = 0;
    final controller = await _open(tester, prefs, onExit: () => exits++);
    await _key(tester, LogicalKeyboardKey.keyF);
    expect(prefs.fullscreen.value, isTrue);
    await _key(tester, LogicalKeyboardKey.keyF);
    expect(prefs.fullscreen.value, isFalse);
    // Double-click on the video (mouse).
    final centre = tester.getCenter(find.byType(PlayerGestureSurface));
    await tester.tapAt(centre, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(centre, kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 400));
    expect(prefs.fullscreen.value, isTrue);
    expect(controller.currentState.isPlaying, isTrue);
    // Esc: fullscreen first, a second Esc (after the 300 ms anti-cascade guard)
    // leaves the player.
    await _key(tester, LogicalKeyboardKey.escape);
    expect(prefs.fullscreen.value, isFalse);
    expect(exits, 0);
    await tester.pump(const Duration(milliseconds: 350));
    await _key(tester, LogicalKeyboardKey.escape);
    await tester.pump(const Duration(seconds: 1));
    expect(exits, 1);
    await controller.dispose();
  });

  testWidgets('Esc closes the player when the app was already fullscreen', (
    tester,
  ) async {
    final prefs = _Prefs();
    prefs.fullscreen.value = true;
    var exits = 0;
    final controller = await _open(tester, prefs, onExit: () => exits++);
    await _key(tester, LogicalKeyboardKey.escape);
    await tester.pump(const Duration(seconds: 1));
    expect(exits, 1);
    expect(prefs.fullscreen.value, isTrue);
    await controller.dispose();
  });

  testWidgets('F, F then Esc keeps the app fullscreen it had at open', (
    tester,
  ) async {
    final prefs = _Prefs();
    prefs.fullscreen.value = true;
    var exits = 0;
    final controller = await _open(tester, prefs, onExit: () => exits++);
    await _key(tester, LogicalKeyboardKey.keyF);
    await _key(tester, LogicalKeyboardKey.keyF);
    await _key(tester, LogicalKeyboardKey.escape);
    await tester.pump(const Duration(seconds: 1));
    expect(exits, 1);
    expect(prefs.fullscreen.value, isTrue);
    await controller.dispose();
  });

  testWidgets('the desktop control bar has no fullscreen-expand button', (
    tester,
  ) async {
    final controller = await _open(tester, _Prefs());
    expect(
      find.byKey(const ValueKey<String>('player-fullscreen')),
      findsNothing,
    );
    expect(find.bySemanticsLabel('Full screen'), findsNothing);
    await controller.dispose();
  });

  testWidgets('arrow keys seek 10 s with controls hidden and show a badge', (
    tester,
  ) async {
    final prefs = _Prefs();
    final controller = await _open(tester, prefs);
    await _hideControls(tester);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      controller.recordedSeeks.last,
      const Duration(minutes: 5, seconds: 10),
    );
    expect(find.text('+10 s'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('+20 s'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(_badge, findsNothing);
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('−10 s'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await controller.dispose();
  });

  testWidgets('volume keys, mute, and remembered level', (tester) async {
    final prefs = _Prefs()..volume = 0.5;
    var controller = await _open(tester, prefs);
    expect(controller.volumes.last, 0.5);
    Slider slider() => tester.widget<Slider>(find.byType(Slider));
    expect(slider().value, 0.5);
    // Hidden HUD: plain Up/Down adjust volume ±5%.
    await _hideControls(tester);
    await _key(tester, LogicalKeyboardKey.arrowUp);
    expect(controller.volumes.last, 0.55);
    expect(find.text('Volume 55%'), findsOneWidget);
    expect(slider().value, 0.55);
    await _key(tester, LogicalKeyboardKey.keyM);
    expect(controller.volumes.last, 0.0);
    expect(find.text('Muted'), findsOneWidget);
    await _key(tester, LogicalKeyboardKey.keyM);
    expect(controller.volumes.last, 0.55);
    expect(prefs.volume, 0.55);
    await tester.pump(const Duration(seconds: 2));
    // The next playback starts at the remembered level.
    await tester.pumpWidget(const SizedBox.shrink());
    await controller.dispose();
    controller = await _open(tester, prefs);
    expect(controller.volumes.first, 0.55);
    expect(slider().value, 0.55);
    await controller.dispose();
  });

  testWidgets('C toggles subtitles off and back to the last track', (
    tester,
  ) async {
    final prefs = _Prefs();
    final controller = await _open(tester, prefs);
    controller.setTracks(
      const TrackList(
        subtitle: [
          Track(id: 's1', type: TrackType.subtitle),
          Track(id: 's2', type: TrackType.subtitle),
        ],
      ),
    );
    await controller.selectTrack(
      const TrackSelection(subtitle: TrackChoice.specific('s2')),
    );
    await tester.pump();
    await _key(tester, LogicalKeyboardKey.keyC);
    expect(controller.currentState.selected.subtitle, const TrackChoice.off());
    await _key(tester, LogicalKeyboardKey.keyC);
    expect(
      controller.currentState.selected.subtitle,
      const TrackChoice.specific('s2'),
    );
    await controller.dispose();
  });

  testWidgets('TV: Left/Right seek 10 s with badge; hint shows once', (
    tester,
  ) async {
    final prefs = _Prefs();
    var controller = await _open(
      tester,
      prefs,
      tv: true,
      size: const Size(960, 540),
    );
    expect(
      find.text('◀ ▶ skip 10 s · hold to scrub · OK to confirm'),
      findsOneWidget,
    );
    expect(prefs.seen, contains('tvSeek'));
    await _hideControls(tester);
    await _key(tester, LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      controller.recordedSeeks.last,
      const Duration(minutes: 5, seconds: 10),
    );
    expect(find.text('+10 s'), findsOneWidget);
    await tester.pump(const Duration(seconds: 8));
    await tester.pumpWidget(const SizedBox.shrink());
    await controller.dispose();
    controller = await _open(
      tester,
      prefs,
      tv: true,
      size: const Size(960, 540),
    );
    expect(
      find.text('◀ ▶ skip 10 s · hold to scrub · OK to confirm'),
      findsNothing,
    );
    await tester.pump(const Duration(seconds: 8));
    await controller.dispose();
  });

  testWidgets(
    'N01: Desktop visible-HUD Down enters controls; arrows traverse without volume/seek hijacking; Shift+Up adjusts volume; keypress resets auto-hide',
    (tester) async {
      final prefs = _Prefs()..volume = 0.5;
      final controller = await _open(tester, prefs);
      // Wait 4s (just before 5s auto-hide) and press Shift+Up: volume rises AND
      // auto-hide resets for another 5s.
      await tester.pump(const Duration(seconds: 4));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await _key(tester, LogicalKeyboardKey.arrowUp);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      expect(controller.volumes.last, 0.55);
      await tester.pump(const Duration(seconds: 3));
      expect(
        find.byKey(const ValueKey<String>('player-desktop-pill')),
        findsOneWidget,
      );

      // Pressing Down from video surface enters HUD controls; once inside,
      // arrows traverse without hijacking volume or seeking.
      final volumesBefore = controller.volumes.length;
      final seeksBefore = controller.recordedSeeks.length;
      await _key(tester, LogicalKeyboardKey.arrowDown);
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'player-play-pause',
      );
      await _key(tester, LogicalKeyboardKey.arrowRight);
      await _key(tester, LogicalKeyboardKey.arrowLeft);
      expect(controller.volumes.length, volumesBefore);
      expect(controller.recordedSeeks.length, seeksBefore);

      // Hide HUD; Tab reveals HUD and enters controls.
      await _hideControls(tester);
      await _key(tester, LogicalKeyboardKey.tab);
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'player-play-pause',
      );
      await controller.dispose();
    },
  );

  testWidgets(
    'N02: Desktop Escape works with hidden HUD and when a control holds focus',
    (tester) async {
      final prefs = _Prefs();
      var exits = 0;
      var controller = await _open(tester, prefs, onExit: () => exits++);
      // Hidden HUD -> Escape exits player.
      await _hideControls(tester);
      await _key(tester, LogicalKeyboardKey.escape);
      await tester.pump(const Duration(seconds: 1));
      expect(exits, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      await controller.dispose();

      // Focused control button -> Escape exits player.
      exits = 0;
      controller = await _open(tester, prefs, onExit: () => exits++);
      await _key(tester, LogicalKeyboardKey.arrowDown);
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'player-play-pause',
      );
      await _key(tester, LogicalKeyboardKey.escape);
      await tester.pump(const Duration(seconds: 1));
      expect(exits, 1);
      await controller.dispose();
    },
  );

  testWidgets(
    'N05: mediaFastForward/mediaRewind show badges, stack, and are blocked when panel or error is open',
    (tester) async {
      final prefs = _Prefs();
      final controller = await _open(tester, prefs);
      await _key(tester, LogicalKeyboardKey.mediaFastForward);
      expect(
        controller.recordedSeeks.last,
        const Duration(minutes: 5, seconds: 30),
      );
      expect(find.text('+30 s'), findsOneWidget);

      await _key(tester, LogicalKeyboardKey.mediaFastForward);
      expect(
        controller.recordedSeeks.last,
        const Duration(minutes: 6),
      );
      expect(find.text('+60 s'), findsOneWidget);

      // Open options panel: media seek keys must NOT seek behind the panel.
      await tester.tap(find.byKey(const ValueKey<String>('player-box-options')));
      await tester.pumpAndSettle();
      final countWhilePanelOpen = controller.recordedSeeks.length;
      await _key(tester, LogicalKeyboardKey.mediaFastForward);
      await _key(tester, LogicalKeyboardKey.mediaRewind);
      expect(controller.recordedSeeks.length, countWhilePanelOpen);

      // Close panel, enter error overlay: media keys must NOT seek on error.
      await _key(tester, LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      controller.failWith(PlaybackFailure.openFailed(cause: StateError('err')));
      await tester.pump();
      await _key(tester, LogicalKeyboardKey.mediaFastForward);
      expect(controller.recordedSeeks.length, countWhilePanelOpen);
      await tester.pump(const Duration(seconds: 2));
      await controller.dispose();
    },
  );
}
