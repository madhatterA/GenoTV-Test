import 'dart:async';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'package:video_player/catalogue_views.dart';

const _movie = MediaItem(
  id: 'tmdb:movie:42',
  title: 'Card title',
  kind: MediaKind.movie,
  year: 1999,
  tmdbId: 42,
);

class _Catalogue extends TmdbCatalogue {
  _Catalogue() : super(client: TmdbClient(http: ProviderHttp()));
  final gate = Completer<void>();
  bool fail = false;

  @override
  Future<TmdbDetails> details(MediaItem item) async {
    await gate.future;
    if (fail) throw const ContentSourceFailure.notFound();
    return TmdbDetails(
      item: MediaItem(
        id: item.id,
        title: 'Card title',
        kind: item.kind,
        year: item.year,
        tmdbId: item.tmdbId,
      ),
      overview: 'The plot.',
    );
  }

  @override
  Future<List<TmdbSeasonSummary>> seasons(MediaItem show) async => const [];

  @override
  Future<TitleRatings> ratings(TmdbDetails details) async =>
      const TitleRatings();
}

Future<_Catalogue> _open(
  WidgetTester tester, {
  bool fail = false,
  MediaItem item = _movie,
}) async {
  await tester.binding.setSurfaceSize(const Size(1440, 1000));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final catalogue = _Catalogue()..fail = fail;
  addTearDown(catalogue.dispose);
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: const [AppStrings.delegate],
      theme: AppTheme.dark(tv: false),
      navigatorObservers: [InputTimingObserver()],
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => openTmdbDetail(
              context,
              catalogue: catalogue,
              item: item,
              onPlayMovie: (_, _) {},
              onPlayEpisode: (_, _, _) {},
            ),
            child: const Text('Open detail'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open detail'));
  await tester.pump(); // the press
  return catalogue;
}

void main() {
  const page = ValueKey<String>('detail-page');

  testWidgets(
    'the page exists one frame after the press, with a catalogue that never answers',
    (tester) async {
      await _open(tester);
      await tester.pump(); // one frame: the route is built
      expect(find.byKey(page), findsOneWidget);
      expect(
        find.text('Card title'),
        findsWidgets,
      ); // the card's title is shown
      expect(find.text('The plot.'), findsNothing);
      final play = find.byKey(const ValueKey<String>('detail-play-action'));
      expect(play, findsOneWidget);
    },
  );

  testWidgets('the page fills in when the details arrive', (tester) async {
    final catalogue = await _open(tester);
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('The plot.'), findsNothing);
    catalogue.gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('The plot.'), findsOneWidget);
    expect(find.byKey(page), findsOneWidget);
  });

  testWidgets('back while loading leaves nothing behind', (tester) async {
    final catalogue = await _open(tester);
    await tester.pump(const Duration(milliseconds: 500));
    Navigator.of(tester.element(find.byKey(page))).pop();
    await tester.pumpAndSettle();
    catalogue.gate.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(page), findsNothing);
    expect(find.text('Open detail'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a failed load removes the page and shows the error', (
    tester,
  ) async {
    final catalogue = await _open(tester, fail: true);
    await tester.pump(const Duration(milliseconds: 500));
    catalogue.gate.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(page), findsNothing);
    expect(find.text('Open detail'), findsOneWidget);
  });

  testWidgets(
    'a series page also opens at once and fills when episodes arrive',
    (tester) async {
      final catalogue = await _open(
        tester,
        item: const MediaItem(
          id: 'tmdb:tv:7',
          title: 'Series card',
          kind: MediaKind.episode,
          tmdbId: 7,
        ),
      );
      await tester.pump();
      const series = ValueKey<String>('series-detail-page');
      expect(find.byKey(series), findsOneWidget);
      expect(find.text('Series card'), findsWidgets);
      catalogue.gate.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(series), findsOneWidget);
      expect(find.text('The plot.'), findsOneWidget);
    },
  );
}
