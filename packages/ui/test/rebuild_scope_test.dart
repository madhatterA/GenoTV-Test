import 'package:contracts/fakes.dart';
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/fixture_artwork.dart';
import 'support/surface_size.dart';

// Part 08 ch01 p04: counts the widgets rebuilt per playback-position tick.
void main() {
  testWidgets('a position tick rebuilds only the progress row', (tester) async {
    await setLogicalSize(tester, const Size(1280, 800));
    final controller = FakePlaybackController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: PlayerScreen(
          controller: controller,
          videoSurface: FakeVideoSurface(),
          setSystemUiMode: (_) async {},
        ),
      ),
    );
    controller.advanceTo(const Duration(seconds: 1));
    await tester.pump();

    final rebuilt = <String>[];
    debugOnRebuildDirtyWidget = (element, builtOnce) =>
        rebuilt.add(element.widget.runtimeType.toString());
    addTearDown(() => debugOnRebuildDirtyWidget = null);
    for (var tick = 2; tick < 12; tick++) {
      controller.advanceTo(Duration(seconds: tick));
      await tester.pump();
    }
    debugOnRebuildDirtyWidget = null;

    final counts = <String, int>{};
    for (final name in rebuilt) {
      counts[name] = (counts[name] ?? 0) + 1;
    }
    // Before: 71.5 widgets per tick (whole chrome). After: 5.
    expect(rebuilt.length / 10, lessThanOrEqualTo(5), reason: '$counts');
    expect(counts.keys, isNot(contains('PlayerDesktopPill')));
    expect(counts.keys, isNot(contains('FakeVideoSurface')));
    expect(counts.keys, contains('ProgressRail'));
    expect(
      find.byKey(const ValueKey<String>('player-progress-repaint-boundary')),
      findsOneWidget,
    );
  });

  testWidgets('an input-mode switch rebuilds only focus-ring widgets', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(1280, 800));
    final resolver = await loadFixtureArtworkResolver(tester);
    await tester.pumpWidget(
      ArtworkResolverScope(
        resolver: resolver,
        child: MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: AdaptiveBehavior(
            child: Scaffold(
              body: HomeScreen(
                viewModel: HomeViewModel(rows: fixtureHomeRows()),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));

    final rebuilt = <String>[];
    debugOnRebuildDirtyWidget = (element, builtOnce) =>
        rebuilt.add(element.widget.runtimeType.toString());
    addTearDown(() => debugOnRebuildDirtyWidget = null);
    // Mouse (desktop default) -> touch: a pure input-mode switch.
    final touch = TestPointer(7, PointerDeviceKind.touch);
    await tester.sendEventToBinding(touch.down(const Offset(1, 1)));
    await tester.sendEventToBinding(touch.up());
    await tester.pump();
    debugOnRebuildDirtyWidget = null;

    final counts = <String, int>{};
    for (final name in rebuilt) {
      counts[name] = (counts[name] ?? 0) + 1;
    }
    // Before: 430 widgets (Home, rows, hero, artwork). After: 147, all focus
    // ring / hover / hit-target readers.
    expect(rebuilt.length, lessThanOrEqualTo(150), reason: '$counts');
    expect(counts.keys, isNot(contains('HomeScreen')));
    expect(counts.keys, isNot(contains('ArtworkView')));
  });
}
