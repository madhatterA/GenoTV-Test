import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

Widget _app(Widget home) => MaterialApp(
  localizationsDelegates: AppStrings.localizationsDelegates,
  supportedLocales: AppStrings.supportedLocales,
  theme: AppTheme.dark(tv: false),
  home: home,
);

MediaItem _item(String id, String title, MediaKind kind) =>
    MediaItem(id: id, title: title, kind: kind);

void main() {
  testWidgets(
    'typing uses typeahead=true, coalesces normalized duplicates, cancels superseded, and upgrades on submit without hiding results',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 800));
      final calls = <(TitleQuery, int)>[];
      final gates = <Completer<TitlePage>>[];
      Completer<TitlePage>? fullGate;
      var staleGateCompleted = false;

      await tester.pumpWidget(
        _app(
          SearchScreen(
            source: (query, page) {
              calls.add((query, page));
              if (query.searchText == 'ab') {
                final gate = Completer<TitlePage>();
                gates.add(gate);
                return gate.future.whenComplete(() => staleGateCompleted = true);
              }
              if (!query.typeahead && query.kind == TitleKind.movie) {
                fullGate = Completer<TitlePage>();
                return fullGate!.future;
              }
              return Future<TitlePage>.value(
                TitlePage(
                  items: [
                    _item(
                      '${query.kind.name}-${query.typeahead ? 'instant' : 'full'}',
                      query.kind == TitleKind.movie
                          ? (query.typeahead ? 'Dune (Instant)' : 'Dune (Full)')
                          : 'Dune Show',
                      query.kind == TitleKind.movie
                          ? MediaKind.movie
                          : MediaKind.episode,
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      );

      final field = find.byKey(const ValueKey('search-field'));
      await tester.enterText(field, 'ab');
      await tester.pump(const Duration(milliseconds: 260));
      expect(calls, hasLength(2));
      final abCancel = calls.first.$1.cancelToken;
      expect(abCancel, isNotNull);
      expect(abCancel!.isCancelled, isFalse);

      // Typing a newer query cancels the in-flight typeahead request immediately.
      await tester.enterText(field, 'Dune');
      expect(abCancel.isCancelled, isTrue);

      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump();
      expect(calls.where((c) => c.$1.searchText == 'Dune'), hasLength(2));
      expect(
        calls.where((c) => c.$1.searchText == 'Dune').every((c) => c.$1.typeahead),
        isTrue,
      );
      expect(find.text('Dune (Instant)'), findsOneWidget);

      // Whitespace/case duplicates do not re-trigger another network search.
      final callsBeforeDup = calls.length;
      await tester.enterText(field, '  dune  ');
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump();
      expect(calls, hasLength(callsBeforeDup));

      // Late completion from superseded 'ab' request never replaces visible 'Dune' results.
      for (final gate in gates) {
        if (!gate.isCompleted) {
          gate.complete(
            TitlePage(items: [_item('stale-ab', 'Stale AB Result', MediaKind.movie)]),
          );
        }
      }
      await tester.pump();
      expect(staleGateCompleted, isTrue);
      expect(find.text('Stale AB Result'), findsNothing);
      expect(find.text('Dune (Instant)'), findsOneWidget);

      // Explicit submit upgrades immediately to full search while keeping results visible.
      await tester.enterText(field, 'Dune');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pump();
      expect(find.text('Dune (Instant)'), findsOneWidget);
      expect(fullGate, isNotNull);
      fullGate!.complete(
        TitlePage(
          items: [_item('movie-full', 'Dune (Full)', MediaKind.movie)],
        ),
      );
      await tester.pump();
      final fullCalls = calls.where((c) => !c.$1.typeahead).toList();
      expect(fullCalls, hasLength(2));
      expect(find.text('Dune (Full)'), findsOneWidget);
    },
  );

  testWidgets('zero stale renders during rapid out-of-order typing burst', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(1280, 800));
    final pending = <String, List<Completer<TitlePage>>>{};
    final observedRendered = <String>[];

    await tester.pumpWidget(
      _app(
        SearchScreen(
          debounce: const Duration(milliseconds: 100),
          source: (query, page) {
            final gate = Completer<TitlePage>();
            (pending[query.searchText] ??= []).add(gate);
            return gate.future;
          },
        ),
      ),
    );

    final field = find.byKey(const ValueKey('search-field'));
    await tester.enterText(field, 'av');
    await tester.pump(const Duration(milliseconds: 110));
    await tester.enterText(field, 'ava');
    await tester.pump(const Duration(milliseconds: 110));
    await tester.enterText(field, 'avatar');
    await tester.pump(const Duration(milliseconds: 110));

    // Complete newest first, then oldest out-of-order.
    for (final gate in pending['avatar'] ?? const <Completer<TitlePage>>[]) {
      gate.complete(
        TitlePage(items: [_item('avatar-1', 'Avatar Hit', MediaKind.movie)]),
      );
    }
    await tester.pump();
    for (final key in ['av', 'ava']) {
      for (final gate in pending[key] ?? const <Completer<TitlePage>>[]) {
        gate.complete(
          TitlePage(items: [_item('stale-$key', 'Stale $key', MediaKind.movie)]),
        );
      }
    }
    await tester.pump();

    for (final text in tester.widgetList<Text>(find.byType(Text))) {
      if (text.data != null &&
          (text.data!.contains('Stale') || text.data == 'Avatar Hit')) {
        observedRendered.add(text.data!);
      }
    }
    expect(observedRendered.where((s) => s.contains('Stale')), isEmpty);
    expect(find.text('Avatar Hit'), findsWidgets);
  });

  testWidgets(
    'debounce comparison across 150ms, 250ms, and 350ms measures input-to-paint and wasted requests',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 800));

      Future<({int inputToPaintMs, int requests, int cancelled})> runProfile(
        Duration debounce,
      ) async {
        // Keystroke burst with realistic 180ms pause mid-phrase:
        // "br"(0ms) -> "bre"(80ms) -> "brea"(160ms) -> pause 190ms -> "break"(350ms) -> "breaking"(440ms)
        const steps = <(int deltaMs, String text)>[
          (0, 'br'),
          (80, 'bre'),
          (80, 'brea'),
          (190, 'break'),
          (90, 'breaking'),
        ];
        const responseDelayMs = 15;
        var requests = 0;
        var cancelled = 0;
        var elapsedSinceStartMs = 0;
        var lastEditMs = 0;
        int? paintMs;

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(
          _app(
            SearchScreen(
              key: ValueKey('debounce-${debounce.inMilliseconds}'),
              debounce: debounce,
              source: (query, page) {
                requests++;
                query.cancelToken?.onCancel(() => cancelled++);
                return Future<TitlePage>.delayed(
                  const Duration(milliseconds: responseDelayMs),
                  () => TitlePage(
                    items: [
                      _item(
                        '${query.kind.name}-${query.searchText}',
                        query.kind == TitleKind.movie
                            ? 'Result ${query.searchText}'
                            : 'Show ${query.searchText}',
                        query.kind == TitleKind.movie
                            ? MediaKind.movie
                            : MediaKind.episode,
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        );

        final field = find.byKey(const ValueKey('search-field'));
        for (final (delta, text) in steps) {
          if (delta > 0) {
            await tester.pump(Duration(milliseconds: delta));
            elapsedSinceStartMs += delta;
          }
          await tester.enterText(field, text);
          lastEditMs = elapsedSinceStartMs;
          await tester.pump();
        }

        while (paintMs == null) {
          await tester.pump(const Duration(milliseconds: 5));
          elapsedSinceStartMs += 5;
          if (find.text('Result breaking').evaluate().isNotEmpty) {
            paintMs = elapsedSinceStartMs - lastEditMs;
          }
          if (elapsedSinceStartMs > 2000) {
            fail('Timed out waiting for final result paint');
          }
        }
        await tester.pumpWidget(const SizedBox.shrink());
        return (
          inputToPaintMs: paintMs,
          requests: requests,
          cancelled: cancelled,
        );
      }

      final r150 = await runProfile(const Duration(milliseconds: 150));
      final r250 = await runProfile(const Duration(milliseconds: 250));
      final r350 = await runProfile(const Duration(milliseconds: 350));

      debugPrint(
        'Fix7 debounce benchmark: '
        '150ms=(paint:${r150.inputToPaintMs}ms, req:${r150.requests}, cancel:${r150.cancelled}) '
        '250ms=(paint:${r250.inputToPaintMs}ms, req:${r250.requests}, cancel:${r250.cancelled}) '
        '350ms=(paint:${r350.inputToPaintMs}ms, req:${r350.requests}, cancel:${r350.cancelled})',
      );

      // 250ms cuts final input-to-paint by ~100ms vs 350ms without triggering
      // the extra mid-pause wasted request that 150ms fires during a 190ms pause.
      expect(r250.inputToPaintMs, lessThan(r350.inputToPaintMs));
      expect(r250.requests, lessThan(r150.requests));
      expect(r250.requests, equals(r350.requests));
    },
  );

  testWidgets(
    'Phase 05 T01: non-feature content classes remain searchable and badged',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 800));
      await tester.pumpWidget(
        _app(
          SearchScreen(
            source: (query, page) async {
              if (query.kind == TitleKind.tv) {
                return TitlePage(
                  items: const <MediaItem>[
                    MediaItem(
                      id: 'tmdb:tv:701',
                      title: 'Comedy Special',
                      kind: MediaKind.episode,
                    ),
                  ],
                  metadata: <String, TitleMetadata>{
                    'tmdb:tv:701': TitleMetadata(
                      contentClass: 'tv_special_or_episode',
                    ),
                  },
                );
              }
              return TitlePage(
                items: const <MediaItem>[
                  MediaItem(
                    id: 'tmdb:movie:700',
                    title: 'Pixar Short',
                    kind: MediaKind.movie,
                  ),
                  MediaItem(
                    id: 'tmdb:movie:702',
                    title: 'Regular Movie',
                    kind: MediaKind.movie,
                  ),
                ],
                metadata: <String, TitleMetadata>{
                  'tmdb:movie:700': TitleMetadata(contentClass: 'short_film'),
                  'tmdb:movie:702': TitleMetadata(contentClass: 'feature_film'),
                },
              );
            },
          ),
        ),
      );

      final field = find.byKey(const ValueKey('search-field'));
      await tester.enterText(field, 'special');
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump();

      expect(find.text('Pixar Short'), findsOneWidget);
      expect(find.text('Regular Movie'), findsOneWidget);
      expect(find.text('Comedy Special'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('content-class-badge-tmdb:movie:700')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('content-class-badge-tmdb:movie:702')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('content-class-badge-tmdb:tv:701')),
        findsOneWidget,
      );
    },
  );

  test(
    'LibrarySearchController emits search.local for instant preview and keeps search.results for remote completion',
    () async {
      final startIndex = InputTiming.perfLines.length;
      final remoteGate = Completer<List<MediaItem>>();
      final controller = LibrarySearchController(
        debounce: const Duration(milliseconds: 20),
        localSearch: (query) => query == 'matrix'
            ? <MediaItem>[_item('tmdb:movie:603', 'The Matrix', MediaKind.movie)]
            : const <MediaItem>[],
        search: (_) => remoteGate.future,
      );
      addTearDown(controller.dispose);

      controller.updateQuery('matrix');
      final afterLocal = InputTiming.perfLines.skip(startIndex).toList();
      expect(
        afterLocal.any((line) => line.startsWith('perf search.local ')),
        isTrue,
      );
      expect(
        afterLocal.any((line) => line.startsWith('perf search.results ')),
        isFalse,
      );

      await Future<void>.delayed(const Duration(milliseconds: 40));
      remoteGate.complete(<MediaItem>[
        _item('tmdb:movie:603', 'The Matrix', MediaKind.movie),
        _item('tmdb:movie:604', 'The Matrix Reloaded', MediaKind.movie),
      ]);
      await Future<void>.delayed(Duration.zero);

      final afterRemote = InputTiming.perfLines.skip(startIndex).toList();
      expect(
        afterRemote.any((line) => line.startsWith('perf search.results ')),
        isTrue,
      );
    },
  );
}
