import 'dart:ui' as ui;

import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

Widget _screen() => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  theme: AppTheme.dark(tv: false),
  home: PlaySourceScreen(
    title: 'Loki S02E03',
    subtitle: 'Season 2',
    providers: const [
      UiProviderOption(id: 'a', name: 'CCloud', state: UiProviderState.ready),
    ],
    selectedProviderId: 'a',
    streams: UiStreamListReady([
      for (final q in ['1080p', '720p', '480p'])
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('https://x.example/$q.mkv'),
          label: 'CCloud $q',
          quality: q,
        ),
    ]),
    onProviderSelected: (_) {},
    onStreamSelected: (_) {},
    onBack: () {},
    onOtherSources: () {},
  ),
);

void main() {
  Future<void> shot(WidgetTester tester, String name) async {
    await tester.runAsync(() async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byType(RepaintBoundary).first,
      );
      final image = await boundary.toImage();
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      // ignore: avoid_print
      print('SHOT $name ${bytes!.lengthInBytes}');
    });
  }

  testWidgets('landscape phone 844x390: title in a side column, list gets the height', (tester) async {
    tester.view.physicalSize = const Size(844, 390);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_screen());
    await tester.pumpAndSettle();
    final side = tester.getRect(find.byKey(const ValueKey('play-source-side-title')));
    final title = tester.getRect(find.byKey(const ValueKey('play-source-title')));
    final best = tester.getRect(find.byKey(const ValueKey('stream-play-best')));
    expect(side.width, lessThanOrEqualTo(844 * 0.35));
    expect(title.top, lessThan(100), reason: 'title at the top, not mid-screen');
    expect(best.left, greaterThanOrEqualTo(side.right));
    // all three streams + Play best are reachable without a long scroll: the list starts near the top
    expect(best.top, lessThan(160));
    await shot(tester, '844x390');
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/play_source_landscape_844x390.png'));
  });

  testWidgets('portrait phone 390x844 keeps the stacked header', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_screen());
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('play-source-side-title')), findsNothing);
    final title = tester.getRect(find.byKey(const ValueKey('play-source-title')));
    final best = tester.getRect(find.byKey(const ValueKey('stream-play-best')));
    expect(best.top, greaterThan(title.bottom));
  });
}
