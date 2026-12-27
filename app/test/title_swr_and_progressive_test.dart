import 'dart:async';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:core/core.dart' show RequestCancelToken;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'package:video_player/catalogue_views.dart';

class _SwrClient extends TmdbClient {
  _SwrClient() : super(http: ProviderHttp());

  @override
  Future<TmdbTitlePage> titlePage({
    required bool isTv,
    int page = 1,
    List<int> genreIds = const [],
    List<int> keywordIds = const [],
    String? keywordName,
    String? contentClass,
    bool? isReleased,
    String? tag,
    double? minImdb,
    bool trending = false,
    String? countryCode,
    List<String> countryCodes = const [],
    int? yearFrom,
    int? yearTo,
    String sort = 'popularity',
    int? personId,
    bool crew = false,
    String? searchText,
    bool instant = false,
    int? searchLimit,
    RequestCancelToken? cancel,
  }) async => const TmdbTitlePage(items: <TmdbTitle>[]);
}

class _SwrCatalogue extends TmdbCatalogue {
  _SwrCatalogue() : super(client: _SwrClient());

  TmdbDetails? staleSeed;
  bool fresh = false;
  final revalidateGate = Completer<TmdbDetails?>();
  final seasonsGate = Completer<List<TmdbSeasonSummary>>();
  final episodesGate = Completer<List<MediaItem>>();
  int revalidateCalls = 0;
  final prefetchedIds = <String>[];

  @override
  TmdbDetails? peekDetails(String itemId) =>
      staleSeed?.item.id == itemId ? staleSeed : super.peekDetails(itemId);

  @override
  bool isDetailsFresh(String itemId) =>
      staleSeed?.item.id == itemId ? fresh : super.isDetailsFresh(itemId);

  @override
  Future<TmdbDetails?> revalidateDetails(MediaItem item) {
    revalidateCalls++;
    return revalidateGate.future;
  }

  @override
  void prefetchDetails(MediaItem item) {
    prefetchedIds.add(item.id);
  }

  @override
  Future<TmdbDetails> details(MediaItem item) async => TmdbDetails(
    item: item,
    overview: 'Core synopsis ready immediately.',
    genres: const ['Drama'],
  );

  @override
  Future<List<TmdbSeasonSummary>> seasons(MediaItem show) => seasonsGate.future;

  @override
  Future<List<MediaItem>> episodes(MediaItem show, int seasonNumber) =>
      episodesGate.future;

  @override
  Future<TitleRatings> ratings(TmdbDetails details) async =>
      const TitleRatings();
}

void main() {
  testWidgets(
    'SWR open renders cached stale details on frame 1 and updates smoothly after silent revalidation',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1440, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const movie = MediaItem(
        id: 'tmdb:movie:550',
        title: 'Fight Club',
        kind: MediaKind.movie,
        tmdbId: 550,
        year: 1999,
      );
      final catalogue = _SwrCatalogue()
        ..staleSeed = const TmdbDetails(
          item: movie,
          overview: 'Stale cached plot.',
          genres: ['Thriller'],
        )
        ..fresh = false;
      addTearDown(catalogue.dispose);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => openTmdbDetail(
                  context,
                  catalogue: catalogue,
                  item: movie,
                  onPlayMovie: (_, _) {},
                  onPlayEpisode: (_, _, _) {},
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pump();
      await tester.pump();

      // Frame 1 shows cached synopsis immediately with loading == false.
      final initialScreen = tester.widget<MovieDetailScreen>(
        find.byType(MovieDetailScreen),
      );
      expect(initialScreen.loading, isFalse);
      expect(find.text('Stale cached plot.'), findsOneWidget);
      expect(catalogue.revalidateCalls, 1);

      // Background revalidation delivers newer overview without flashing a loader.
      catalogue.revalidateGate.complete(
        const TmdbDetails(
          item: movie,
          overview: 'Updated live plot.',
          genres: ['Drama'],
        ),
      );
      await tester.pumpAndSettle();

      final updatedScreen = tester.widget<MovieDetailScreen>(
        find.byType(MovieDetailScreen),
      );
      expect(updatedScreen.loading, isFalse);
      expect(find.text('Updated live plot.'), findsOneWidget);
    },
  );

  testWidgets(
    'TV series renders core details immediately without waiting for seasons/episodes',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1440, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const show = MediaItem(
        id: 'tmdb:tv:1396',
        title: 'Breaking Bad',
        kind: MediaKind.episode,
        tmdbId: 1396,
        year: 2008,
      );
      final catalogue = _SwrCatalogue();
      addTearDown(catalogue.dispose);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => openTmdbDetail(
                  context,
                  catalogue: catalogue,
                  item: show,
                  onPlayMovie: (_, _) {},
                  onPlayEpisode: (_, _, _) {},
                ),
                child: const Text('Open TV'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open TV'));
      await tester.pump();
      await tester.pump();
      await tester.pump();

      // Core details are interactive immediately even while seasons/episodes block.
      final screen = tester.widget<SeriesDetailScreen>(
        find.byType(SeriesDetailScreen),
      );
      expect(screen.loading, isFalse);
      expect(find.text('Core synopsis ready immediately.'), findsOneWidget);

      // Now seasons + episodes arrive progressively on the same page.
      catalogue.seasonsGate.complete(const [
        TmdbSeasonSummary(number: 1, name: 'Season 1', episodeCount: 1),
      ]);
      catalogue.episodesGate.complete(const [
        MediaItem(
          id: 'tmdb:tv:1396:s1e1',
          title: 'Breaking Bad',
          kind: MediaKind.episode,
          subtitle: 'S01E01 · Pilot',
          seasonNumber: 1,
          episodeNumber: 1,
          tmdbId: 1396,
        ),
      ]);
      await tester.pumpAndSettle();

      expect(find.textContaining('Pilot'), findsOneWidget);
      expect(find.text('Core synopsis ready immediately.'), findsOneWidget);
    },
  );

  testWidgets(
    'hover predictive prefetch debounces 180 ms and cancels rapid sweeps',
    (tester) async {
      final catalogue = _SwrCatalogue();
      addTearDown(catalogue.dispose);
      final prefetcher = FocusDwellPrefetcher(catalogue: catalogue);
      addTearDown(prefetcher.dispose);

      late BuildContext ctx;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              ctx = context;
              return const SizedBox.expand();
            },
          ),
        ),
      );

      for (var i = 1; i <= 5; i++) {
        prefetcher.hover(
          ctx,
          MediaItem(
            id: 'tmdb:movie:$i',
            title: 'Movie $i',
            kind: MediaKind.movie,
            tmdbId: i,
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(catalogue.prefetchedIds, isEmpty);

      await tester.pump(const Duration(milliseconds: 200));
      expect(catalogue.prefetchedIds, ['tmdb:movie:5']);
    },
  );
}
