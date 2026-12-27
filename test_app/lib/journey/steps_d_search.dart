// Section D: search.
import 'package:ui/ui.dart' show InputTiming;

import 'journey_core.dart';
import 'steps_b_sidebar.dart';

JourneyStep _s(String id, String title, String action, String expect,
        Future<String?> Function(JourneyContext) run, [double limit = 0]) =>
    JourneyStep(id: id, section: 'D', title: title, action: action,
        expectation: expect, run: run, limitSec: limit);

final _field = k('search-field');

/// The Movies row's last tile; the row builds lazily, so scroll it sideways.
Future<Target?> _seeAll(JourneyContext c) async {
  for (var i = 0; i < 12 && !c.d.exists(k('row-0-see-all')); i++) {
    await c.d.scroll(Dir.right, ticks: 6, over: k('row-0-item-0'));
    await c.pause(150);
  }
  return c.d.exists(k('row-0-see-all')) ? k('row-0-see-all') : null;
}

/// Each step starts from a search page that shows "matrix" results.
Future<void> _ensure(JourneyContext c) async {
  if (c.d.exists(_field) && c.d.exists(k('search-groups'))) return;
  await _open(c);
  await _search(c, 'matrix');
}

final _results = [k('search-groups'), k('search-results'), k('search-no-results')];

Future<void> _open(JourneyContext c) async {
  await c.goHome();
  await openDestination(c, 'search');
  await c.waitFor(_field, timeout: 4, record: false);
}

bool _hasSearchPerf(int from, String mark) => InputTiming.perfLines
    .skip(from)
    .any((line) => line.startsWith('perf search.$mark '));

/// Waits for a remote search started at [from] to settle, ignoring instant local
/// prefix previews (`perf search.local`) that do not yet reflect remote results.
Future<void> _waitSearchSettled(
  JourneyContext c,
  int from,
  Stopwatch sw,
  double timeout, {
  required String before,
  required String Function() shown,
}) async {
  final deadlineMs = (timeout * 1000).round();
  var sawActivity = false;
  var idlePolls = 0;
  while (sw.elapsedMilliseconds < deadlineMs) {
    if (_hasSearchPerf(from, 'results') || c.d.exists(k('search-error'))) {
      // Let notifyListeners() rebuild the widget tree after flowMark('results').
      await c.pause(100);
      break;
    }
    if (_hasSearchPerf(from, 'local') || c.d.exists(k('search-loading'))) {
      sawActivity = true;
    } else if (!sawActivity && (shown() != before || ++idlePolls >= 40)) {
      break;
    }
    await c.pause(100);
  }
  if (!c.d.exists(k('search-error'))) {
    final remaining = (timeout - sw.elapsedMilliseconds / 1000)
        .clamp(0.1, timeout);
    await c.waitAny(_results, timeout: remaining, record: false);
  }
  while (c.d.exists(k('search-loading')) &&
      sw.elapsedMilliseconds < deadlineMs) {
    await c.pause(100);
  }
}

Future<double> _search(JourneyContext c, String q, {double timeout = 12}) async {
  final sw = Stopwatch()..start();
  final from = InputTiming.perfLines.length;
  String shown() => '${c.d.keysWithPrefix('grid-').join(',')}|${c.d.exists(k('search-no-results'))}|${c.d.exists(k('search-groups'))}';
  final before = shown();
  await c.d.typeInto(_field, q);
  await _waitSearchSettled(
    c,
    from,
    sw,
    timeout,
    before: before,
    shown: shown,
  );
  return sw.elapsedMilliseconds / 1000;
}

StepList stepsD() => [
  _s('D1', 'Search "matrix"', 'type matrix', 'Movies and TV shows rows within 3 s', (c) async {
    await _open(c);
    final s = await _search(c, 'matrix');
    c.measured = s;
    c.must(k('search-group-movie'), 'Movies row');
    final tv = c.d.exists(k('search-group-tv'));
    return 'results in ${s.toStringAsFixed(2)}s; TV row ${tv ? 'present' : 'absent'}';
  }, 3),
  _s('D2', 'Kind chips', 'Movies chip, again, TV chip', 'filters then back to two rows', (c) async {
    await _ensure(c);
    final kinds = c.d.keysWithPrefix('title-kind-');
    if (kinds.length < 2) throw StepFail('kind chips missing (have ${kinds.join(',')})');
    final movie = k(kinds.first), tv = k(kinds[1]);
    await c.d.activate(movie);
    await c.pause(800);
    c.check(!c.d.exists(k('search-groups')), 'Movies chip did not leave the grouped view');
    await c.d.activate(movie);
    await c.pause(800);
    c.check(c.d.exists(k('search-groups')), 'second click did not restore two rows');
    {
      await c.d.activate(tv);
      await c.pause(800);
      c.check(!c.d.exists(k('search-groups')), 'TV chip did not filter');
      await c.d.activate(tv);
      await c.pause(600);
    }
    return 'ok';
  }),
  _s('D3', '"See all" on Movies', 'tap See all, then back', 'full grid then back', (c) async {
    await _ensure(c);
    var sa = await _seeAll(c);
    // Narrow screens put "See all" in the row header as a text link.
    if (sa == null && c.d.kind != 'desktop' && c.d.exists(t('See all'))) sa = t('See all');
    if (sa == null) throw StepFail('no See all');
    await c.d.activate(sa);
    await c.waitFor(k('media-grid'), timeout: 6);
    await c.d.back();
    await c.pause(600);
    return 'grid items ${c.d.keysWithPrefix('grid-item-').length} before back';
  }),
  _s('D4', 'Clear field and recent searches', 'clear the field, look at recents',
      'field empty, "matrix" in recents', (c) async {
    await _ensure(c);
    final clear = Target.label('^clear');
    if (c.d.exists(clear)) {
      await c.d.activate(clear);
    } else {
      await c.d.typeInto(_field, '');
    }
    await c.pause(600);
    final recents = c.d.keysWithPrefix('recent-');
    c.check(recents.contains('recent-matrix'), 'recent "matrix" missing (have ${recents.join(',')})');
    return 'clear via ${c.d.exists(clear) ? 'clear button' : 'text reset (no button label found)'}; recents ${recents.length}';
  }),
  _s('D5', 'Nonsense query', 'type zzqqxxw123', 'clear no-results message', (c) async {
    if (!c.d.exists(_field)) await _ensure(c);
    final s = await _search(c, 'zzqqxxw123');
    c.measured = s;
    // With a kind chip selected the empty result is the grid's own empty state.
    final sw = Stopwatch()..start();
    while (sw.elapsedMilliseconds < 10000 &&
        !c.d.exists(k('search-no-results')) &&
        !c.d.exists(k('title-grid-empty'))) {
      await c.pause(200); // slow devices: the previous results can still be on screen
    }
    c.check(c.d.exists(k('search-no-results')) || c.d.exists(k('title-grid-empty')), 'missing no-results message');
    return 'no-results after ${s.toStringAsFixed(2)}s';
  }, 3),
  _s('D6', 'Farsi query', 'type ماتریکس', 'results or a clear no-results', (c) async {
    if (!c.d.exists(_field)) await _ensure(c);
    final s = await _search(c, 'ماتریکس');
    c.measured = s;
    return c.d.exists(k('search-no-results')) ? 'no-results message' : 'results shown';
  }, 3),
  _s('D7', 'Fast typing ends on the final text', 'type 1 letter then 10 more quickly',
      'results match the final text; nothing stale flashes in', (c) async {
    if (!c.d.exists(_field)) await _ensure(c);
    await c.d.typeInto(_field, '');
    await c.pause(500);
    const q = 'avengers dd';
    final from = InputTiming.perfLines.length;
    String shown() => '${c.d.keysWithPrefix('grid-').join(',')}|${c.d.exists(k('search-no-results'))}|${c.d.exists(k('search-groups'))}';
    final before = shown();
    for (var i = 1; i <= q.length; i++) {
      await c.d.typeInto(_field, q.substring(0, i));
      await c.pause(i == 1 ? 600 : 40);
    }
    await c.pause(900); // wait past the typing debounce for the final key
    final sw = Stopwatch()..start();
    await _waitSearchSettled(
      c,
      from,
      sw,
      12,
      before: before,
      shown: shown,
    );
    final a = c.d.keysWithPrefix('grid-').join(',');
    await c.pause(2500);
    final b = c.d.keysWithPrefix('grid-').join(',');
    c.check(a == b, 'results changed after settling (stale result arrived late)');
    return 'stable for 2.5 s after the last key';
  }),
  _s('D8', '200-character query', 'type 200 characters', 'no crash', (c) async {
    if (!c.d.exists(_field)) await _ensure(c);
    final s = await _search(c, 'x' * 200);
    c.must(_field, 'search field after long query');
    return 'handled in ${s.toStringAsFixed(2)}s';
  }),
];
