import 'dart:async';
import 'dart:convert';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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

class _FakeTmdbClient extends TmdbClient {
  _FakeTmdbClient() : super(http: ProviderHttp());

  @override
  Future<List<TmdbNamedId>> genres({required bool isTv}) async =>
      const <TmdbNamedId>[];

  @override
  Future<List<TmdbCountry>> countries() async => const <TmdbCountry>[];

  @override
  Future<({int movies, int tv})> personCreditCounts(
    int personId, {
    bool crew = false,
  }) async => (movies: 1, tv: 0);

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
    bool trending = false,
    String? countryCode,
    List<String> countryCodes = const [],
    int? yearFrom,
    int? yearTo,
    double? minImdb,
    String sort = 'popularity',
    int? personId,
    bool crew = false,
    String? searchText,
    bool instant = false,
    int? searchLimit,
    RequestCancelToken? cancel,
  }) async => const TmdbTitlePage(
    items: <TmdbTitle>[
      TmdbTitle(
        id: 42,
        isTv: false,
        title: 'Card title',
        year: 1999,
      ),
    ],
    nextPage: null,
  );
}

class _Catalogue extends TmdbCatalogue {
  _Catalogue() : super(client: _FakeTmdbClient());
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
      people: const <TmdbPerson>[
        TmdbPerson('Test Actor', 'Lead', null, id: 19272),
      ],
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

  testWidgets(
    'P16: double-tapping a poster 50ms apart pushes 1 detail route and 1 Back returns Home',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(400, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final catalogue = _Catalogue();
      addTearDown(catalogue.dispose);
      final pushed = <String?>[];
      final observer = _PushObserver(pushed);
      BuildContext? homeContext;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          navigatorObservers: <NavigatorObserver>[
            InputTimingObserver(),
            observer,
          ],
          home: AdaptiveBehavior(
            capabilities: const PlatformCapabilities.touch(),
            child: Builder(
              builder: (context) {
                homeContext = context;
                return Scaffold(
                  body: TextButton(
                    onPressed: () => openTmdbDetail(
                      context,
                      catalogue: catalogue,
                      item: _movie,
                      onPlayMovie: (_, _) {},
                      onPlayEpisode: (_, _, _) {},
                    ),
                    child: const Text('Open detail'),
                  ),
                );
              },
            ),
          ),
        ),
      );

      // Tap twice 50 ms apart before transition settles.
      await tester.tap(find.text('Open detail'));
      await tester.pump(const Duration(milliseconds: 50));
      unawaited(
        openTmdbDetail(
          homeContext!,
          catalogue: catalogue,
          item: _movie,
          onPlayMovie: (_, _) {},
          onPlayEpisode: (_, _, _) {},
        ),
      );
      catalogue.gate.complete();
      await tester.pumpAndSettle();

      expect(
        pushed.where((name) => name == 'MovieDetailScreen'),
        hasLength(1),
        reason: 'Rapid double-tap must only push one detail route',
      );
      expect(find.byKey(page), findsOneWidget);

      // Single Back press returns straight to Home.
      Navigator.of(tester.element(find.byKey(page))).pop();
      await tester.pumpAndSettle();
      expect(find.byKey(page), findsNothing);
      expect(find.text('Open detail'), findsOneWidget);
    },
  );

  testWidgets(
    'P17: activating cast card via pointer tap and TV Select opens person-detail-page and Back returns to detail-page',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final catalogue = _Catalogue();
      addTearDown(catalogue.dispose);
      final pushed = <String?>[];
      final observer = _PushObserver(pushed);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: true),
          navigatorObservers: <NavigatorObserver>[
            InputTimingObserver(),
            observer,
          ],
          home: AdaptiveBehavior(
            capabilities: const PlatformCapabilities.directionalPad(),
            child: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => openTmdbDetail(
                    context,
                    catalogue: catalogue,
                    item: _movie,
                    onPlayMovie: (_, _) {},
                    onPlayEpisode: (_, _, _) {},
                  ),
                  child: const Text('Open detail'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open detail'));
      catalogue.gate.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(page), findsOneWidget);

      final castFinder = find.byKey(
        const ValueKey<String>('cast-member-19272'),
      );
      await tester.scrollUntilVisible(
        castFinder,
        200,
        scrollable: find.descendant(
          of: find.byKey(
            const PageStorageKey<String>('detail-scroll-tmdb:movie:42'),
          ),
          matching: find.byType(Scrollable),
        ).first,
      );
      await tester.pumpAndSettle();

      // 1) Pointer tap on cast-thumb opens person-detail-page.
      await tester.tap(
        find.descendant(
          of: castFinder,
          matching: find.byKey(const ValueKey<String>('cast-thumb')),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('person-detail-page')),
        findsOneWidget,
      );

      // Back returns cleanly to detail-page (NOT Home).
      Navigator.of(
        tester.element(
          find.byKey(const ValueKey<String>('person-detail-page')),
        ),
      ).pop();
      await tester.pumpAndSettle();
      expect(find.byKey(page), findsOneWidget);
      expect(find.text('Open detail'), findsNothing);
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'cast-19272');

      // 2) TV Select (KeyDown + KeyUp) on focused cast card also opens Person.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('person-detail-page')),
        findsOneWidget,
      );

      Navigator.of(
        tester.element(
          find.byKey(const ValueKey<String>('person-detail-page')),
        ),
      ).pop();
      await tester.pumpAndSettle();
      expect(find.byKey(page), findsOneWidget);
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'cast-19272');
    },
  );

  testWidgets(
    'S46: rapid focus across 10 cards in <300ms triggers 0 prefetches; >=400ms dwell triggers 1 metadata+backdrop prefetch and 0 stream calls',
    (tester) async {
      final tinyPng = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
      );
      final metadataCalls = <String>[];
      final resolveCalls = <String>[];
      final precachedUrls = <String>[];
      final catalogue = _DwellSpyCatalogue(
        onDetails: metadataCalls.add,
        onResolve: resolveCalls.add,
      );
      addTearDown(catalogue.dispose);
      final dwell = FocusDwellPrefetcher(catalogue: catalogue);
      addTearDown(dwell.dispose);

      late BuildContext ctx;
      await tester.pumpWidget(
        ArtworkResolverScope(
          resolver: (url) {
            precachedUrls.add(url);
            return MemoryImage(tinyPng);
          },
          child: MaterialApp(
            localizationsDelegates: const [AppStrings.delegate],
            theme: AppTheme.dark(tv: true),
            home: AdaptiveBehavior(
              capabilities: const PlatformCapabilities.directionalPad(),
              child: Builder(
                builder: (context) {
                  ctx = context;
                  return const SizedBox.expand();
                },
              ),
            ),
          ),
        ),
      );

      // Move rapidly across 10 cards in 250 ms (< 300 ms): 0 prefetches.
      for (var i = 1; i <= 10; i++) {
        dwell.focus(
          ctx,
          MediaItem(
            id: 'tmdb:movie:$i',
            title: 'Movie $i',
            kind: MediaKind.movie,
            tmdbId: i,
          ),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
      expect(metadataCalls, isEmpty);
      expect(precachedUrls, isEmpty);
      expect(resolveCalls, isEmpty);

      // Dwell >= 400 ms on card #10: 1 metadata + backdrop prefetch, 0 stream resolves.
      await tester.pump(const Duration(milliseconds: 420));
      await tester.pump();
      expect(metadataCalls, ['tmdb:movie:10']);
      expect(precachedUrls, ['https://img.genotv.net/t/p/w1280/bg-10.jpg']);
      expect(resolveCalls, isEmpty);
    },
  );

  testWidgets(
    'Phase 05 S10: frame-1 hero backdrop hydrates from catalogue.backdrops with zero extra detail calls',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1440, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final catalogue = _Catalogue();
      addTearDown(catalogue.dispose);
      final cachedBackdrop = Uri.parse(
        'https://img.genotv.net/t/p/w1280/hydrated_backdrop.jpg',
      );
      catalogue.backdrops[_movie.id] = cachedBackdrop;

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
                  item: _movie,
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
      await tester.pump();
      await tester.pump(); // frame 1 before details() completes

      final screen = tester.widget<MovieDetailScreen>(
        find.byType(MovieDetailScreen),
      );
      expect(screen.presentation.item.artwork, cachedBackdrop);
      expect(find.text('The plot.'), findsNothing);
      catalogue.gate.complete();
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'partial inline ratings display immediately and still enrich missing RT to render IMDb + RT + TMDB together',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1440, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final catalogue = _RatingsCatalogue(
        inlineDetails: const TmdbDetails(
          item: MediaItem(
            id: 'tmdb:movie:1368337',
            title: 'The Odyssey',
            kind: MediaKind.movie,
            imdbId: 'tt33764258',
            tmdbId: 1368337,
          ),
          voteAverage: 8.04,
          ratings: TitleRatings(imdb: '8.3', tmdb: '8.0'),
        ),
        enriched: const TitleRatings(
          imdb: '8.3',
          rottenTomatoes: '92%',
          tmdb: '8.0',
        ),
      );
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
                  item: const MediaItem(
                    id: 'tmdb:movie:1368337',
                    title: 'The Odyssey',
                    kind: MediaKind.movie,
                    imdbId: 'tt33764258',
                    tmdbId: 1368337,
                  ),
                  onPlayMovie: (_, _) {},
                  onPlayEpisode: (_, _, _) {},
                ),
                child: const Text('Open Odyssey'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Odyssey'));
      await tester.pumpAndSettle();

      expect(catalogue.ratingsCalls, 1);
      expect(find.bySemanticsLabel('IMDb rating 8.3'), findsOneWidget);
      expect(find.bySemanticsLabel('Rotten Tomatoes fresh 92%'), findsOneWidget);
      expect(find.bySemanticsLabel('TMDB rating 8.0'), findsOneWidget);
    },
  );
}

class _RatingsCatalogue extends TmdbCatalogue {
  _RatingsCatalogue({required this.inlineDetails, required this.enriched})
    : super(client: _FakeTmdbClient());

  final TmdbDetails inlineDetails;
  final TitleRatings enriched;
  int ratingsCalls = 0;

  @override
  Future<TmdbDetails> details(MediaItem item) async => inlineDetails;

  @override
  Future<TitleRatings> ratings(TmdbDetails details) async {
    ratingsCalls++;
    return enriched;
  }
}

class _DwellSpyCatalogue extends TmdbCatalogue {
  _DwellSpyCatalogue({required this.onDetails, required this.onResolve})
    : super(client: _FakeTmdbClient());

  final void Function(String id) onDetails;
  final void Function(String id) onResolve;

  @override
  Future<TmdbDetails> details(MediaItem item) async {
    onDetails(item.id);
    return TmdbDetails(
      item: item,
      backdrop: Uri.parse(
        'https://img.genotv.net/t/p/w1280/bg-${item.tmdbId}.jpg',
      ),
    );
  }

  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async {
    onResolve(item.id);
    return const <SourceSpec>[];
  }
}

class _PushObserver extends NavigatorObserver {
  _PushObserver(this.pushed);
  final List<String?> pushed;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      pushed.add(route.settings.name);
}
