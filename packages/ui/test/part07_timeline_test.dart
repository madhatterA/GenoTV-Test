import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:contracts/fakes.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

// Part 07 p13: tap/click-to-seek and desktop hover preview on the timeline.

const _duration = Duration(minutes: 10);

Widget _rail({
  required List<String> log,
  bool hover = false,
  Duration position = Duration.zero,
}) => MaterialApp(
  localizationsDelegates: AppStrings.localizationsDelegates,
  supportedLocales: AppStrings.supportedLocales,
  theme: AppTheme.dark(tv: false),
  home: Scaffold(
    body: Center(
      child: SizedBox(
        width: 400,
        child: ProgressRail(
          position: position,
          duration: _duration,
          hoverPreview: hover,
          onScrubUpdate: (t) => log.add('update ${t.inSeconds}'),
          onScrubEnd: (t) => log.add('end ${t.inSeconds}'),
        ),
      ),
    ),
  ),
);

final _track = find.byKey(const ValueKey<String>('progress-rail-track'));
final _overlay = find.byKey(const ValueKey<String>('scrub-overlay-fade'));

double _opacity(WidgetTester tester) =>
    tester.widget<AnimatedOpacity>(_overlay).opacity;

void main() {
  testWidgets('tap at 25% seeks to 25% (any pointer)', (tester) async {
    final log = <String>[];
    await tester.pumpWidget(_rail(log: log));
    final box = tester.getRect(_track);
    await tester.tapAt(Offset(box.left + box.width * 0.25, box.center.dy));
    await tester.pump();
    expect(log.last, 'end 150');
  });

  testWidgets('hover at 50% shows preview and requests that frame; exit hides',
      (tester) async {
    final log = <String>[];
    await tester.pumpWidget(_rail(log: log, hover: true));
    final box = tester.getRect(_track);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(Offset(box.left + box.width * 0.5, box.center.dy));
    await tester.pump();
    expect(log, contains('update 300'));
    expect(_opacity(tester), 1);
    expect(find.text('5:00'), findsWidgets);
    await mouse.moveTo(const Offset(5, 5));
    await tester.pump();
    expect(_opacity(tester), 0);
    expect(log.where((e) => e.startsWith('end')), isEmpty);
  });

  testWidgets('no hover preview when not enabled (phone/TV)', (tester) async {
    final log = <String>[];
    await tester.pumpWidget(_rail(log: log));
    final box = tester.getRect(_track);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(Offset(box.left + box.width * 0.5, box.center.dy));
    await tester.pump();
    expect(log, isEmpty);
    expect(_opacity(tester), 0);
  });

  testWidgets('drag still scrubs and seeks once, no tap seek', (tester) async {
    final log = <String>[];
    await tester.pumpWidget(_rail(log: log));
    final box = tester.getRect(_track);
    final start = Offset(box.left + 100, box.center.dy);
    await tester.dragFrom(start, const Offset(100, 0));
    await tester.pump();
    expect(log.where((e) => e.startsWith('end')).length, 1);
    expect(log.last, startsWith('end'));
  });

  for (final desktop in [true, false]) {
    testWidgets('player ${desktop ? "desktop" : "phone"}: tap rail seeks 25%',
        (tester) async {
      await setLogicalSize(
          tester, desktop ? const Size(1280, 800) : const Size(390, 844));
      final controller = FakePlaybackController()
        ..setDuration(_duration)
        ..advanceTo(const Duration(minutes: 5));
      await controller.play();
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppStrings.localizationsDelegates,
          supportedLocales: AppStrings.supportedLocales,
          theme: AppTheme.dark(tv: false),
          home: AdaptiveBehavior(
            capabilities: const PlatformCapabilities(),
            child: PlayerScreen(
              controller: controller,
              videoSurface: FakeVideoSurface(),
              setSystemUiMode: (_) async {},
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      final box = tester.getRect(_track);
      await tester.tapAt(Offset(box.left + box.width * 0.25, box.center.dy));
      await tester.pump(const Duration(milliseconds: 100));
      final pos = controller.currentState.position.inMilliseconds;
      expect(pos, closeTo(_duration.inMilliseconds * 0.25, 1500));
    });
  }
}
