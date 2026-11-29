import 'package:contracts/fakes.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

// Part 01 p11: a tap on the video while a player panel is open only closes
// the panel; with no panel open it toggles the controls as before.
// The video's double-tap (seek) recogniser delays a single tap by ~300 ms.
const _doubleTapWait = Duration(milliseconds: 400);

void main() {
  Future<FakePlaybackController> open(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    final controller = FakePlaybackController();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: PlayerScreen(
          controller: controller,
          videoSurface: FakeVideoSurface(),
        ),
      ),
    );
    await tester.pump();
    return controller;
  }

  final panel = find.byKey(const ValueKey<String>('player-overlay'));
  // Top-left of the video: outside every panel and control.
  const video = Offset(100, 400);

  for (final name in ['subtitles', 'options']) {
    testWidgets('tapping the video closes the $name panel', (tester) async {
      await open(tester);
      await tester.tap(find.byKey(ValueKey<String>('player-box-$name')));
      await tester.pumpAndSettle();
      expect(panel, findsOneWidget);
      await tester.tapAt(video);
      await tester.pump(_doubleTapWait);
      await tester.pumpAndSettle();
      expect(panel, findsNothing);
    });
  }

  testWidgets('tapping the video with no panel still toggles the controls', (
    tester,
  ) async {
    await open(tester);
    bool railOn() => tester
        .widget<TransportControlButton>(
          find.byKey(const ValueKey<String>('player-box-options')),
        )
        .touchTargetEnabled;
    final before = railOn();
    await tester.tapAt(video);
    await tester.pump(_doubleTapWait);
    await tester.pumpAndSettle();
    expect(railOn(), !before);
    await tester.tapAt(video);
    await tester.pump(_doubleTapWait);
    await tester.pumpAndSettle();
    expect(railOn(), before);
  });
}
