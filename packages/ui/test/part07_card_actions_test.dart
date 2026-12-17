import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:contracts/fakes.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/src/focus/line_end_stop.dart';
import 'package:ui/ui.dart';

import 'support/fixture_artwork.dart';
import 'support/surface_size.dart';

// Part 07 p06: one full menu on every poster, hover "...", one-time hints,
// TV titles and the TV summary "More".

final List<MediaItem> _items = <MediaItem>[
  for (var i = 0; i < 3; i++)
    MediaItem(
      id: 'it-$i',
      title: 'Title number $i',
      kind: MediaKind.movie,
      artwork: Uri.parse('https://example.invalid/it/$i.jpg?ar=port'),
    ),
];

const PlatformCapabilities _tvCaps = PlatformCapabilities.directionalPad();

Future<void> _pump(
  WidgetTester tester,
  Widget child, {
  PlatformCapabilities caps = const PlatformCapabilities(),
  bool tv = false,
  Size size = const Size(1920, 1080),
  Set<String>? seenHints,
  bool favourites = true,
}) async {
  final resolver = await loadFixtureArtworkResolver(tester);
  await setLogicalSize(tester, size);
  Widget body = child;
  if (seenHints != null) {
    body = HintsScope(
      seen: seenHints.contains,
      markSeen: seenHints.add,
      child: body,
    );
  }
  if (favourites) {
    body = FavouritesScope(repository: FakeFavouritesRepository(), child: body);
  }
  await tester.pumpWidget(
    ArtworkResolverScope(
      resolver: resolver,
      child: MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: tv),
        home: AdaptiveBehavior(
          capabilities: caps,
          child: Scaffold(body: body),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Widget _shelf({
  bool continueRow = false,
  Map<String, PlaybackProgress>? progress,
}) => MediaShelf(
  title: 'Shelf',
  isContinueRow: continueRow,
  items: _items,
  memory: FocusMemory(),
  progress: progress ?? const <String, PlaybackProgress>{},
  onFocused: (_) {},
  onItemTap: (_) {},
  onRemove: (_) async => true,
);

Future<void> _openMenu(WidgetTester tester, String id) async {
  await tester.longPress(find.byKey(ValueKey<String>(id)));
  await tester.pumpAndSettle();
}

void _expectFullMenu({bool remove = false}) {
  expect(find.text('Play'), findsOneWidget);
  expect(find.text('Details'), findsOneWidget);
  expect(find.text('Like'), findsOneWidget);
  expect(
    find.text('Remove from Continue Watching'),
    remove ? findsOneWidget : findsNothing,
  );
}

void main() {
  group('one menu on every poster', () {
    testWidgets('shelf poster: Play, Details, Like; no Remove', (tester) async {
      await _pump(tester, _shelf());
      await _openMenu(tester, 'it-1');
      _expectFullMenu();
    });

    testWidgets('continue row adds Remove; Resume shows the saved time', (
      tester,
    ) async {
      await _pump(
        tester,
        _shelf(
          continueRow: true,
          progress: <String, PlaybackProgress>{
            'it-1': PlaybackProgress(
              mediaId: 'it-1',
              position: const Duration(hours: 1, minutes: 7),
              duration: const Duration(hours: 2),
              updatedAt: DateTime.utc(2026),
              completed: false,
            ),
          },
        ),
      );
      await _openMenu(tester, 'it-1');
      expect(find.text('Resume at 1:07'), findsOneWidget);
      expect(find.text('Details'), findsOneWidget);
      expect(find.text('Like'), findsOneWidget);
      expect(find.text('Remove from Continue Watching'), findsOneWidget);
    });

    testWidgets('Home continue row: Remove calls back, toast offers Undo', (
      tester,
    ) async {
      final removed = <String>[];
      final undone = <String>[];
      await _pump(
        tester,
        MediaRow(
          title: 'Continue',
          isContinue: true,
          items: _items,
          memory: FocusMemory(),
          onFocused: (_) {},
          onItemTap: (_) {},
          onRemove: (item) async {
            removed.add(item.id);
            return true;
          },
          onUndoRemove: (item) async {
            undone.add(item.id);
            return true;
          },
        ),
      );
      await _openMenu(tester, 'it-1');
      await tester.tap(find.text('Remove from Continue Watching'));
      await tester.pumpAndSettle();
      expect(removed, ['it-1']);
      expect(find.text('Removed from Continue Watching'), findsOneWidget);
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(undone, ['it-1']);
    });

    testWidgets('row poster', (tester) async {
      await _pump(
        tester,
        MediaRow(
          title: 'Row',
          items: _items,
          memory: FocusMemory(),
          onFocused: (_) {},
          onItemTap: (_) {},
        ),
      );
      await _openMenu(tester, 'it-1');
      _expectFullMenu();
    });

    testWidgets('grid poster', (tester) async {
      await _pump(
        tester,
        MediaGrid(
          items: _items,
          memory: FocusMemory(),
          onFocused: (_) {},
          onItemTap: (_) {},
        ),
      );
      await _openMenu(tester, 'it-1');
      _expectFullMenu();
    });

    testWidgets(
      'Like in the menu toasts and saves; the menu then says Unlike',
      (tester) async {
        await _pump(tester, _shelf());
        await _openMenu(tester, 'it-0');
        await tester.tap(find.text('Like'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.text('Added to Liked'), findsOneWidget);
        await tester.pump(const Duration(seconds: 6));
        await tester.pump(const Duration(milliseconds: 500));
        await _openMenu(tester, 'it-0');
        expect(find.text('Remove from Liked'), findsOneWidget);
      },
    );
  });

  group('hover "..." button', () {
    testWidgets('desktop hover shows it and it opens the same menu', (
      tester,
    ) async {
      await _pump(tester, _shelf());
      expect(find.byKey(const ValueKey<String>('card-more')), findsNothing);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(
        tester.getCenter(find.byKey(const ValueKey<String>('it-1'))),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('card-more')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey<String>('card-more')));
      await tester.pumpAndSettle();
      _expectFullMenu();
    });

    testWidgets('no hover button on TV', (tester) async {
      await _pump(tester, _shelf(), caps: _tvCaps, tv: true);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(
        tester.getCenter(find.byKey(const ValueKey<String>('it-1'))),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('card-more')), findsNothing);
    });
  });

  group('one-time hints', () {
    testWidgets('TV: "Hold OK for options" on first card focus, never again', (
      tester,
    ) async {
      final seen = <String>{};
      await _pump(tester, _shelf(), caps: _tvCaps, tv: true, seenHints: seen);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Hold OK for options'), findsOneWidget);
      expect(seen, contains('cardOptions'));
      await tester.pump(const Duration(seconds: 6));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Hold OK for options'), findsNothing);

      // "Restart": a fresh tree reading the same persisted flags.
      await tester.pumpWidget(const SizedBox());
      await _pump(tester, _shelf(), caps: _tvCaps, tv: true, seenHints: seen);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Hold OK for options'), findsNothing);
    });

    testWidgets('TV Home: "Press ◀ for the menu" once', (tester) async {
      final seen = <String>{};
      Widget home() => HomeScreen(
        viewModel: HomeViewModel(
          rows: <HomeRow>[HomeRow(title: 'Row', items: _items)],
        ),
        onItemTap: (_) {},
      );
      await _pump(tester, home(), caps: _tvCaps, tv: true, seenHints: seen);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Press ◀ for the menu'), findsOneWidget);
      expect(seen, contains('tvHomeMenu'));
      await tester.pump(const Duration(seconds: 6));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpWidget(const SizedBox());
      await _pump(tester, home(), caps: _tvCaps, tv: true, seenHints: seen);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Press ◀ for the menu'), findsNothing);
    });

    testWidgets('no hints without a store (HintsScope absent)', (tester) async {
      await _pump(tester, _shelf(), caps: _tvCaps, tv: true);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Hold OK for options'), findsNothing);
    });
  });

  group('TV', () {
    testWidgets('unfocused posters show a one-line title', (tester) async {
      await _pump(tester, _shelf(), caps: _tvCaps, tv: true);
      final titles = find.byKey(const ValueKey<String>('title-card-name'));
      expect(titles, findsNWidgets(_items.length));
      // Card 0 autofocuses on mount under N18; remaining cards are unfocused.
      final texts = tester
          .widgetList<Text>(
            find.descendant(of: titles, matching: find.byType(Text)),
          )
          .toList();
      for (final text in texts.skip(1)) {
        expect(text.maxLines, 1);
      }
    });

    testWidgets('detail "More" opens the full summary; Back closes it', (
      tester,
    ) async {
      final summary = List<String>.filled(
        40,
        'A long sentence of summary.',
      ).join(' ');
      await _pump(
        tester,
        MovieDetailScreen(
          presentation: MovieDetailPresentation(
            item: _items.first,
            summary: summary,
          ),
          onPlay: () {},
        ),
        caps: _tvCaps,
        tv: true,
        size: const Size(1920, 1080),
      );
      final more = find.byKey(const ValueKey<String>('detail-summary-more'));
      expect(more, findsOneWidget);
      expect(find.text(summary), findsOneWidget);
      await tester.tap(more);
      await tester.pumpAndSettle();
      expect(find.text(summary), findsNWidgets(2));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text(summary), findsOneWidget);
    });

    testWidgets('a short summary has no "More"', (tester) async {
      await _pump(
        tester,
        MovieDetailScreen(
          presentation: MovieDetailPresentation(
            item: _items.first,
            summary: 'Short.',
          ),
          onPlay: () {},
        ),
        caps: _tvCaps,
        tv: true,
      );
      expect(
        find.byKey(const ValueKey<String>('detail-summary-more')),
        findsNothing,
      );
    });
  });

  group('N10, N12, N18 modal sheets, focus primitives, and RTL LineEndStop', () {
    testWidgets(
      'N10: showAppSheet preserves keyboard InputMode, traps arrows, dismisses on Escape/Backspace, and restores opener focus',
      (tester) async {
        final opener = FocusNode(debugLabel: 'sheet-opener');
        final outside = FocusNode(debugLabel: 'outside');
        addTearDown(() {
          opener.dispose();
          outside.dispose();
        });
        InputMode? sheetMode;
        await _pump(
          tester,
          Row(
            children: [
              AppButton.secondary(
                label: 'Outside',
                focusNode: outside,
                onActivate: () {},
              ),
              Builder(
                builder: (ctx) => AppButton.primary(
                  label: 'Open Sheet',
                  focusNode: opener,
                  onActivate: () => showAppSheet<void>(
                    ctx,
                    (sheetCtx) {
                      sheetMode = AdaptiveBehavior.of(sheetCtx).inputMode;
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          AppRow(
                            label: 'Sheet Item 1',
                            autofocus: true,
                            onActivate: () {},
                          ),
                          AppRow(label: 'Sheet Item 2', onActivate: () {}),
                        ],
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
        );

        opener.requestFocus();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();

        expect(find.text('Sheet Item 1'), findsOneWidget);
        expect(sheetMode, InputMode.keyboard);

        // Arrows stay trapped inside sheet (never jump to outside/opener).
        for (final key in const [
          LogicalKeyboardKey.arrowLeft,
          LogicalKeyboardKey.arrowRight,
          LogicalKeyboardKey.arrowUp,
          LogicalKeyboardKey.arrowDown,
        ]) {
          await tester.sendKeyEvent(key);
          await tester.pump();
          expect(outside.hasFocus, isFalse);
          expect(opener.hasFocus, isFalse);
        }

        // Escape dismisses sheet and restores opener focus post-frame.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.text('Sheet Item 1'), findsNothing);
        expect(opener.hasFocus, isTrue);

        // Backspace also dismisses sheet and restores opener focus.
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(find.text('Sheet Item 1'), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
        await tester.pumpAndSettle();
        expect(find.text('Sheet Item 1'), findsNothing);
        expect(opener.hasFocus, isTrue);
      },
    );

    testWidgets(
      'N10 & N12: Desktop Shift+Enter opens poster menu, traps arrows, closes on Escape, and restores exact poster focus',
      (tester) async {
        await _pump(
          tester,
          MediaRow(
            title: 'Row',
            items: _items,
            memory: FocusMemory(),
            onFocused: (_) {},
            onItemTap: (_) {},
          ),
        );

        // Focus poster card 1 via keyboard.
        final cardElement = tester.element(
          find.byKey(const ValueKey<String>('it-1')),
        );
        final cardFocus = Focus.of(
          tester.element(
            find.descendant(
              of: find.byKey(const ValueKey<String>('it-1')),
              matching: find.byType(ScaleTransition),
            ),
          ),
        );
        expect(cardElement, isNotNull);
        cardFocus.requestFocus();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        final focusedBefore = FocusManager.instance.primaryFocus;
        expect(focusedBefore, isNotNull);

        // Shift+Enter opens the poster context menu on Desktop.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();
        _expectFullMenu();

        // Escape dismisses menu and restores focus to the exact poster card.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.text('Details'), findsNothing);
        expect(FocusManager.instance.primaryFocus, same(focusedBefore));
      },
    );

    testWidgets(
      'N12: FocusableCard cancels TV hold timer on blur and never steals focus from non-card controls on dependency change',
      (tester) async {
        final memory = FocusMemory()..remember('s', 'card-1');
        final sidebarNode = FocusNode(debugLabel: 'sidebar-btn');
        final cardNode = FocusNode(debugLabel: 'card-1-node');
        addTearDown(() {
          sidebarNode.dispose();
          cardNode.dispose();
        });
        var menuOpened = false;
        await _pump(
          tester,
          Row(
            children: [
              AppButton.secondary(
                label: 'Sidebar',
                focusNode: sidebarNode,
                onActivate: () {},
              ),
              FocusableCard(
                surfaceId: 's',
                itemId: 'card-1',
                memory: memory,
                focusNode: cardNode,
                width: 120,
                height: 180,
                onSecondaryTap: (_) => menuOpened = true,
                child: const SizedBox.expand(),
              ),
            ],
          ),
          caps: _tvCaps,
          tv: true,
        );

        // Start holding Select on card, then blur before hold threshold -> menu must NOT open.
        cardNode.requestFocus();
        await tester.pump();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
        await tester.pump(const Duration(milliseconds: 100));
        sidebarNode.requestFocus();
        await tester.pump(const Duration(seconds: 2));
        await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
        await tester.pump();
        expect(menuOpened, isFalse);
        expect(sidebarNode.hasFocus, isTrue);

        // Trigger didChangeDependencies while Sidebar holds focus -> card must NOT steal focus!
        await setLogicalSize(tester, const Size(1280, 720));
        await tester.pumpAndSettle();
        expect(sidebarNode.hasFocus, isTrue);
        expect(cardNode.hasFocus, isFalse);
      },
    );

    testWidgets(
      'N18: LineEndStop blocks arrowRight in LTR and arrowLeft in RTL',
      (tester) async {
        for (final direction in [TextDirection.ltr, TextDirection.rtl]) {
          final first = FocusNode(debugLabel: 'first');
          final second = FocusNode(debugLabel: 'second');
          addTearDown(() {
            first.dispose();
            second.dispose();
          });
          await tester.pumpWidget(
            MaterialApp(
              home: Directionality(
                textDirection: direction,
                child: FocusScope(
                  autofocus: true,
                  child: Row(
                    children: [
                      Focus(
                        focusNode: first,
                        child: const SizedBox(width: 80, height: 40),
                      ),
                      LineEndStop(
                        active: true,
                        child: Focus(
                          focusNode: second,
                          child: const SizedBox(width: 80, height: 40),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );

          second.requestFocus();
          await tester.pump();
          final endKey = direction == TextDirection.rtl
              ? LogicalKeyboardKey.arrowLeft
              : LogicalKeyboardKey.arrowRight;
          final backKey = direction == TextDirection.rtl
              ? LogicalKeyboardKey.arrowRight
              : LogicalKeyboardKey.arrowLeft;

          // Forward end key is swallowed by LineEndStop.
          await tester.sendKeyEvent(endKey);
          await tester.pump();
          expect(second.hasFocus, isTrue);

          // Backward key is NOT blocked and traverses to first.
          await tester.sendKeyEvent(backKey);
          await tester.pump();
          expect(first.hasFocus, isTrue);
        }
      },
    );

    testWidgets(
      'N18: FocusableCard.revealSection uses current formFactor contentTop (Desktop vs TV)',
      (tester) async {
        final controller = ScrollController();
        addTearDown(controller.dispose);
        final targetKey = GlobalKey();
        final targetFocus = FocusNode();
        addTearDown(targetFocus.dispose);

        await _pump(
          tester,
          SingleChildScrollView(
            controller: controller,
            child: Column(
              children: [
                const SizedBox(height: 600),
                Builder(
                  key: targetKey,
                  builder: (sectionCtx) => Focus(
                    focusNode: targetFocus,
                    onFocusChange: (focused) {
                      if (focused) FocusableCard.revealSection(sectionCtx);
                    },
                    child: const SizedBox(height: 1200, width: 400),
                  ),
                ),
              ],
            ),
          ),
          size: const Size(1440, 900),
        );

        targetFocus.requestFocus();
        await tester.pumpAndSettle();
        expect(
          controller.offset,
          closeTo(600 - RivuletSpacing.contentTop(FormFactor.desktop), 1.0),
        );
      },
    );
  });
}
