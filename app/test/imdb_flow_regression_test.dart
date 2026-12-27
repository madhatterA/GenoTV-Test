import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/catalogue_views.dart';

class _ImdbFlowClient extends TmdbClient {
  _ImdbFlowClient() : super(http: ProviderHttp());

  String? lastDiscoveredTag;

  @override
  Future<List<TmdbNamedId>> genres({required bool isTv}) async =>
      const <TmdbNamedId>[];

  @override
  Future<List<TmdbCountry>> countries() async => const <TmdbCountry>[];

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
    String sort = 'popularity',
    int? personId,
    bool crew = false,
    String? searchText,
    bool instant = false,
    int? searchLimit,
    RequestCancelToken? cancel,
  }) async {
    lastDiscoveredTag = tag;
    return const TmdbTitlePage(
      items: <TmdbTitle>[
        TmdbTitle(
          id: 120,
          isTv: false,
          title: 'The Fellowship of the Ring',
          year: 2001,
          posterPath: '/6oom5QYQ2yQTMJIbnvbkBL9cHo6.jpg',
          backdropPath: '/pIUvQ9Ed35wlWhY2oU6OmwEsmzG.jpg',
          imdbId: 'tt0120737',
          tags: <String>['anime'],
          collectionId: 119,
          collectionName: 'The Lord of the Rings Collection',
        ),
      ],
      nextPage: null,
    );
  }
}

class _ImdbFlowCatalogue extends TmdbCatalogue {
  _ImdbFlowCatalogue(this.flowClient) : super(client: flowClient);

  final _ImdbFlowClient flowClient;

  @override
  Future<TmdbDetails> details(MediaItem item) async => TmdbDetails(
    item: MediaItem(
      id: item.id,
      title: 'The Fellowship of the Ring',
      kind: MediaKind.movie,
      year: 2001,
      tmdbId: 120,
      imdbId: 'tt0120737',
      artwork: genoImageUri(
        '/6oom5QYQ2yQTMJIbnvbkBL9cHo6.jpg',
        TmdbImageSize.card,
      ),
    ),
    backdrop: genoImageUri(
      '/pIUvQ9Ed35wlWhY2oU6OmwEsmzG.jpg',
      TmdbImageSize.backdrop,
    ),
    overview: 'One ring to rule them all.',
    tags: const <String>['anime'],
    collectionId: 119,
    collectionName: 'The Lord of the Rings Collection',
    people: const <TmdbPerson>[
      TmdbPerson(
        'Elijah Wood',
        'Frodo Baggins',
        '/7UKRbJBNG7mxBl2QQc5XsAh6F8B.jpg',
        id: 109,
        imdbId: 'nm0000704',
      ),
    ],
  );

  @override
  Future<({int id, String name, List<MediaItem> items})?> collection(
    int collectionId,
  ) async => (
    id: collectionId,
    name: 'The Lord of the Rings Collection',
    items: <MediaItem>[
      MediaItem(
        id: 'tmdb:movie:120',
        title: 'The Fellowship of the Ring',
        kind: MediaKind.movie,
        year: 2001,
        tmdbId: 120,
        imdbId: 'tt0120737',
        artwork: genoImageUri(
          '/6oom5QYQ2yQTMJIbnvbkBL9cHo6.jpg',
          TmdbImageSize.card,
        ),
      ),
      MediaItem(
        id: 'tmdb:movie:121',
        title: 'The Two Towers',
        kind: MediaKind.movie,
        year: 2002,
        tmdbId: 121,
        imdbId: 'tt0167261',
        artwork: genoImageUri(
          '/5VTN0pR8gcqV3EPUHHfMGnJYN9L.jpg',
          TmdbImageSize.card,
        ),
      ),
    ],
  );

  @override
  Future<TitleRatings> ratings(TmdbDetails details) async =>
      const TitleRatings();
}

void main() {
  testWidgets(
    'Phase 05 T02/T03/S11/S12: openTmdbDetail preserves tt... IMDb ID to play, routes artwork via img.genotv.net, loads collection, and wires tag click-through',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1440, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final client = _ImdbFlowClient();
      final catalogue = _ImdbFlowCatalogue(client);
      addTearDown(catalogue.dispose);

      MediaItem? playedItem;
      String? playedImdb;

      final seedItem = MediaItem(
        id: 'tmdb:movie:120',
        title: 'The Fellowship of the Ring',
        kind: MediaKind.movie,
        year: 2001,
        tmdbId: 120,
        imdbId: 'tt0120737',
        artwork: genoImageUri(
          '/6oom5QYQ2yQTMJIbnvbkBL9cHo6.jpg',
          TmdbImageSize.card,
        ),
      );
      expect(seedItem.artwork?.host, 'img.genotv.net');

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppStrings.localizationsDelegates,
          supportedLocales: AppStrings.supportedLocales,
          theme: AppTheme.dark(tv: false),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => openTmdbDetail(
                  context,
                  catalogue: catalogue,
                  item: seedItem,
                  onPlayMovie: (_, item) {
                    playedItem = item;
                    playedImdb = item.imdbId;
                  },
                  onPlayEpisode: (_, _, _) {},
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      // Play button delivers intact tt... IMDb ID to stream/subtitle callers.
      await tester.tap(find.byKey(const ValueKey<String>('detail-play-action')));
      await tester.pump();
      expect(playedItem?.tmdbId, 120);
      expect(playedImdb, 'tt0120737');

      // Collection row loaded from catalogue.collection(119).
      final scrollFinder = find.descendant(
        of: find.byKey(
          const PageStorageKey<String>('detail-scroll-tmdb:movie:120'),
        ),
        matching: find.byType(Scrollable),
      ).first;
      final collectionFinder = find.byKey(
        const ValueKey<String>('detail-section-collection'),
      );
      await tester.scrollUntilVisible(
        collectionFinder,
        200,
        scrollable: scrollFinder,
      );
      await tester.pumpAndSettle();
      expect(collectionFinder, findsOneWidget);
      expect(find.text('The Two Towers'), findsOneWidget);

      // Preserved tag chip click-through opens discover grid with tag='anime'.
      final tagFinder = find.byKey(const ValueKey<String>('detail-tag-anime'));
      await tester.scrollUntilVisible(
        tagFinder,
        200,
        scrollable: scrollFinder,
      );
      await tester.pumpAndSettle();
      await tester.tap(tagFinder);
      await tester.pumpAndSettle();
      expect(client.lastDiscoveredTag, 'anime');
    },
  );
}
