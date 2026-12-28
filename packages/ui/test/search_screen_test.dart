import 'dart:async';

import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:core/core.dart' show AppFailure;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

MediaItem _item(String id, String title, MediaKind kind) =>
    MediaItem(id: id, title: title, kind: kind);

Widget _app(Widget home, {bool tv = false}) => MaterialApp(
  localizationsDelegates: AppStrings.localizationsDelegates,
  supportedLocales: AppStrings.supportedLocales,
  theme: AppTheme.dark(tv: tv),
  home: AdaptiveBehavior(
    capabilities: tv
        ? const PlatformCapabilities.directionalPad()
        : const PlatformCapabilities(),
    child: home,
  ),
);

Widget _shellApp({
  required Widget searchPage,
  bool tv = false,
  String activeId = 'search',
}) => MaterialApp(
  localizationsDelegates: AppStrings.localizationsDelegates,
  supportedLocales: AppStrings.supportedLocales,
  theme: AppTheme.dark(tv: tv),
  home: AdaptiveBehavior(
    capabilities: tv
        ? const PlatformCapabilities.directionalPad()
        : const PlatformCapabilities(),
    child: AppShell(
      activeId: activeId,
      destinations: <AppDestination>[
        AppDestination(
          id: 'home',
          label: 'Home',
          icon: Icons.home,
          builder: (_) => const SizedBox.expand(),
        ),
        AppDestination(
          id: 'search',
          label: 'Search',
          icon: Icons.search,
          builder: (_) => searchPage,
        ),
      ],
    ),
  ),
);

String? _focusedValueKey() {
  String? found;
  FocusManager.instance.primaryFocus?.context?.visitAncestorElements((e) {
    final key = e.widget.key;
    if (key is ValueKey<String>) {
      found = key.value;
      return false;
    }
    return true;
  });
  return found;
}

final class _SearchTestFailure extends AppFailure {
  const _SearchTestFailure(String code, String message)
    : super(code: code, message: message);
}

void main() {
  group('P15 search state transitions & query clamping', () {
    testWidgets(
      'nonsense query and 200-char query leave search-prompt and land on search-no-results',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 800));
        final seenQueries = <String>[];
        await tester.pumpWidget(
          _app(
            SearchScreen(
              debounce: const Duration(milliseconds: 50),
              source: (query, page) async {
                seenQueries.add(query.searchText);
                return TitlePage(items: const <MediaItem>[]);
              },
            ),
          ),
        );
        expect(find.byKey(const ValueKey('search-prompt')), findsOneWidget);

        final field = find.byKey(const ValueKey('search-field'));
        await tester.enterText(field, 'zzzzqqqqxxxx9999');
        await tester.pump();
        expect(find.byKey(const ValueKey('search-prompt')), findsNothing);
        expect(find.byKey(const ValueKey('search-loading')), findsOneWidget);

        await tester.pump(const Duration(milliseconds: 60));
        await tester.pump();
        expect(find.byKey(const ValueKey('search-prompt')), findsNothing);
        expect(find.byKey(const ValueKey('search-no-results')), findsOneWidget);
        expect(seenQueries.last, 'zzzzqqqqxxxx9999');

        // 200-character query is safely clamped (<= 100 chars) and never stays on prompt.
        final longQuery = 'x' * 200;
        await tester.enterText(field, longQuery);
        await tester.pump();
        expect(find.byKey(const ValueKey('search-prompt')), findsNothing);
        expect(find.byKey(const ValueKey('search-loading')), findsOneWidget);

        await tester.pump(const Duration(milliseconds: 60));
        await tester.pump();
        expect(find.byKey(const ValueKey('search-prompt')), findsNothing);
        expect(find.byKey(const ValueKey('search-no-results')), findsOneWidget);
        expect(
          seenQueries.last.length,
          lessThanOrEqualTo(LibrarySearchController.maxQueryLength),
        );
        expect(seenQueries.last, 'x' * LibrarySearchController.maxQueryLength);
      },
    );

    testWidgets(
      'backend 503 lands on search-error with Retry; provider.not_found maps to search-no-results',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 800));
        var mode = 'error';
        await tester.pumpWidget(
          _app(
            SearchScreen(
              debounce: const Duration(milliseconds: 50),
              source: (query, page) async {
                if (mode == 'error') {
                  throw const _SearchTestFailure(
                    'provider.unavailable',
                    'The provider is unavailable right now. (503)',
                  );
                }
                if (mode == 'not_found') {
                  throw const _SearchTestFailure(
                    'provider.not_found',
                    'Not found',
                  );
                }
                return TitlePage(
                  items: [
                    _item(
                      '${query.kind.name}-1',
                      'Recovered Hit',
                      query.kind == TitleKind.movie
                          ? MediaKind.movie
                          : MediaKind.episode,
                    ),
                  ],
                );
              },
            ),
          ),
        );

        final field = find.byKey(const ValueKey('search-field'));
        await tester.enterText(field, 'matrix');
        await tester.pump(const Duration(milliseconds: 60));
        await tester.pump();
        expect(find.byKey(const ValueKey('search-prompt')), findsNothing);
        expect(find.byKey(const ValueKey('search-error')), findsOneWidget);

        // Retry recovers cleanly.
        mode = 'ok';
        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('search-groups')), findsOneWidget);

        // provider.not_found maps cleanly to search-no-results (never error or prompt).
        mode = 'not_found';
        await tester.enterText(field, 'missingtitle');
        await tester.pump(const Duration(milliseconds: 60));
        await tester.pump();
        expect(find.byKey(const ValueKey('search-prompt')), findsNothing);
        expect(find.byKey(const ValueKey('search-error')), findsNothing);
        expect(find.byKey(const ValueKey('search-no-results')), findsOneWidget);
      },
    );

    test('clampQuery trims, collapses whitespace, and preserves surrogate pairs', () {
      expect(LibrarySearchController.clampQuery('  hello   world  '), 'hello world');
      final emoji = '🎬' * 60; // 120 UTF-16 code units (60 surrogate pairs)
      final clamped = LibrarySearchController.clampQuery(emoji);
      expect(clamped.length, lessThanOrEqualTo(LibrarySearchController.maxQueryLength));
      // Must not end on a lone lead surrogate.
      expect(clamped.codeUnitAt(clamped.length - 1) & 0xFC00, isNot(0xD800));
    });
  });

  group('N20 search keyboard & TV focus navigation', () {
    testWidgets(
      'ArrowUp traverses grid rows row-by-row -> FilterBar -> Kind Chips -> TextField; ArrowDown enters Kind Chips first',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 900));
        final movies = [
          for (var i = 0; i < 18; i++) _item('m$i', 'Movie $i', MediaKind.movie),
        ];
        await tester.pumpWidget(
          _app(
            SearchScreen(
              debounce: const Duration(milliseconds: 20),
              source: (query, page) async => TitlePage(
                items: query.kind == TitleKind.movie ? movies : const [],
              ),
            ),
          ),
        );

        final field = find.byKey(const ValueKey('search-field'));
        await tester.enterText(field, 'movie');
        await tester.pump(const Duration(milliseconds: 40));
        await tester.pumpAndSettle();

        // Switch to Movies grid mode so FilterBar + multi-row grid are mounted.
        await tester.tap(find.byKey(const ValueKey('title-kind-movie')));
        await tester.pumpAndSettle();
        expect(find.byType(PagedTitleGrid), findsOneWidget);

        // ArrowDown from TextField goes to Kind chips (NOT skipping to grid-item-0).
        tester.widget<TextField>(field).focusNode!.requestFocus();
        await tester.pump();
        expect(_focusedValueKey(), 'search-field');
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        expect(_focusedValueKey(), startsWith('title-kind-'));

        // Focus a tile in a lower grid row (row 2) and step up row-by-row without teleporting straight to search-field.
        final row2Tile = find.byKey(const ValueKey('grid-item-12'));
        expect(row2Tile, findsOneWidget);
        Focus.of(
          tester.element(find.descendant(of: row2Tile, matching: find.byType(Text)).first),
        ).requestFocus();
        await tester.pump();
        expect(
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<FocusableCard>()
              ?.itemId,
          'm12',
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pump();
        final afterFirstUpCard = FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<FocusableCard>();
        expect(
          _focusedValueKey(),
          isNot('search-field'),
          reason: 'Up from row 2 must step to row 1, not teleport to search-field',
        );
        expect(afterFirstUpCard, isNotNull);
        expect(afterFirstUpCard!.itemId, isNot('m12'));

        // Keep pressing Up until we pass through Kind Chips and reach search-field.
        final visited = <String>[?_focusedValueKey()];
        for (var i = 0; i < 8 && _focusedValueKey() != 'search-field'; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
          await tester.pump();
          if (_focusedValueKey() case final k?) visited.add(k);
        }
        expect(_focusedValueKey(), 'search-field');
        expect(
          visited.any((k) => k.startsWith('title-kind-')),
          isTrue,
          reason: 'Up traversal must visit Kind Chips before TextField (visited: $visited)',
        );
      },
    );

    testWidgets('onSubmitted focuses first result in grouped mode', (tester) async {
      await setLogicalSize(tester, const Size(1280, 800));
      await tester.pumpWidget(
        _app(
          SearchScreen(
            debounce: const Duration(milliseconds: 20),
            source: (query, page) async => TitlePage(
              items: [
                _item(
                  '${query.kind.name}-1',
                  'Dune ${query.kind.name}',
                  query.kind == TitleKind.movie
                      ? MediaKind.movie
                      : MediaKind.episode,
                ),
              ],
            ),
          ),
        ),
      );

      final field = find.byKey(const ValueKey('search-field'));
      await tester.enterText(field, 'Dune');
      await tester.pump(const Duration(milliseconds: 40));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('search-groups')), findsOneWidget);

      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.context?.widget.key,
        const ValueKey<String>('row-0-item-0'),
      );
      expect(
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<FocusableCard>()
            ?.itemId,
        'movie-1',
      );
    });

    testWidgets(
      'Desktop Escape, caret-0 Left (to DesktopSidebar), and text-end Right (to Clear X)',
      (tester) async {
        await setLogicalSize(tester, const Size(1440, 900));
        await tester.pumpWidget(
          _shellApp(
            searchPage: SearchScreen(
              debounce: const Duration(milliseconds: 20),
              source: (query, page) async => TitlePage(
                items: [
                  _item(
                    '${query.kind.name}-1',
                    'Matrix ${query.kind.name}',
                    query.kind == TitleKind.movie
                        ? MediaKind.movie
                        : MediaKind.episode,
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final field = find.byKey(const ValueKey('search-field'));
        await tester.tap(field);
        await tester.pump();
        await tester.enterText(field, 'matrix');
        await tester.pump(const Duration(milliseconds: 40));
        await tester.pumpAndSettle();

        // Caret at end -> ArrowRight focuses Clear X button.
        final editable = tester.widget<TextField>(field);
        editable.controller!.selection = TextSelection.collapsed(
          offset: editable.controller!.text.length,
        );
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(_focusedValueKey(), isNot('search-field'));
        expect(
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<AppTextField>(),
          isNotNull,
          reason: 'ArrowRight at text end should focus Clear X inside AppTextField',
        );

        // Return to field with caret at 0 -> ArrowLeft enters DesktopSidebar.
        editable.focusNode!.requestFocus();
        await tester.pump();
        editable.controller!.selection = const TextSelection.collapsed(offset: 0);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        expect(
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<DesktopSidebar>(),
          isNotNull,
          reason: 'Caret-0 ArrowLeft must move focus into DesktopSidebar',
        );

        // Focus back in field with results -> Desktop Escape moves focus to results.
        editable.focusNode!.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<FocusableCard>()
              ?.itemId,
          'movie-1',
        );

        // Clear text so prompt/recents is empty -> Escape from empty field moves to DesktopSidebar.
        editable.controller!.clear();
        await tester.pumpAndSettle();
        // Wait: clearing after a search shows recents; Escape focuses recent[0].
        editable.focusNode!.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(_focusedValueKey(), 'recent-matrix');
      },
    );

    testWidgets(
      'TV PageEntryFocus in AppShell aligns with recent[0] when query is empty and recents exist',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 720));
        final controller = LibrarySearchController(
          search: (_) async => [_item('a', 'Alpha', MediaKind.movie)],
          debounce: const Duration(milliseconds: 10),
        );
        controller.updateQuery('alpha');
        await tester.pump(const Duration(milliseconds: 30));
        controller.updateQuery('');

        await tester.pumpWidget(
          _shellApp(
            tv: true,
            activeId: 'home',
            searchPage: SearchScreen(
              search: (_) async => const [],
              controller: controller,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Switch from Home to Search via AppShell; TV entry focus must land on recent[0].
        final select = AppShellScope.selectOf(
          tester.element(find.byType(SizedBox).first),
        )!;
        select('search');
        await tester.pumpAndSettle();
        expect(_focusedValueKey(), 'recent-alpha');
        controller.dispose();
      },
    );
  });

  group('S43 & S21 search speed, local prefix matches & 120-rune clamp', () {
    testWidgets(
      '180 ms default debounce, 0 ms submit, instant local prefix matches, and stale response rejection',
      (tester) async {
        final calls = <String>[];
        final pending = <String, Completer<List<MediaItem>>>{};
        final controller = LibrarySearchController(
          localSearch: (q) => q.startsWith('in')
              ? <MediaItem>[
                  _item('tmdb:movie:27205', 'Inception', MediaKind.movie),
                ]
              : const <MediaItem>[],
          search: (q) {
            calls.add(q);
            return (pending[q] = Completer<List<MediaItem>>()).future;
          },
        );
        addTearDown(controller.dispose);

        // Instant local prefix match appears immediately before 180 ms debounce fires.
        controller.updateQuery('inc');
        expect(controller.status, LibrarySearchStatus.results);
        expect(controller.isShowingLocalMatches, isTrue);
        expect(controller.isBusy, isTrue);
        expect(controller.flatResults.map((i) => i.title), ['Inception']);
        expect(calls, isEmpty);

        // Before 180 ms: live search still not fired.
        await tester.pump(const Duration(milliseconds: 150));
        expect(calls, isEmpty);

        // At 180 ms: live search fires.
        await tester.pump(const Duration(milliseconds: 40));
        expect(calls, ['inc']);

        // User types a newer query and hits Enter (0 ms immediate dispatch).
        controller.updateQuery('inter');
        controller.submit();
        expect(calls, ['inc', 'inter']);

        // Newer response arrives first.
        pending['inter']!.complete(<MediaItem>[
          _item('tmdb:movie:157336', 'Interstellar', MediaKind.movie),
        ]);
        await tester.pump();
        expect(controller.isShowingLocalMatches, isFalse);
        expect(controller.flatResults.map((i) => i.title), ['Interstellar']);

        // Stale slower response arrives later and must NOT overwrite newer results.
        pending['inc']!.complete(<MediaItem>[
          _item('tmdb:movie:999', 'Stale Result', MediaKind.movie),
        ]);
        await tester.pump();
        expect(controller.flatResults.map((i) => i.title), ['Interstellar']);
      },
    );

    testWidgets(
      'S21: 250-char ASCII + Persian query clamps safely at 120 Unicode runes with 0 error states',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 800));
        final seen = <String>[];
        await tester.pumpWidget(
          _app(
            SearchScreen(
              debounce: const Duration(milliseconds: 40),
              source: (query, page) async {
                seen.add(query.searchText);
                return TitlePage(items: const <MediaItem>[]);
              },
            ),
          ),
        );

        final mixed250 = '${'فیلم ' * 30}${'matrix ' * 20}';
        expect(mixed250.runes.length, greaterThan(200));
        expect(mixed250.length, greaterThanOrEqualTo(250));

        await tester.enterText(
          find.byKey(const ValueKey('search-field')),
          mixed250,
        );
        await tester.pump(const Duration(milliseconds: 60));
        await tester.pump();

        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('search-error')), findsNothing);
        expect(find.byKey(const ValueKey('search-no-results')), findsOneWidget);
        expect(seen, isNotEmpty);
        expect(seen.last.runes.length, lessThanOrEqualTo(120));
        expect(LibrarySearchController.maxQueryLength, 120);
      },
    );
  });

  group('Phase 05 S13 search badges and cast photos', () {
    testWidgets(
      'S13: non-feature entries show Short/Special/Compilation badges while feature_film shows none; cast tiles show RoutedNetworkImage or initials',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 900));
        UiPerson? tappedPerson;
        await tester.pumpWidget(
          _app(
            SearchScreen(
              debounce: const Duration(milliseconds: 20),
              onPersonTap: (p) => tappedPerson = p,
              source: (query, page) async {
                if (query.kind == TitleKind.tv) {
                  return TitlePage(items: const <MediaItem>[]);
                }
                return TitlePage(
                  items: [
                    _item('m-feat', 'Feature Movie', MediaKind.movie),
                    _item('m-short', 'Five Minute Short', MediaKind.movie),
                    _item('m-comp', 'Greatest Hits', MediaKind.movie),
                    _item('m-spec', 'Live Special', MediaKind.movie),
                  ],
                  metadata: {
                    'm-feat': TitleMetadata(contentClass: 'feature_film'),
                    'm-short': TitleMetadata(contentClass: 'short_film'),
                    'm-comp': TitleMetadata(contentClass: 'compilation_video'),
                    'm-spec': TitleMetadata(
                      contentClass: 'tv_special_or_episode',
                    ),
                  },
                );
              },
              peopleSearch: (q, {cancel}) async => const [
                UiPerson(
                  id: 'nm0000206',
                  name: 'Keanu Reeves',
                  role: 'Acting',
                  photoUrl: 'https://img.genotv.net/t/p/w185/keanu.jpg',
                ),
                UiPerson(
                  id: 'nm9999999',
                  name: 'No Photo Actor',
                  role: 'Acting',
                ),
              ],
            ),
          ),
        );

        final field = find.byKey(const ValueKey('search-field'));
        await tester.enterText(field, 'keanu');
        await tester.pump(const Duration(milliseconds: 40));
        await tester.pump();

        // Normal feature_film has zero badge; non-feature classes show subtle badges.
        expect(
          find.byKey(const ValueKey('content-class-badge-m-feat')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('content-class-badge-m-short')),
          findsOneWidget,
        );
        expect(find.text('Short'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('content-class-badge-m-comp')),
          findsOneWidget,
        );
        expect(find.text('Compilation'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('content-class-badge-m-spec')),
          findsOneWidget,
        );
        expect(find.text('Special'), findsOneWidget);

        // Cast shelf renders RoutedNetworkImage when photoUrl is set and initials fallback when null.
        expect(find.byKey(const ValueKey('search-group-people')), findsOneWidget);
        final photoImage = tester.widget<Image>(
          find.byKey(const ValueKey('search-person-photo-nm0000206')),
        );
        expect(photoImage.image, isA<RoutedNetworkImage>());
        expect(
          (photoImage.image as RoutedNetworkImage).url,
          'https://img.genotv.net/t/p/w185/keanu.jpg',
        );
        expect(
          find.byKey(const ValueKey('search-person-initials-nm9999999')),
          findsOneWidget,
        );
        expect(find.text('NA'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('search-person-nm0000206')));
        await tester.pump();
        expect(tappedPerson?.id, 'nm0000206');
      },
    );

    testWidgets(
      'grouped search renders _controller.groups while isShowingLocalMatches is true before remote settles',
      (tester) async {
        final remoteCompleter = Completer<TitlePage>();
        await tester.pumpWidget(
          _app(
            SearchScreen(
              debounce: const Duration(milliseconds: 50),
              localSearch: (q) => q.contains('ray')
                  ? const [
                      MediaItem(
                        id: 'local-ray',
                        title: 'Ray Gunn Local',
                        kind: MediaKind.movie,
                        year: 2026,
                      ),
                    ]
                  : const [],
              source: (query, page) => query.kind == TitleKind.movie
                  ? remoteCompleter.future
                  : Future<TitlePage>.value(TitlePage(items: const [])),
              onItemTap: (_) {},
            ),
          ),
        );

        await tester.enterText(
          find.byKey(const ValueKey('search-field')),
          'ray gunn',
        );
        await tester.pump();

        // While remote search is still pending, grouped search must display the
        // local matches from _controller.groups rather than empty _firstPages.
        expect(find.byKey(const ValueKey('search-groups')), findsOneWidget);
        expect(find.text('Ray Gunn Local'), findsOneWidget);

        // Once remote search finishes, remote results replace local matches.
        await tester.pump(const Duration(milliseconds: 60));
        remoteCompleter.complete(
          TitlePage(
            items: const [
              MediaItem(
                id: 'remote-ray',
                title: 'Ray Gunn Remote',
                kind: MediaKind.movie,
                year: 2026,
              ),
            ],
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(find.text('Ray Gunn Remote'), findsOneWidget);
        expect(find.text('Ray Gunn Local'), findsNothing);
      },
    );
  });
}
