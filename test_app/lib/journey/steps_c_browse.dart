// Section C: browse pages (Movies, TV Shows, Genres, Liked).
import 'dart:ui' show Locale;

import 'package:ui/ui.dart' show InputTiming, lookupAppStrings;

import 'element_driver.dart' show TouchDriver;
import 'journey_core.dart';
import 'steps_b_sidebar.dart';

JourneyStep _s(
  String id,
  String title,
  String action,
  String expect,
  Future<String?> Function(JourneyContext) run, [
  double limit = 0,
]) => JourneyStep(
  id: id,
  section: 'C',
  title: title,
  action: action,
  expectation: expect,
  run: run,
  limitSec: limit,
);

const _pages = ['movies', 'tv', 'genres', 'liked'];

Future<void> _settleGrid(JourneyContext c, {double timeout = 16}) async {
  await c.pause(150);
  final sw = Stopwatch()..start();
  while ((c.d.exists(k('media-grid-skeleton')) ||
          c.d.exists(k('provider-loading'))) &&
      sw.elapsedMilliseconds < timeout * 1000) {
    await c.pause(100);
  }
  if (sw.elapsedMilliseconds >= timeout * 1000) {
    throw StepFail(
      'backend response did not settle the grid within ${timeout}s '
      '(network failure or retry may be in progress)',
    );
  }
}

/// After a genre tile is tapped: the list loads from the network, as C5 waits for it, then at least one
/// title shows when the grid is shown.
Future<void> _settleGenreGrid(JourneyContext c) async {
  await c.waitAny(
    [k('media-grid'), k('title-grid-empty')],
    timeout: 10,
    record: false,
  );
  await _settleGrid(c);
  for (
    var i = 0;
    i < 100 &&
        c.d.exists(k('media-grid')) &&
        c.d.keysWithPrefix('grid-item-').isEmpty;
    i++
  ) {
    await c.pause(100);
  }
}

/// Liked needs one title for its scroll and poster steps: like Home's first poster (the run puts the
/// user's likes back at the end). Home must be on screen.
Future<void> _likeForLiked(JourneyContext c, String p) async {
  if (p == 'liked' && (await c.app.favouritesRepository.all()).isEmpty) {
    final card = c.d
        .keysWithPrefix('title-card-')
        .where((id) => id != 'title-card-name')
        .firstOrNull;
    if (card != null)
      await c.app.favouritesRepository.setFavourite(
        card.substring('title-card-'.length),
        true,
      );
  }
}

/// C2/C3/C4 open their page themselves when it is not on screen (a rerun may skip C1), as C1 does.
Future<void> _ensurePage(JourneyContext c, String p) async {
  if (!destinationMarkers[p]!.any(c.d.exists)) {
    await c.goHome();
    await _likeForLiked(c, p);
    await openDestination(c, p);
    await c.waitAny(destinationMarkers[p]!, timeout: 8, record: false);
    if (p != 'genres') await _settleGrid(c);
  }
  if (p == 'genres') {
    for (var i = 0; i < 100 && c.d.keysWithPrefix('genre-tile-').isEmpty; i++) {
      await c.pause(100); // the genre list loads from the network
    }
  }
}

StepList stepsC() => [
  for (final p in _pages) ...[
    _s(
      'C1-$p',
      'Page load: $p',
      'open $p from the menu',
      'content within 2 s',
      (c) async {
        await c.goHome();
        await _likeForLiked(c, p);
        final sw = Stopwatch()..start();
        await openDestination(c, p);
        await c.waitAny(destinationMarkers[p]!, timeout: 8, record: false);
        if (p == 'genres') {
          for (
            var i = 0;
            i < 100 &&
                c.d.keysWithPrefix('genre-tile-').isEmpty &&
                !c.d.exists(k('title-page-retry'));
            i++
          ) {
            await c.pause(100);
          }
        } else {
          await _settleGrid(c);
        }
        c.measured = sw.elapsedMilliseconds / 1000;
        c.check(
          !c.d.exists(k('title-page-retry')),
          'page shows an error with Retry',
        );
        final count = p == 'genres'
            ? c.d.keysWithPrefix('genre-tile-').length
            : c.d.keysWithPrefix('grid-item-').length;
        return 'items $count';
      },
      2,
    ),
    _s(
      'C2-$p',
      'Every filter chip: $p',
      'tap each chip, time until grid settles',
      'grid changes, no error, within 2 s each',
      (c) async {
        await _ensurePage(c, p);
        final chips = c.d.keysWithPrefix('filter-chip-');
        if (chips.isEmpty) throw StepNotRun('$p has no filter chips');
        final slow = <String>[];
        final bad = <String>[];
        var worst = 0.0;
        for (var i = 0; i < chips.length; i++) {
          final key = 'filter-chip-$i';
          if (!c.d.exists(k(key))) continue;
          final label = c.d.textsWithin(k(key)).firstOrNull ?? '';
          final sw = Stopwatch()..start();
          await c.d.activate(k(key));
          // A chip may open a dialog (year, sort): pick another entry, or back out.
          await c.pause(250);
          final dialog =
              c.d.keysWithPrefix('choice-option-').isNotEmpty ||
              c.d.keysWithPrefix('year-').isNotEmpty;
          final picked = c.d.keysWithPrefix('choice-option-').length > 1;
          if (dialog) {
            if (picked) {
              await c.d.activate(k(c.d.keysWithPrefix('choice-option-')[1]));
            } else {
              await c.d.back();
            }
            await c.pause(250);
          }
          try {
            await _settleGrid(c);
          } on StepFail catch (e) {
            bad.add('chip $i: ${e.message}');
          }
          final s = sw.elapsedMilliseconds / 1000;
          if (s > worst) worst = s;
          if (s > 2) slow.add('chip $i ${s.toStringAsFixed(1)}s');
          if (c.d.exists(k('title-page-retry')))
            bad.add('chip $i: error + Retry');
          // Put the chip back to its original state: one filter active at a time.
          if (!dialog) {
            await c.d.activate(k(key));
            await _settleGrid(c);
          } else if (picked) {
            await c.d.activate(k(key));
            await c.pause(250);
            String? original;
            for (final o in c.d.keysWithPrefix('choice-option-')) {
              final t = c.d.textsWithin(k(o)).firstOrNull ?? '';
              if (t == label || (t.isNotEmpty && label.contains(t)))
                original = o;
            }
            if (original == null) {
              bad.add('chip $i: original entry "$label" not in its dialog');
              await c.d.back();
            } else {
              await c.d.activate(k(original));
            }
            await c.pause(250);
            await _settleGrid(c);
          }
        }
        final clear = lookupAppStrings(const Locale('en')).common_clear;
        c.check(
          !c.d.visibleTexts().contains(clear),
          'a filter is still active after the chips',
        );
        c.measured = worst;
        if (bad.isNotEmpty) throw StepFail(bad.join('; '));
        return '${chips.length} chips, worst ${worst.toStringAsFixed(2)}s'
            '${slow.isEmpty ? '' : ' slow: ${slow.join(', ')}'}';
      },
      2,
    ),
    _s(
      'C3-$p',
      'Endless scroll: $p',
      'scroll to the bottom of the grid',
      'more titles load or a clear end; no endless spinner',
      (c) async {
        await _ensurePage(c, p);
        // Genres shows genre tiles, not titles: scroll the first genre's grid.
        if (p == 'genres') {
          final tiles = c.d.keysWithPrefix('genre-tile-');
          if (tiles.isEmpty) throw StepFail('genres shows no genre tiles');
          await c.d.activate(k(tiles.first));
          await _settleGenreGrid(c);
        }
        try {
          return await _endlessScroll(c, p);
        } finally {
          if (p == 'genres') {
            await c.d.back();
            await c.pause(500);
          }
        }
      },
    ),
    _s(
      'C4-$p',
      'Poster "..." menu and right-click: $p',
      'hover a poster, open "...", Esc; right-click the poster (TV: long-press Select, phone: long-press)',
      'menu with Play / Details / Like',
      (c) async {
        await _ensurePage(c, p);
        // Genres shows genre tiles: open the first genre's grid, as C3 does.
        if (p != 'genres') return _posterMenus(c, p);
        final tiles = c.d.keysWithPrefix('genre-tile-');
        if (tiles.isEmpty) throw StepFail('genres shows no genre tiles');
        await c.d.activate(k(tiles.first));
        await _settleGenreGrid(c);
        try {
          return await _posterMenus(c, p);
        } finally {
          await c.d.back();
          await c.pause(500);
        }
      },
    ),
  ],
  _s(
    'C5',
    'Genres: open 3 genres',
    'tap three genre tiles',
    'each opens a list of that genre',
    (c) async {
      await c.goHome();
      await openDestination(c, 'genres');
      await c.waitAny(destinationMarkers['genres']!, timeout: 8);
      for (
        var i = 0;
        i < 100 && c.d.keysWithPrefix('genre-tile-').length < 3;
        i++
      ) {
        await c.pause(100); // the genre list loads from the network
      }
      final tiles = c.d.keysWithPrefix('genre-tile-');
      c.check(
        tiles.length >= 3,
        'fewer than 3 genre tiles (${tiles.length}); keys ${c.d.keysWithPrefix('genres-')}; grid ${c.d.sizeOf(k('genres-grid-movie'))} ${c.d.sizeOf(k('genres-grid-tv'))}; genre- keys ${c.d.keysWithPrefix('genre-')}; texts ${c.d.visibleTexts().take(12)}',
      );
      final big = <String>[];
      for (final t in tiles.take(3)) {
        final size = c.d.sizeOf(k(t));
        if (size != null && size.height > 260)
          big.add('$t ${size.height.round()}px high');
        await c.d.activate(k(t));
        await c.waitAny(
          [k('media-grid'), k('title-grid-empty')],
          timeout: 10,
          record: false,
        );
        await _settleGrid(c);
        await c.d.back();
        await c.pause(500);
        if (!c.d.exists(k(t))) {
          await c.goHome();
          await openDestination(c, 'genres');
          await c.pause(600);
        }
      }
      c.check(big.isEmpty, 'oversized genre buttons: ${big.join(', ')}');
      return 'opened ${tiles.take(3).join(', ')}';
    },
  ),
  _s(
    'C6',
    'Liked page when empty',
    'open Liked',
    'friendly empty message (or the liked list)',
    (c) async {
      await c.goHome();
      await openDestination(c, 'liked');
      await c.waitAny([
        k('title-grid-empty'),
        k('media-grid'),
        k('home-empty'),
      ], timeout: 6);
      if (c.d.exists(k('title-grid-empty'))) return 'empty message shown';
      return 'not empty here (has liked titles); empty state not exercised';
    },
  ),
];

/// Scrolls the title grid on screen to its bottom: more titles or a clear end.
Future<String> _endlessScroll(JourneyContext c, String p) async {
  final first = c.d.keysWithPrefix('grid-item-').length;
  if (p == 'liked' && first == 0)
    throw StepNotRun(
      'liked is empty: nothing liked yet at this point of the run',
    );
  c.check(first > 0, 'grid empty before scrolling');
  var maxSeen = first;
  c.frames.start('C3 $p grid scroll');
  final driver = c.rawDriver;
  final touch = driver is TouchDriver ? driver : null;
  final grid = k('media-grid');
  final lastPerfLine = InputTiming.perfLines.lastOrNull;
  bool nextPage() {
    final lines = InputTiming.perfLines;
    return lines
        .skip(lines.lastIndexOf(lastPerfLine ?? '') + 1)
        .any((line) => line.startsWith('perf grid.next_page '));
  }

  // Phone swipes stop once this grid paginates, starts loading, or reaches its end.
  for (var i = 0; i < (touch == null ? 6 : 24); i++) {
    if (touch != null &&
        (nextPage() ||
            c.d.exists(k('media-grid-loading-more')) ||
            touch.scrollAtEdge(grid, Dir.down)))
      break;
    await c.d.scroll(
      Dir.down,
      ticks: touch == null ? 8 : 2,
      over: touch == null ? null : grid,
    );
    await c.pause(300);
    final n = c.d.keysWithPrefix('grid-item-').length;
    if (n > maxSeen) maxSeen = n;
  }
  final fr = c.frames.stop();
  await c.pause(2500);
  // A page fetch on a slow link may take longer; an endless spinner outlasts 12 s.
  for (var i = 0; i < 95 && c.d.exists(k('media-grid-loading-more')); i++) {
    await c.pause(100);
  }
  final stuck = c.d.exists(k('media-grid-loading-more'));
  c.check(!stuck, 'loading-more spinner still shown 12 s after the bottom');
  return 'items onstage $first -> $maxSeen; ${fr.frames} frames, ${fr.over} over 16.7 ms';
}

/// The poster's "..." menu (mouse only) and its context menu both offer Play and Details.
Future<String> _posterMenus(JourneyContext c, String p) async {
  const prefix = 'grid-item-';
  if (c.d.keysWithPrefix(prefix).isEmpty) {
    throw StepNotRun('$p is empty: no poster to open a menu on');
  }
  final strings = lookupAppStrings(const Locale('en'));
  final menu = Target.label('^${RegExp.escape(strings.menu_mediaOptions)}\$');
  final more = k('card-more');

  Target? visiblePoster() {
    final view = c.d.viewport;
    Target? firstReachable;
    for (final id in c.d.keysWithPrefix(prefix)) {
      final poster = k(id);
      if (!c.d.reachable(poster)) continue;
      firstReachable ??= poster;
      final r = c.d.rectOf(poster);
      if (r != null &&
          r.top > 180 &&
          r.bottom < view.height - 20 &&
          r.left >= 0 &&
          r.right <= view.width) {
        return poster;
      }
    }
    return firstReachable;
  }

  Future<void> checkAndCloseMenu(String interaction) async {
    final labels = c.d.textsWithin(menu);
    c.check(
      labels.contains(strings.common_play) &&
          labels.contains(strings.common_details) &&
          (labels.contains(strings.detail_like) ||
              labels.contains(strings.detail_unlike)),
      '$interaction menu lacks Play/Details/Like ($labels)',
    );
    await c.d.back();
    await c.waitGone(menu, timeout: 3);
    await c.pause(300);
    c.measured = null;
  }

  if (c.d.kind == 'desktop') {
    var opened = false;
    for (var attempt = 0; attempt < 3 && !opened; attempt++) {
      // Pointer mode and scroll settling can rebuild the sliver's visible cards.
      await c.d.hover(k('media-grid'));
      await c.pause(300);
      final poster = visiblePoster();
      if (poster == null) continue;
      await c.d.hover(poster);
      for (var i = 0; i < 20 && !c.d.reachable(more); i++) {
        if (!c.d.reachable(poster)) break;
        await c.pause(100);
      }
      if (!c.d.reachable(poster) || !c.d.reachable(more)) continue;
      await c.d.activate(more);
      try {
        await c.waitFor(menu, timeout: 2, record: false);
      } on StepFail {
        continue;
      }
      await checkAndCloseMenu('"..." button');
      opened = true;
    }
    c.check(opened, 'no reachable "..." button opened a poster menu in $p');
  }

  // Dismissing the menu can restore focus and scroll to a different row.
  final poster = visiblePoster();
  if (poster == null) throw StepFail('no reachable poster in $p');
  await c.d.contextMenu(poster);
  await c.waitFor(menu, timeout: 2, record: false);
  await checkAndCloseMenu('right-click or long-press');
  return c.d.kind == 'desktop'
      ? 'both menus show Play + Details + Like/Unlike'
      : 'poster menu shows Play + Details + Like/Unlike';
}
