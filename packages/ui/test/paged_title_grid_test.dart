import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

MediaItem item(int id) =>
    MediaItem(id: '$id', title: 'Title $id', kind: MediaKind.movie);
Widget host(TitlePageSource source) => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  theme: AppTheme.dark(tv: false),
  home: PagedTitleGrid(
    title: 'Movies',
    source: source,
    initialQuery: TitleQuery(kind: TitleKind.movie),
    genres: const [TitleFilterOption(28, 'Action')],
    countries: const [TitleFilterOption('US', 'United States')],
  ),
);
void main() {
  testWidgets('library source uses shared grid and selected query', (
    tester,
  ) async {
    final query = TitleQuery(kind: TitleKind.tv, genreIds: [18]);
    final calls = <(TitleQuery, int)>[];
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: LibraryScreen(
          items: const [],
          scope: BrowseScope.series,
          initialQuery: query,
          source: (q, p) async {
            calls.add((q, p));
            return TitlePage(items: [item(7)]);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(PagedTitleGrid), findsOneWidget);
    expect(calls, [(query, 1)]);
  });

  testWidgets('underfilled pages continue without mouse scroll', (
    tester,
  ) async {
    final calls = <int>[];
    await tester.pumpWidget(
      host((q, p) async {
        calls.add(p);
        return TitlePage(items: [item(p)], nextPage: p < 3 ? p + 1 : null);
      }),
    );
    await tester.pumpAndSettle();
    expect(calls, [1, 2, 3]);
    expect(tester.widget<MediaGrid>(find.byType(MediaGrid)).items.length, 3);
  });
  testWidgets('each filter and sort resets page one with exact query', (
    tester,
  ) async {
    final calls = <(TitleQuery, int)>[];
    await tester.pumpWidget(
      host((q, p) async {
        calls.add((q, p));
        return TitlePage(items: List.generate(20, item));
      }),
    );
    await tester.pumpAndSettle();
    var q = TitleQuery(kind: TitleKind.movie);
    for (final next in [
      q.copyWith(countryCode: 'US'),
      q.copyWith(yearFrom: 1990, yearTo: 2020),
      q.copyWith(genreIds: [28]),
      q.copyWith(sort: TitleSort.title),
    ]) {
      tester.widget<FilterBar>(find.byType(FilterBar)).onChanged(next);
      await tester.pumpAndSettle();
      expect(calls.last, (next, 1));
    }
    expect(calls.length, 5);
  });
  testWidgets('search sorts all loaded pages together', (tester) async {
    final query = TitleQuery(
      kind: TitleKind.movie,
      base: TitleBase.search,
      searchText: 'Title',
      sort: TitleSort.title,
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: PagedTitleGrid(
          title: 'Search',
          initialQuery: query,
          source: (q, p) async => TitlePage(
            items: [item(p == 1 ? 9 : 1)],
            nextPage: p == 1 ? 2 : null,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<MediaGrid>(find.byType(MediaGrid)).items.map((i) => i.id),
      ['1', '9'],
    );
  });
  test('query validates and keeps genres immutable', () {
    final ids = [28, 18];
    final q = TitleQuery(kind: TitleKind.movie, genreIds: ids);
    ids.add(1);
    expect(q.genreIds, [18, 28]);
    final countries = ['US'];
    final metadata = TitleMetadata(genreIds: ids, countryCodes: countries);
    countries.add('GB');
    ids.add(99);
    expect(metadata.countryCodes, ['US']);
    expect(metadata.genreIds, [28, 18, 1]);
    expect(() => metadata.countryCodes.add('FR'), throwsUnsupportedError);
    expect(() => q.genreIds.add(1), throwsUnsupportedError);
    expect(
      () => TitleQuery(kind: TitleKind.tv, base: TitleBase.person),
      throwsArgumentError,
    );
    expect(
      () => TitleQuery(
        kind: TitleKind.tv,
        base: TitleBase.search,
        searchText: ' ',
      ),
      throwsArgumentError,
    );
    expect(
      () => TitleQuery(kind: TitleKind.movie, yearFrom: 2020, yearTo: 2000),
      throwsArgumentError,
    );
  });

  testWidgets('paging appends stops and error retains pages with user retry', (
    tester,
  ) async {
    final calls = <int>[];
    var fail = true;
    await tester.pumpWidget(
      host((q, p) async {
        calls.add(p);
        if (p == 2 && fail) throw StateError('offline');
        return TitlePage(
          items: List.generate(20, (i) => item((p - 1) * 20 + i)),
          nextPage: p < 3 ? p + 1 : null,
        );
      }),
    );
    await tester.pumpAndSettle();
    await tester.drag(
      find.byKey(const ValueKey('media-grid')),
      const Offset(0, -1200),
    );
    await tester.pumpAndSettle();
    expect(calls, [1, 2]);
    expect(tester.widget<MediaGrid>(find.byType(MediaGrid)).items.length, 20);
    await tester.pump(const Duration(seconds: 1));
    expect(calls, [1, 2]);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('title-page-retry')),
      500,
      scrollable: find.descendant(
        of: find.byKey(const ValueKey('media-grid')),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.ensureVisible(find.byKey(const ValueKey('title-page-retry')));
    await tester.pumpAndSettle();
    fail = false;
    await tester.tap(find.byKey(const ValueKey('title-page-retry')));
    await tester.pumpAndSettle();
    await tester.drag(
      find.byKey(const ValueKey('media-grid')),
      const Offset(0, -2000),
    );
    await tester.pumpAndSettle();
    expect(calls, [1, 2, 2, 3]);
    expect(tester.widget<MediaGrid>(find.byType(MediaGrid)).items.length, 60);
  });
  testWidgets(
    'changed query waits discards stale response requests exact page one',
    (tester) async {
      final pending = Completer<TitlePage>();
      final calls = <(TitleQuery, int)>[];
      await tester.pumpWidget(
        host((q, p) {
          calls.add((q, p));
          return calls.length == 1
              ? pending.future
              : Future.value(TitlePage(items: [item(99)]));
        }),
      );
      await tester.pump();
      final bar = tester.widget<FilterBar>(find.byType(FilterBar));
      final next = bar.query.copyWith(
        genreIds: [28],
        countryCode: 'US',
        yearFrom: 2000,
        yearTo: 2020,
        sort: TitleSort.rating,
      );
      bar.onChanged(next);
      await tester.pump();
      expect(calls.length, 1);
      pending.complete(TitlePage(items: [item(1)], nextPage: 2));
      await tester.pumpAndSettle();
      expect(calls, [(TitleQuery(kind: TitleKind.movie), 1), (next, 1)]);
      expect(find.text('Title 1'), findsNothing);
      expect(find.text('Title 99'), findsOneWidget);
    },
  );
  testWidgets('empty uses existing empty view', (tester) async {
    await tester.pumpWidget(host((q, p) async => TitlePage(items: [])));
    await tester.pumpAndSettle();
    expect(find.byType(EmptyView), findsOneWidget);
  });
  testWidgets('filter chips stay in place when a dialog opens', (tester) async {
    await setLogicalSize(tester, const Size(1400, 900));
    await tester.pumpWidget(host((q, p) async => TitlePage(items: [])));
    await tester.pumpAndSettle();
    final chips = [
      find.byKey(const ValueKey('filter-panel-trigger')),
      _chip(0),
      _chip(1),
    ];
    final positions = chips.map(tester.getTopLeft).toList();
    expect(positions[0].dx, lessThan(positions[1].dx));
    expect(positions[1].dx, lessThan(positions[2].dx));
    await tester.tap(chips[0]);
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(chips.map(tester.getTopLeft).toList(), positions);
  });
  testWidgets('filter chips stay on one scrolling line on a narrow screen', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(400, 800));
    await tester.pumpWidget(host((q, p) async => TitlePage(items: [])));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('filter-panel-trigger'))).dy,
      tester.getTopLeft(_chip(1)).dy,
      reason: 'one horizontal line',
    );
    await expectLater(
      find.byType(PagedTitleGrid),
      matchesGoldenFile('goldens/paged_title_filters_400.png'),
    );
  });
  testWidgets('sort and genre chips work on bar; country and year via FilterPanel', (
    tester,
  ) async {
    final calls = <TitleQuery>[];
    await tester.pumpWidget(
      host((q, p) async {
        calls.add(q);
        return TitlePage(items: []);
      }),
    );
    await tester.pumpAndSettle();
    // Bar: filter-panel-trigger (Filters), filter-chip-0 (Action), filter-chip-1 (Sort).
    await tester.tap(_chip(1));
    await tester.pumpAndSettle();
    await tester.tap(find.text('IMDb score').last);
    await tester.pumpAndSettle();
    expect(calls.last.sort, TitleSort.rating);
    await tester.tap(_chip(0));
    await tester.pumpAndSettle();
    expect(calls.last.genreIds, [28]);
    // Open FilterPanel for country and custom year range.
    await tester.tap(find.byKey(const ValueKey('filter-panel-trigger')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const ValueKey('filter-panel-country-US')),
    );
    await tester.tap(find.byKey(const ValueKey('filter-panel-country-US')));
    await tester.ensureVisible(
      find.byKey(const ValueKey('filter-panel-custom-year')),
    );
    await tester.tap(find.byKey(const ValueKey('filter-panel-custom-year')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('year-preset-5')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const ValueKey('filter-panel-apply')),
    );
    await tester.tap(find.byKey(const ValueKey('filter-panel-apply')));
    await tester.pumpAndSettle();
    expect(calls.last.countryCode, 'US');
    expect(calls.last.yearFrom, DateTime.now().year - 5);
    await tester.tap(_chip(0));
    await tester.pumpAndSettle();
    expect(calls.last.genreIds, isEmpty);
    expect(calls.last.sort, TitleSort.rating);
    expect(calls.last.countryCode, 'US');
  });
  testWidgets('desktop filter bar and grid', (tester) async {
    await setLogicalSize(tester, const Size(1400, 900));
    await tester.pumpWidget(
      host((q, p) async => TitlePage(items: List.generate(20, item))),
    );
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(PagedTitleGrid),
      matchesGoldenFile('goldens/paged_title_grid_1400.png'),
    );
  });

  testWidgets(
    'rapid sort toggling resets pagination, discards stale responses, and renders latest sort order',
    (tester) async {
      final calls = <(TitleSort, int)>[];
      final pendingPage2 = Completer<TitlePage>();
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: PagedTitleGrid(
            title: 'Action',
            initialQuery: TitleQuery(kind: TitleKind.movie, genreIds: [28]),
            genres: const [TitleFilterOption(28, 'Action')],
            source: (q, p) {
              calls.add((q.sort, p));
              if (q.sort == TitleSort.popularity && p == 1) {
                return Future.value(
                  TitlePage(
                    items: List.generate(
                      20,
                      (i) => MediaItem(
                        id: 'pop-1-$i',
                        title: 'Hot $i',
                        kind: MediaKind.movie,
                      ),
                    ),
                    nextPage: 2,
                  ),
                );
              }
              if (q.sort == TitleSort.popularity && p == 2) {
                return pendingPage2.future;
              }
              if (q.sort == TitleSort.rating && p == 1) {
                return Future.value(
                  TitlePage(
                    items: [
                      MediaItem(
                        id: 'rate-1',
                        title: 'Top Rated Winner',
                        kind: MediaKind.movie,
                      ),
                      MediaItem(
                        id: 'rate-2',
                        title: 'Runner Up',
                        kind: MediaKind.movie,
                      ),
                    ],
                    nextPage: null,
                  ),
                );
              }
              return Future.value(TitlePage(items: const [], nextPage: null));
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      // Scroll to trigger page 2 load under popularity sort.
      await tester.drag(
        find.byKey(const ValueKey('media-grid')),
        const Offset(0, -1400),
      );
      await tester.pump();
      expect(calls, [(TitleSort.popularity, 1), (TitleSort.popularity, 2)]);

      // Rapidly toggle sorts while popularity page 2 is still in flight.
      final bar = tester.widget<FilterBar>(find.byType(FilterBar));
      bar.onChanged(bar.query.copyWith(sort: TitleSort.rating));
      await tester.pump();
      bar.onChanged(
        tester
            .widget<FilterBar>(find.byType(FilterBar))
            .query
            .copyWith(sort: TitleSort.releaseDate),
      );
      await tester.pump();
      bar.onChanged(
        tester
            .widget<FilterBar>(find.byType(FilterBar))
            .query
            .copyWith(sort: TitleSort.rating),
      );
      await tester.pump();

      // Complete stale popularity page 2; it must be discarded and page 1 of latest sort (rating) loaded.
      pendingPage2.complete(
        TitlePage(
          items: [
            MediaItem(
              id: 'stale-2',
              title: 'Stale Page 2',
              kind: MediaKind.movie,
            ),
          ],
          nextPage: 3,
        ),
      );
      await tester.pumpAndSettle();

      expect(calls, [
        (TitleSort.popularity, 1),
        (TitleSort.popularity, 2),
        (TitleSort.rating, 1),
      ]);
      expect(find.text('Stale Page 2'), findsNothing);
      expect(find.text('Hot 0'), findsNothing);
      expect(
        tester.widget<MediaGrid>(find.byType(MediaGrid)).items.map((i) => i.id),
        ['rate-1', 'rate-2'],
      );
      final cards = tester
          .widgetList<PosterCard>(find.byType(PosterCard))
          .map((p) => p.item.title)
          .toList();
      expect(cards, ['Top Rated Winner', 'Runner Up']);
    },
  );

  test('sortTitles places unrated last and breaks rating ties by voteCount', () {
    final items = [
      MediaItem(id: 'unrated', title: 'Unrated', kind: MediaKind.movie),
      MediaItem(id: 'tie_low', title: 'Tie Low Votes', kind: MediaKind.movie),
      MediaItem(id: 'tie_high', title: 'Tie High Votes', kind: MediaKind.movie),
      MediaItem(id: 'best', title: 'Best', kind: MediaKind.movie),
    ];
    final metadata = {
      'unrated': TitleMetadata(rating: 0, voteCount: 999, popularity: 0),
      'tie_low': TitleMetadata(rating: 8.5, voteCount: 100, popularity: 20),
      'tie_high': TitleMetadata(rating: 8.5, voteCount: 500, popularity: 10),
      'best': TitleMetadata(rating: 9.2, voteCount: 50, popularity: 5),
    };
    final byRating = sortTitles(
      items,
      TitleQuery(kind: TitleKind.movie, sort: TitleSort.rating),
      metadata,
    );
    expect(byRating.map((i) => i.id), ['best', 'tie_high', 'tie_low', 'unrated']);
    final byPop = sortTitles(
      items,
      TitleQuery(kind: TitleKind.movie, sort: TitleSort.popularity),
      metadata,
    );
    expect(byPop.map((i) => i.id), ['tie_low', 'tie_high', 'best', 'unrated']);
  });

  testWidgets(
    'S47: PagedTitleGrid restores page 2 items, scroll offset, and focused item #35 with 0 extra fetches and caps LRU at 5',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 800));
      final cache = GridSnapshotCache();
      final calls = <int>[];
      final query = TitleQuery(kind: TitleKind.movie, base: TitleBase.trending);

      Widget buildGrid() => MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: AdaptiveBehavior(
          child: PagedTitleGrid(
            title: 'Movies',
            cacheKey: 'movies-trending',
            snapshotCache: cache,
            initialQuery: query,
            source: (q, page) async {
              calls.add(page);
              return TitlePage(
                items: List.generate(20, (i) => item((page - 1) * 20 + i)),
                nextPage: page < 2 ? page + 1 : null,
              );
            },
          ),
        ),
      );

      await tester.pumpWidget(buildGrid());
      await tester.pumpAndSettle();
      expect(calls, containsAllInOrder([1, 2]));
      expect(tester.widget<MediaGrid>(find.byType(MediaGrid)).items.length, 40);

      // Scroll to an interior offset where item #35 is visible, focus item #35, and capture exact offset.
      final gridController = tester
          .widget<MediaGrid>(find.byType(MediaGrid))
          .scrollController!;
      final targetOffset = (gridController.position.maxScrollExtent - 100)
          .clamp(100.0, gridController.position.maxScrollExtent);
      gridController.jumpTo(targetOffset);
      await tester.pumpAndSettle();
      final scrollBefore = gridController.offset;
      expect(scrollBefore, closeTo(targetOffset, 0.5));
      tester.widget<MediaGrid>(find.byType(MediaGrid)).onFocused(item(35));

      // Unmount (e.g. leaving grid) and remount with the same cacheKey:
      // must restore page 2 items, exact scroll offset, and focusedId '35' with 0 extra fetches.
      final callsBeforeReturn = calls.length;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(buildGrid());
      await tester.pumpAndSettle();

      expect(calls.length, callsBeforeReturn);
      final restoredGrid = tester.widget<MediaGrid>(find.byType(MediaGrid));
      expect(restoredGrid.items.length, 40);
      expect(restoredGrid.focusedId, '35');
      expect(restoredGrid.scrollController!.offset, closeTo(scrollBefore, 0.5));

      // Verify LRU cap of 5 entries evicts oldest entry.
      final lru = GridSnapshotCache();
      for (var i = 0; i < 7; i++) {
        lru.put(
          'grid-$i',
          GridSnapshot(
            query: query,
            items: [item(i)],
            metadata: const {},
            nextPage: null,
            scrollOffset: i * 10.0,
          ),
        );
      }
      expect(lru.length, 5);
      expect(lru.get('grid-0'), isNull);
      expect(lru.get('grid-1'), isNull);
      expect(lru.get('grid-6'), isNotNull);
    },
  );

  testWidgets(
    'T01 & T04: Discover content filters and ISO-2 Farsi countries live in FilterPanel, not the top bar',
    (tester) async {
      await setLogicalSize(tester, const Size(1400, 900));
      final calls = <TitleQuery>[];
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppStrings.localizationsDelegates,
          supportedLocales: AppStrings.supportedLocales,
          theme: AppTheme.dark(tv: false),
          home: PagedTitleGrid(
            title: 'Movies',
            initialQuery: TitleQuery(
              kind: TitleKind.movie,
              enableContentFilters: true,
            ),
            genres: const [TitleFilterOption(28, 'Action')],
            countries: const [
              TitleFilterOption('IR', 'Iran'),
              TitleFilterOption('US', 'United States'),
            ],
            source: (q, p) async {
              calls.add(q);
              return TitlePage(items: const []);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Top bar omits Year, Country, and Content chips.
      expect(find.text('Any year'), findsNothing);
      expect(find.text('All countries'), findsNothing);
      expect(find.text('Shorts'), findsNothing);
      expect(find.text('Upcoming'), findsNothing);
      expect(find.text('Reality / Talk / Docs'), findsNothing);

      // Content filters remain accessible and functional inside FilterPanel.
      await tester.tap(find.byKey(const ValueKey('filter-panel-trigger')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('filter-panel-shorts')));
      await tester.tap(find.byKey(const ValueKey('filter-panel-upcoming')));
      await tester.ensureVisible(
        find.byKey(const ValueKey('filter-panel-apply')),
      );
      await tester.tap(find.byKey(const ValueKey('filter-panel-apply')));
      await tester.pumpAndSettle();
      expect(calls.last.contentClass, 'short_film');
      expect(calls.last.isReleased, isFalse);
      expect(find.text('Filters (2)'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('filter-panel-trigger')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('filter-panel-reality')));
      await tester.ensureVisible(
        find.byKey(const ValueKey('filter-panel-apply')),
      );
      await tester.tap(find.byKey(const ValueKey('filter-panel-apply')));
      await tester.pumpAndSettle();
      expect(calls.last.contentClass, 'reality_talk_news');

      // Clear resets contentClass & isReleased back to null.
      await tester.tap(find.text('Clear'));
      await tester.pumpAndSettle();
      expect(calls.last.contentClass, isNull);
      expect(calls.last.isReleased, isNull);

      // Verify Farsi country labels inside FilterPanel emit canonical uppercase ISO-2 codes.
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('fa'),
          localizationsDelegates: AppStrings.localizationsDelegates,
          supportedLocales: AppStrings.supportedLocales,
          theme: AppTheme.dark(tv: false),
          home: FilterBar(
            query: TitleQuery(kind: TitleKind.movie),
            countries: const [
              TitleFilterOption('ir', 'Iran'),
              TitleFilterOption('us', 'United States'),
            ],
            onChanged: calls.add,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('filter-panel-trigger')));
      await tester.pumpAndSettle();
      expect(find.text('ایران'), findsOneWidget);
      await tester.ensureVisible(find.text('ایران'));
      await tester.tap(find.text('ایران'));
      await tester.ensureVisible(
        find.byKey(const ValueKey('filter-panel-apply')),
      );
      await tester.tap(find.byKey(const ValueKey('filter-panel-apply')));
      await tester.pumpAndSettle();
      expect(calls.last.countryCode, 'IR');
    },
  );
}

Finder _chip(int i) => find.byKey(ValueKey('filter-chip-$i'));
