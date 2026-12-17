import 'dart:async';

import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

List<MediaItem> _items(int count, {String prefix = 'item'}) => <MediaItem>[
  for (var i = 0; i < count; i++)
    MediaItem(
      id: '$prefix-$i',
      title: '$prefix title $i',
      kind: MediaKind.movie,
      year: 2020 + (i % 5),
    ),
];

List<HomeRow> _rows({int rowCount = 5, int itemCount = 6}) => <HomeRow>[
  for (var r = 0; r < rowCount; r++)
    HomeRow(title: 'Row $r', items: _items(itemCount, prefix: 'r$r')),
];

Widget _host(
  Widget child, {
  bool tv = false,
  InputMode? initialInputMode,
  BackDispatcher? backDispatcher,
}) {
  Widget body = child;
  if (backDispatcher != null) {
    body = AppShellScope(backDispatcher: backDispatcher, child: body);
  }
  return MaterialApp(
    localizationsDelegates: const [AppStrings.delegate],
    debugShowCheckedModeBanner: false,
    theme: AppTheme.dark(tv: tv),
    home: AdaptiveBehavior(
      capabilities: tv
          ? const PlatformCapabilities.directionalPad()
          : const PlatformCapabilities(),
      initialInputMode:
          initialInputMode ?? (tv ? InputMode.remote : InputMode.keyboard),
      child: Scaffold(backgroundColor: Colors.transparent, body: body),
    ),
  );
}

void main() {
  group('N14 MediaRow column-0 Left & end Right', () {
    testWidgets(
      'Desktop Left at column 0 bubbles to AppShell sidebar while Right clamps at end',
      (tester) async {
        await setLogicalSize(tester, const Size(1440, 900));
        final model = HomeViewModel(
          rows: _rows(rowCount: 2, itemCount: 3),
          loadState: HomeLoadState.content,
          firstDeferredSectionReady: true,
          secondDeferredSectionReady: true,
        );
        addTearDown(model.dispose);

        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: const [AppStrings.delegate],
            debugShowCheckedModeBanner: false,
            theme: AppTheme.dark(tv: false),
            home: AdaptiveBehavior(
              capabilities: const PlatformCapabilities(),
              initialInputMode: InputMode.keyboard,
              child: AppShell(
                activeId: 'home',
                destinations: <AppDestination>[
                  AppDestination(
                    id: 'home',
                    label: 'Home',
                    icon: PhosphorIconsRegular.house,
                    builder: (_) => HomeScreen(viewModel: model),
                  ),
                  AppDestination(
                    id: 'movies',
                    label: 'Movies',
                    icon: PhosphorIconsRegular.filmStrip,
                    builder: (_) => const SizedBox.shrink(),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Focus row 0 item 0.
        final item0Finder = find.byKey(const ValueKey<String>('row-0-item-0'));
        final item0Focus = tester.widget<Focus>(item0Finder);
        item0Focus.focusNode!.requestFocus();
        await tester.pumpAndSettle();
        expect(item0Focus.focusNode!.hasFocus, isTrue);

        // Press Left at column 0 -> should bubble up to AppShell DesktopSidebar.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pumpAndSettle();
        expect(item0Focus.focusNode!.hasFocus, isFalse);
        final primaryContext = FocusManager.instance.primaryFocus?.context;
        expect(primaryContext, isNotNull);
        expect(
          primaryContext!.findAncestorWidgetOfExactType<DesktopSidebar>(),
          isNotNull,
          reason: 'Left at column 0 must enter DesktopSidebar',
        );

        // Focus last item in row 0 and press Right -> clamps on row end.
        final lastFinder = find.byKey(const ValueKey<String>('row-0-item-2'));
        final lastFocus = tester.widget<Focus>(lastFinder);
        lastFocus.focusNode!.requestFocus();
        await tester.pumpAndSettle();
        expect(lastFocus.focusNode!.hasFocus, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(
          lastFocus.focusNode!.hasFocus,
          isTrue,
          reason: 'Right at end of row must clamp on last item',
        );
      },
    );
  });

  group('N17 HomeScreen loading focus, Back-to-Hero & Desktop Hero cycling', () {
    testWidgets(
      'TV loading -> content transition focuses hero-play automatically',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 720));
        final loadingModel = HomeViewModel(
          rows: const <HomeRow>[],
          loadState: HomeLoadState.loading,
        );
        final contentModel = HomeViewModel(
          rows: _rows(rowCount: 3, itemCount: 4),
          loadState: HomeLoadState.content,
          firstDeferredSectionReady: true,
          secondDeferredSectionReady: true,
        );
        addTearDown(loadingModel.dispose);
        addTearDown(contentModel.dispose);

        await tester.pumpWidget(
          _host(HomeScreen(viewModel: loadingModel), tv: true),
        );
        await tester.pump();
        expect(
          FocusManager.instance.primaryFocus?.debugLabel,
          isNot('hero-play'),
        );

        await tester.pumpWidget(
          _host(HomeScreen(viewModel: contentModel), tv: true),
        );
        await tester.pumpAndSettle();
        expect(FocusManager.instance.primaryFocus?.debugLabel, 'hero-play');
      },
    );

    testWidgets(
      'loading -> content does not steal focus when user is in sidebar',
      (tester) async {
        await setLogicalSize(tester, const Size(1440, 900));
        final loadingModel = HomeViewModel(
          rows: const <HomeRow>[],
          loadState: HomeLoadState.loading,
        );
        final contentModel = HomeViewModel(
          rows: _rows(rowCount: 2, itemCount: 4),
          loadState: HomeLoadState.content,
          firstDeferredSectionReady: true,
          secondDeferredSectionReady: true,
        );
        final sidebarNode = FocusNode(debugLabel: 'sidebar-item');
        addTearDown(() {
          loadingModel.dispose();
          contentModel.dispose();
          sidebarNode.dispose();
        });

        Widget buildTree(HomeViewModel model) => _host(
          Row(
            children: <Widget>[
              TextButton(
                focusNode: sidebarNode,
                onPressed: () {},
                child: const Text('Sidebar'),
              ),
              Expanded(child: HomeScreen(viewModel: model)),
            ],
          ),
          tv: false,
          initialInputMode: InputMode.keyboard,
        );

        await tester.pumpWidget(buildTree(loadingModel));
        await tester.pump();
        sidebarNode.requestFocus();
        await tester.pump();
        expect(sidebarNode.hasFocus, isTrue);

        await tester.pumpWidget(buildTree(contentModel));
        await tester.pumpAndSettle();
        expect(
          sidebarNode.hasFocus,
          isTrue,
          reason: 'Home load must not steal focus from menu/sidebar',
        );
      },
    );

    testWidgets(
      'BackDispatcher from deep shelf row scrolls to offset 0 and focuses Hero; second Back declines',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 720));
        final dispatcher = BackDispatcher();
        final model = HomeViewModel(
          rows: _rows(rowCount: 6, itemCount: 4),
          loadState: HomeLoadState.content,
          firstDeferredSectionReady: true,
          secondDeferredSectionReady: true,
        );
        addTearDown(() {
          dispatcher.dispose();
          model.dispose();
        });

        await tester.pumpWidget(
          _host(
            HomeScreen(viewModel: model),
            tv: true,
            backDispatcher: dispatcher,
          ),
        );
        await tester.pumpAndSettle();

        // Scroll down to row 3 and focus a tile in row 3.
        final listFinder = find.byKey(const ValueKey<String>('home-scroll'));
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey<String>('row-3-item-0')),
          300,
          scrollable: find.descendant(
            of: listFinder,
            matching: find.byType(Scrollable),
          ).first,
        );
        await tester.pumpAndSettle();
        final row3Focus = tester.widget<Focus>(
          find.byKey(const ValueKey<String>('row-3-item-0')),
        );
        row3Focus.focusNode!.requestFocus();
        await tester.pumpAndSettle();
        expect(row3Focus.focusNode!.hasFocus, isTrue);

        final scrollable = tester.state<ScrollableState>(
          find.descendant(
            of: listFinder,
            matching: find.byType(Scrollable),
          ).first,
        );
        expect(scrollable.position.pixels, greaterThan(0));

        // 1st Back consumes, scrolls to top, and focuses Hero.
        expect(dispatcher.dispatch(), isTrue);
        await tester.pumpAndSettle();
        expect(scrollable.position.pixels, 0);
        expect(FocusManager.instance.primaryFocus?.debugLabel, 'hero-play');

        // 2nd Back while already on Hero declines so shell/exit can handle it.
        expect(dispatcher.dispatch(), isFalse);

        // Unmount before teardown disposes the BackDispatcher.
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'Desktop keyboard arrowRight on Hero Details advances slide and returns focus to Play',
      (tester) async {
        await setLogicalSize(tester, const Size(1440, 900));
        final model = HomeViewModel(
          rows: _rows(rowCount: 2, itemCount: 4),
          loadState: HomeLoadState.content,
          firstDeferredSectionReady: true,
          secondDeferredSectionReady: true,
        );
        addTearDown(model.dispose);

        await tester.pumpWidget(
          _host(
            HomeScreen(viewModel: model),
            tv: false,
            initialInputMode: InputMode.keyboard,
          ),
        );
        await tester.pumpAndSettle();

        expect(model.hero?.id, 'r0-0');

        // Focus Hero Play, move Right to Details, then Right to advance slide.
        final playButton = find.byKey(
          const ValueKey<String>('hero-focus-play'),
        );
        final playFocus = tester.widget<Focus>(
          find.descendant(of: playButton, matching: find.byType(Focus)).first,
        );
        playFocus.focusNode!.requestFocus();
        await tester.pumpAndSettle();

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(FocusManager.instance.primaryFocus?.debugLabel, 'hero-details');

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(model.hero?.id, 'r0-1');
        expect(FocusManager.instance.primaryFocus?.debugLabel, 'hero-play');
      },
    );
  });

  group('N18 MediaShelf focus/repeat/off-screen & MediaGrid page-2 retention', () {
    testWidgets(
      'MediaShelf outer Focus cannot be focused directly, autofocuses tile 0, and KeyRepeatEvent reaches off-screen cards',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 720));
        MediaItem? focused;
        await tester.pumpWidget(
          _host(
            MediaShelf(
              title: 'Featured',
              keyPrefix: 'shelf',
              items: _items(20, prefix: 'card'),
              memory: FocusMemory(),
              onFocused: (item) => focused = item,
            ),
            tv: true,
          ),
        );
        await tester.pumpAndSettle();

        // Outer Focus must have canRequestFocus == false; tile 0 holds focus.
        final shelfFocus = tester.widget<Focus>(
          find.descendant(
            of: find.byType(MediaShelf),
            matching: find.byType(Focus),
          ).first,
        );
        expect(shelfFocus.canRequestFocus, isFalse);
        expect(FocusManager.instance.primaryFocus?.debugLabel, 'card-0');
        expect(focused?.id, 'card-0');

        // Hold ArrowRight across 14 tiles (KeyDown + 13 KeyRepeatEvents) past
        // the 1-pitch cache extent so off-screen tiles must scroll into view.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        for (var i = 0; i < 13; i++) {
          await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
          await tester.pump();
        }
        await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();

        expect(FocusManager.instance.primaryFocus?.debugLabel, 'card-14');
        expect(focused?.id, 'card-14');
      },
    );

    testWidgets(
      'PagedTitleGrid retains focused tile cleanly across page-2 infinite-scroll append',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 800));
        final page2Gate = Completer<TitlePage>();
        await tester.pumpWidget(
          _host(
            PagedTitleGrid(
              title: 'Movies',
              initialQuery: TitleQuery(kind: TitleKind.movie),
              source: (query, page) {
                if (page == 1) {
                  return Future<TitlePage>.value(
                    TitlePage(
                      items: _items(20, prefix: 'p1'),
                      nextPage: 2,
                    ),
                  );
                }
                return page2Gate.future;
              },
            ),
            tv: false,
            initialInputMode: InputMode.keyboard,
          ),
        );
        await tester.pumpAndSettle();

        // Scroll to and focus item 15 (triggers page-2 load).
        final gridFinder = find.byKey(const ValueKey<String>('media-grid'));
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey<String>('grid-item-15')),
          300,
          scrollable: find.descendant(
            of: gridFinder,
            matching: find.byType(Scrollable),
          ).first,
        );
        await tester.pumpAndSettle();
        final item15Focus = tester.widget<Focus>(
          find.byKey(const ValueKey<String>('grid-item-15')),
        );
        item15Focus.focusNode!.requestFocus();
        await tester.pump();
        expect(item15Focus.focusNode!.hasFocus, isTrue);

        // Complete page 2 append.
        page2Gate.complete(
          TitlePage(items: _items(20, prefix: 'p2'), nextPage: null),
        );
        await tester.pumpAndSettle();

        expect(
          tester.widget<MediaGrid>(find.byType(MediaGrid)).items.length,
          40,
        );
        expect(
          FocusManager.instance.primaryFocus?.debugLabel,
          'p1-15',
          reason: 'Focused tile must retain focus when page 2 appends',
        );
      },
    );
  });

  group('N19 & P17 Detail synopsis, scrolling, SeasonSelector, Cast & Person', () {
    testWidgets(
      'DetailHero expanded synopsis dialog scrolls on Down/PageDown/Up/PageUp and focuses Close',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 720));
        final longSummary = List<String>.filled(
          45,
          'An epic synopsis line describing dramatic events across galaxies.',
        ).join(' ');
        final presentation = MovieDetailPresentation(
          item: const MediaItem(
            id: 'm1',
            title: 'Long Synopsis Film',
            kind: MediaKind.movie,
            year: 2025,
          ),
          summary: longSummary,
        );

        await tester.pumpWidget(
          _host(
            MovieDetailScreen(presentation: presentation, onPlay: () {}),
            tv: true,
          ),
        );
        await tester.pumpAndSettle();

        final more = find.byKey(const ValueKey<String>('detail-summary-more'));
        expect(more, findsOneWidget);
        await tester.tap(more);
        await tester.pumpAndSettle();

        final scrollFinder = find.byKey(
          const ValueKey<String>('detail-summary-dialog-scroll'),
        );
        expect(scrollFinder, findsOneWidget);
        expect(
          find.byKey(const ValueKey<String>('detail-summary-close')),
          findsOneWidget,
        );
        expect(
          FocusManager.instance.primaryFocus?.debugLabel,
          'detail-summary-scroll',
        );

        final scrollable = tester.state<ScrollableState>(
          find.descendant(
            of: scrollFinder,
            matching: find.byType(Scrollable),
          ).first,
        );
        expect(scrollable.position.pixels, 0);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        final afterDown = scrollable.position.pixels;
        expect(afterDown, greaterThan(0));

        await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
        await tester.pumpAndSettle();
        final afterPageDown = scrollable.position.pixels;
        expect(afterPageDown, greaterThan(afterDown));

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pumpAndSettle();
        expect(scrollable.position.pixels, lessThan(afterPageDown));

        // Jump to bottom via PageDown repeats, then Down moves to Close button.
        for (var i = 0; i < 12; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
          await tester.pumpAndSettle();
        }
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        expect(
          FocusManager.instance.primaryFocus?.debugLabel,
          'detail-summary-close',
        );

        // Activate Close button with Enter -> closes dialog cleanly.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(scrollFinder, findsNothing);
      },
    );

    testWidgets(
      'MovieDetailScreen scrolls CustomScrollView on unconsumed Down/Up when no focusable section exists below Hero',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 720));
        final presentation = MovieDetailPresentation(
          item: const MediaItem(
            id: 'm2',
            title: 'About Only Film',
            kind: MediaKind.movie,
            year: 2024,
          ),
          about: <AboutFact>[
            for (var i = 0; i < 12; i++)
              AboutFact('Fact $i', 'Detailed metadata value $i'),
          ],
        );

        await tester.pumpWidget(
          _host(
            MovieDetailScreen(presentation: presentation, onPlay: () {}),
            tv: true,
          ),
        );
        await tester.pumpAndSettle();

        expect(FocusManager.instance.primaryFocus?.debugLabel, 'detail-play');
        final scrollFinder = find.byKey(
          const PageStorageKey<String>('detail-scroll-m2'),
        );
        final scrollable = tester.state<ScrollableState>(
          find.descendant(
            of: scrollFinder,
            matching: find.byType(Scrollable),
          ).first,
        );
        expect(scrollable.position.pixels, 0);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        expect(scrollable.position.pixels, greaterThan(0));

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pumpAndSettle();
        expect(scrollable.position.pixels, 0);
      },
    );

    testWidgets(
      'SeriesDetailScreen scrolls Season 12 into view and routes Up from Episode 0 to Season 12',
      (tester) async {
        await setLogicalSize(tester, const Size(960, 540));
        final seasons = <SeriesSeason>[
          for (var n = 1; n <= 15; n++)
            SeriesSeason(
              number: n,
              title: 'Season $n',
              loaded: n == 12,
              episodes: n == 12
                  ? <SeriesEpisode>[
                      const SeriesEpisode(
                        season: 12,
                        episode: 1,
                        title: 'S12E01 · Twelfth Premiere',
                        duration: Duration(minutes: 45),
                        description: 'Opening episode of season 12.',
                      ),
                      const SeriesEpisode(
                        season: 12,
                        episode: 2,
                        title: 'S12E02 · Second Episode',
                        duration: Duration(minutes: 42),
                        description: 'Follow-up episode.',
                      ),
                    ]
                  : const <SeriesEpisode>[],
            ),
        ];
        final viewModel = SeriesViewModel(
          seasons: seasons,
          initialSeason: 12,
        );
        addTearDown(viewModel.dispose);

        await tester.pumpWidget(
          _host(
            SeriesDetailScreen(
              presentation: const MovieDetailPresentation(
                item: MediaItem(
                  id: 'tv-12',
                  title: 'Long Running Show',
                  kind: MediaKind.episode,
                ),
              ),
              viewModel: viewModel,
              onPlay: (_) {},
            ),
            tv: true,
          ),
        );
        await tester.pumpAndSettle();

        // Season 12 chip (index 11) must be scrolled into view.
        final s12Chip = find.byKey(const ValueKey<String>('season-chip-11'));
        expect(s12Chip, findsOneWidget);
        final selectorRect = tester.getRect(
          find.byKey(const ValueKey<String>('season-selector')),
        );
        final chipRect = tester.getRect(s12Chip);
        expect(chipRect.left, greaterThanOrEqualTo(selectorRect.left - 1));
        expect(chipRect.right, lessThanOrEqualTo(selectorRect.right + 1));

        // Down from Hero Play enters directly on Season 12 chip.
        expect(FocusManager.instance.primaryFocus?.debugLabel, 'detail-play');
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        expect(FocusManager.instance.primaryFocus?.debugLabel, 'season-12');

        // Focus Episode 0 and press Up -> returns to Season 12 (NOT Season 1).
        final ep0Focus = tester.widget<Focus>(
          find.descendant(
            of: find.byKey(const ValueKey<String>('episode-0')),
            matching: find.byWidgetPredicate(
              (w) => w is Focus && w.canRequestFocus,
            ),
          ).first,
        );
        ep0Focus.focusNode!.requestFocus();
        await tester.pumpAndSettle();
        expect(ep0Focus.focusNode!.hasFocus, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pumpAndSettle();
        expect(
          FocusManager.instance.primaryFocus?.debugLabel,
          'season-12',
          reason: 'Up from Episode 0 must focus the selected Season 12 chip',
        );
      },
    );

    testWidgets(
      'P17 & N19 Cast cards fire on both pointer tap and TV Select and key FocusNode by member.id',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 720));
        final tapped = <int?>[];
        final cast = <CastMember>[
          const CastMember(id: 19272, name: 'Lead Actor', role: 'Hero'),
          const CastMember(id: 88101, name: 'Co Star', role: 'Ally'),
        ];

        await tester.pumpWidget(
          _host(
            MovieDetailScreen(
              presentation: MovieDetailPresentation(
                item: const MediaItem(
                  id: 'm-cast',
                  title: 'Cast Film',
                  kind: MediaKind.movie,
                ),
                cast: cast,
              ),
              onPlay: () {},
              onCastTap: (member) => tapped.add(member.id),
            ),
            tv: true,
          ),
        );
        await tester.pumpAndSettle();

        final castFinder = find.byKey(
          const ValueKey<String>('cast-member-19272'),
        );
        await tester.scrollUntilVisible(
          castFinder,
          200,
          scrollable: find.descendant(
            of: find.byKey(
              const PageStorageKey<String>('detail-scroll-m-cast'),
            ),
            matching: find.byType(Scrollable),
          ).first,
        );
        await tester.pumpAndSettle();

        // Pointer tap on cast-thumb inside cast-member-19272.
        await tester.tap(
          find.descendant(
            of: castFinder,
            matching: find.byKey(const ValueKey<String>('cast-thumb')),
          ),
        );
        await tester.pumpAndSettle();
        expect(tapped, <int?>[19272]);
        expect(FocusManager.instance.primaryFocus?.debugLabel, 'cast-19272');

        // TV Select (KeyDown + KeyUp) on focused cast member.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
        await tester.pump();
        await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
        await tester.pumpAndSettle();
        expect(tapped, <int?>[19272, 19272]);
      },
    );

    testWidgets(
      'PersonDetailScreen registers PageEntryFocus and focuses entry chip',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 720));
        final entry = PageEntry();
        await tester.pumpWidget(
          _host(
            PageEntryFocus(
              entry: entry,
              child: PersonDetailScreen(
                person: const CastMember(
                  id: 19272,
                  name: 'Lead Actor',
                  role: 'Actor',
                ),
                memory: FocusMemory(),
                source: (_, _) async => TitlePage(items: _items(4)),
              ),
            ),
            tv: true,
          ),
        );
        await tester.pumpAndSettle();

        expect(entry.node, isNotNull);
        expect(entry.node!.debugLabel, 'person-entry');
        expect(entry.node!.hasFocus, isTrue);
      },
    );
  });
}
