import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:contracts/fakes.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

// Part 07 p14: phone volume/brightness swipes with level HUD, double-tap badge,
// fill/fit button and pinch. None of it on desktop or TV.

class _Fake extends FakePlaybackController {
  final volumes = <double>[];
  @override
  Future<void> setVolume(double volume) async => volumes.add(volume);
}

class _Bright {
  double level = 0.5;
  final sets = <double>[];
  int restores = 0;
}

Future<_Fake> _open(
  WidgetTester tester,
  _Bright bright, {
  FormFactor form = FormFactor.phone,
  bool scope = true,
  List<double>? saved,
}) async {
  final size = form == FormFactor.phone
      ? const Size(390, 844)
      : const Size(1280, 800);
  await setLogicalSize(tester, size);
  final controller = _Fake()..setDuration(const Duration(minutes: 10));
  controller.advanceTo(const Duration(minutes: 5));
  await controller.play();
  Widget screen = PlayerPrefsScope(
    volume: () => 0.5,
    saveVolume: (v) => saved?.add(v),
    fullscreen: ValueNotifier<bool>(false),
    setFullscreen: (_) {},
    child: PlayerScreen(
      controller: controller,
      videoSurface: FakeVideoSurface(),
      setSystemUiMode: (_) async {},
      formFactor: form,
    ),
  );
  if (scope) {
    screen = BrightnessScope(
      current: () async => bright.level,
      set: bright.sets.add,
      restore: () => bright.restores++,
      child: screen,
    );
  }
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppStrings.localizationsDelegates,
      supportedLocales: AppStrings.supportedLocales,
      theme: AppTheme.dark(tv: false),
      home: AdaptiveBehavior(
        capabilities: const PlatformCapabilities(),
        child: screen,
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 100));
  return controller;
}

final _hudText = find.byKey(const ValueKey<String>('level-hud-text'));

void main() {
  testWidgets('right-half swipe up changes volume with a HUD, saved at end', (
    tester,
  ) async {
    final saved = <double>[];
    final c = await _open(tester, _Bright(), saved: saved);
    await tester.dragFrom(const Offset(300, 500), const Offset(0, -150));
    await tester.pump(const Duration(milliseconds: 50));
    expect(c.volumes.last, greaterThan(0.5));
    expect(find.byKey(const ValueKey('level-hud-volume')), findsOneWidget);
    expect(
      tester
          .widget<Text>(
            find.descendant(of: _hudText, matching: find.byType(Text)).first,
          )
          .data,
      contains('%'),
    );
    expect(saved, isNotEmpty);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('left-half swipe changes brightness; restored on close', (
    tester,
  ) async {
    final b = _Bright();
    final c = await _open(tester, b);
    await tester.dragFrom(const Offset(80, 500), const Offset(0, -150));
    await tester.pump(const Duration(milliseconds: 50));
    expect(b.sets, isNotEmpty);
    expect(b.sets.last, greaterThan(0.5));
    expect(c.volumes.where((v) => v != 0.5), isEmpty);
    expect(find.byKey(const ValueKey('level-hud-brightness')), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpWidget(const SizedBox());
    expect(b.restores, 1);
  });

  testWidgets('a swipe starting at the top edge is ignored', (tester) async {
    final b = _Bright();
    final c = await _open(tester, b);
    await tester.dragFrom(const Offset(300, 20), const Offset(0, 150));
    await tester.pump(const Duration(milliseconds: 50));
    expect(c.volumes.where((v) => v != 0.5), isEmpty);
    expect(b.sets, isEmpty);
  });

  testWidgets('double-tap shows the seek badge', (tester) async {
    await _open(tester, _Bright());
    await tester.tapAt(const Offset(40, 300));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(const Offset(40, 300));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const ValueKey('player-badge')), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('fill/fit button and pinch call setFillScreen', (tester) async {
    final c = await _open(tester, _Bright());
    await tester.tap(find.byKey(const ValueKey('player-fill')));
    await tester.pump();
    expect(c.recordedFillScreen, [true]);
    await tester.tap(find.byKey(const ValueKey('player-fill')));
    await tester.pump();
    expect(c.recordedFillScreen, [true, false]);
    // Pinch out on the video, away from the controls.
    final a = await tester.startGesture(const Offset(180, 200));
    final b = await tester.startGesture(const Offset(210, 200));
    await a.moveTo(const Offset(80, 200));
    await b.moveTo(const Offset(310, 200));
    await a.up();
    await b.up();
    await tester.pump();
    expect(c.recordedFillScreen.last, isTrue);
    final p = await tester.startGesture(const Offset(80, 200));
    final q = await tester.startGesture(const Offset(310, 200));
    await p.moveTo(const Offset(180, 200));
    await q.moveTo(const Offset(210, 200));
    await p.up();
    await q.up();
    await tester.pump();
    expect(c.recordedFillScreen.last, isFalse);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets(
    'no swipes or fill button on desktop',
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    (tester) async {
    final b = _Bright();
    final c = await _open(tester, b, form: FormFactor.desktop);
    await tester.dragFrom(const Offset(900, 400), const Offset(0, -150));
    await tester.dragFrom(const Offset(80, 400), const Offset(0, -150));
    await tester.pump(const Duration(milliseconds: 50));
    expect(c.volumes.where((v) => v != 0.5), isEmpty);
    expect(b.sets, isEmpty);
    expect(find.byKey(const ValueKey('player-fill')), findsNothing);
    expect(find.byKey(const ValueKey('level-hud-volume')), findsNothing);
  });

  testWidgets('no brightness swipe without the platform capability', (
    tester,
  ) async {
    final b = _Bright();
    await _open(tester, b, scope: false);
    await tester.dragFrom(const Offset(80, 500), const Offset(0, -150));
    await tester.pump(const Duration(milliseconds: 50));
    expect(b.sets, isEmpty);
    expect(find.byKey(const ValueKey('level-hud-brightness')), findsNothing);
  });

  testWidgets('tablet in touch mode on Android gets volume and brightness swipes', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(1024, 768));
    final b = _Bright();
    final c = _Fake()..setDuration(const Duration(minutes: 10));
    addTearDown(c.dispose);
    c.advanceTo(const Duration(minutes: 5));
    await c.play();
    final inputMode = ValueNotifier<InputMode>(InputMode.touch);
    addTearDown(inputMode.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppStrings.localizationsDelegates,
        supportedLocales: AppStrings.supportedLocales,
        theme: AppTheme.dark(tv: false),
        home: AdaptiveBehavior(
          capabilities: const PlatformCapabilities.touch(),
          inputModeNotifier: inputMode,
          child: BrightnessScope(
            current: () async => b.level,
            set: b.sets.add,
            restore: () => b.restores++,
            child: PlayerPrefsScope(
              volume: () => 0.5,
              saveVolume: (_) {},
              fullscreen: ValueNotifier<bool>(false),
              setFullscreen: (_) {},
              child: PlayerScreen(
                controller: c,
                videoSurface: FakeVideoSurface(),
                setSystemUiMode: (_) async {},
                formFactor: FormFactor.desktop,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await tester.dragFrom(const Offset(850, 400), const Offset(0, -150));
    await tester.pump(const Duration(milliseconds: 50));
    expect(c.volumes.last, greaterThan(0.5));
    await tester.dragFrom(const Offset(100, 400), const Offset(0, -150));
    await tester.pump(const Duration(milliseconds: 50));
    expect(b.sets, isNotEmpty);
  });
}
