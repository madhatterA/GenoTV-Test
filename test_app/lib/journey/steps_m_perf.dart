// Section M: speed baseline (SPEED_PLAN P0). Walks each flow once and writes the app's `perf <flow>.<mark> <ms>`
// lines (InputTiming) into the results file, as metrics `perf <flow>.<mark>` in ms. Cold or warm start is whatever
// the run starts from (app data cleared or not): note it in evidence/speed/p0/baseline.md.
import 'package:ui/ui.dart' show InputTiming;

import 'element_driver.dart' show TouchDriver;
import 'journey_core.dart';
import 'steps_b_sidebar.dart';
import 'steps_f_play.dart';

JourneyStep _s(String id, String title, String action, String expect,
        Future<String?> Function(JourneyContext) run, [double limit = 0]) =>
    JourneyStep(id: id, section: 'M', title: title, action: action,
        expectation: expect, run: run, limitSec: limit);

/// Where the lines of the flow being walked start in [InputTiming.perfLines] (older ones belong to earlier steps).
int _from = 0;

/// Marks that the lines of the next walk start now.
void _watch(JourneyContext c, String flow) => _from = InputTiming.perfLines.length;

/// Moves the collected lines of [flow] into the metrics; the step detail lists them. Fails when none came.
String _report(JourneyContext c, String flow) {
  final mine = InputTiming.perfLines.skip(_from).where((l) => l.startsWith('perf $flow.')).toList();
  c.check(mine.isNotEmpty, 'the app logged no perf line for "$flow"');
  final out = <String>[];
  for (final line in mine) {
    final parts = line.split(' '); // perf <flow>.<mark> <ms>
    c.metrics['perf ${parts[1]}'] = '${parts[2]} ms';
    out.add('${parts[1]} ${parts[2]} ms');
  }
  return out.join(', ');
}

StepList stepsM() => [
  _s('M1', 'Start: first frame, Home rows, hero picture', 'wait for Home after the app started',
      'start.first_frame, start.home_rows and start.hero logged', (c) async {
    _from = 0; // the start lines were logged long before this step
    await c.goHome();
    await c.waitFor(k('row-0-item-0'), timeout: 30, record: false);
    await c.pause(2500); // the hero picture paints after its bytes arrive
    return _report(c, 'start');
  }, 40),
  _s('M2', 'Title: open a movie from Home', 'tap the first poster of Trending Movies',
      'title.complete and title.pushed logged', (c) async {
    await c.goHome();
    _watch(c, 'title');
    await c.openHomeTitle();
    await c.pause(500);
    return _report(c, 'title');
  }, 15),
  _s('M3', 'Series: open a show from Home', 'tap the first poster of Trending Shows',
      'series.episodes and series.pushed logged', (c) async {
    await c.goHome();
    final card = await c.titleIn('Trending Shows');
    _watch(c, 'series');
    await c.d.activate(card);
    await c.waitFor(k('series-detail-page'), timeout: 30, record: false);
    await c.pause(500);
    return _report(c, 'series');
  }, 35),
  _s('M4', 'Sources: Play press to the sheet and first list', 'search Oak Street, open, Play',
      'sources.sheet and sources.first_list logged', (c) async {
    await openOakStreet(c);
    await c.waitFor(k('detail-play-action'), timeout: 10, record: false);
    _watch(c, 'sources');
    await c.d.activate(k('detail-play-action'));
    await c.waitAny([k('stream-row-0'), k('play-source-failed')], timeout: 30, record: false);
    await c.pause(500);
    return _report(c, 'sources');
  }, 35),
  _s('M6', 'Search: last key to results', 'type "matrix" in Search', 'search.results logged', (c) async {
    await c.goHome();
    await openDestination(c, 'search');
    await c.waitFor(k('search-field'), timeout: 6, record: false);
    _watch(c, 'search');
    await c.d.typeInto(k('search-field'), 'matrix');
    bool hasRemoteResults() => InputTiming.perfLines
        .skip(_from)
        .any((line) => line.startsWith('perf search.results '));
    final wait = Stopwatch()..start();
    while (!hasRemoteResults() && wait.elapsedMilliseconds < 15000) {
      await c.pause(100);
    }
    await c.waitAny([k('search-groups'), k('search-results'), k('search-no-results')], timeout: 5, record: false);
    c.check(hasRemoteResults(), 'search did not log perf search.results');
    return _report(c, 'search');
  }, 20),
  _s('M7', 'Grid: category press to first page and next page', 'first genre tile, scroll to the bottom',
      'grid.first_page and grid.next_page logged', (c) async {
    await c.goHome();
    await openDestination(c, 'genres');
    for (var i = 0; i < 100 && c.d.keysWithPrefix('genre-tile-').isEmpty; i++) {
      await c.pause(100);
    }
    final tiles = c.d.keysWithPrefix('genre-tile-');
    if (tiles.isEmpty) throw StepFail('genres shows no genre tiles');
    _watch(c, 'grid');
    await c.d.activate(k(tiles.first));
    try {
      final grid = k('media-grid');
      await c.waitFor(grid, timeout: 15, record: false);
      final driver = c.rawDriver;
      final touch = driver is TouchDriver ? driver : null;
      bool nextPage() => InputTiming.perfLines.skip(_from)
          .any((line) => line.startsWith('perf grid.next_page '));
      for (var i = 0; i < (touch == null ? 6 : 24) && !nextPage(); i++) {
        if (touch != null && (touch.scrollAtEdge(grid, Dir.down) ||
            c.d.exists(k('media-grid-loading-more')))) break;
        await c.d.scroll(Dir.down, ticks: touch == null ? 8 : 2,
            over: touch == null ? null : grid);
        await c.pause(300);
      }
      final wait = Stopwatch()..start();
      while (!nextPage() && wait.elapsedMilliseconds < 12000) {
        await c.pause(200);
      }
      c.check(nextPage(), 'genre grid did not log a next page');
      return _report(c, 'grid');
    } finally {
      await c.d.back();
    }
  }, 40),
  _s('M8', 'Posters: slowest 5% and count', 'every picture the walk above requested',
      'poster.slowest5pct logged', (c) async {
    final line = InputTiming.logPosterSummary();
    if (line == null) throw StepNotRun('no picture was downloaded in this run (all from the disk copy)');
    final parts = line.split(' '); // perf poster.slowest5pct <ms,ms> count=<n> bytes=<b>
    c.metrics['perf poster.slowest5pct'] = '${parts[2]} ms (${parts[3]})';
    c.metrics['perf poster.bytes'] = parts[4].substring('bytes='.length);
    return '${parts[2]} ms, ${parts[3]}, ${parts[4]}';
  }),
];
