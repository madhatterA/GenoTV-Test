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
}
