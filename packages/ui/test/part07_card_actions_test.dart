import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:contracts/fakes.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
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
      for (final text in tester.widgetList<Text>(
        find.descendant(of: titles, matching: find.byType(Text)),
      )) {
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
}
