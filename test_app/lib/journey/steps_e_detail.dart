// Section E: title detail pages (one movie, one TV show).
import 'element_driver.dart' show ElementDriver;
import 'journey_core.dart';
import 'steps_b_sidebar.dart';

JourneyStep _s(String id, String title, String action, String expect,
        Future<String?> Function(JourneyContext) run, [double limit = 0]) =>
    JourneyStep(id: id, section: 'E', title: title, action: action,
        expectation: expect, run: run, limitSec: limit);

Future<int> _likedCount(JourneyContext c) async => (await c.app.favouritesRepository.all()).length;

/// Waits until `detail-section-cast` has finished loading and rendered a valid
/// `cast-member-<id>` card (scrolling down if the shelf starts below the fold).
Future<String> waitForCastMember(
  JourneyContext c, {
  double timeout = 12,
}) async {
  final numericCast = RegExp(r'^cast-member-\d+$');
  final anyCast = RegExp(r'^cast-member-.+$');
  String? pick() {
    if (!c.d.exists(k('detail-section-cast'))) return null;
    final keys = c.d.keysWithPrefix('cast-member-');
    for (final key in keys) {
      if (numericCast.hasMatch(key)) return key;
    }
    for (final key in keys) {
      if (anyCast.hasMatch(key)) return key;
    }
    return null;
  }

  final sw = Stopwatch()..start();
  var scrolls = 0;
  while (sw.elapsedMilliseconds < timeout * 1000) {
    final hit = pick();
    if (hit != null) {
      await c.d.ensureVisible(k(hit));
      return hit;
    }
    if (!c.d.exists(k('detail-section-cast')) &&
        scrolls < 4 &&
        sw.elapsedMilliseconds >= (scrolls + 1) * 1500) {
      scrolls++;
      await c.d.scroll(Dir.down, ticks: 6);
    }
    await c.pause(200);
  }
  if (!c.d.exists(k('detail-section-cast'))) {
    throw StepFail('no detail-section-cast rendered within ${timeout}s');
  }
  throw StepFail('no cast members listed');
}

StepList stepsE() => [
  _s('E1', 'Open a movie from Home', 'tap the first poster of Trending Movies',
      'title, poster, overview, buttons within 2 s', (c) async {
    await c.goHome();
    await c.waitFor(k('row-0-item-0'), timeout: 15, record: false);
    final sw = Stopwatch()..start();
    await c.d.activate(await c.firstTitle());
    await c.waitFor(k('detail-page'), timeout: 10, record: false);
    for (final key in ['detail-hero-title', 'detail-poster', 'detail-play-action']) {
      await c.waitFor(k(key), timeout: 6, record: false);
    }
    c.measured = sw.elapsedMilliseconds / 1000;
    c.shared['movieTitle'] = c.d.visibleTexts().isEmpty ? '' : c.d.visibleTexts().first;
    return 'detail ready in ${c.measured!.toStringAsFixed(2)}s';
  }, 2),
  _s('E2', 'Movie detail contents', 'inspect sections and button sizes',
      'overview, cast, related, equal button heights', (c) async {
    if (!c.d.exists(k('detail-page'))) await c.openHomeTitle();
    await c.pause(2500);
    final problems = <String>[];
    for (final key in ['detail-hero-title', 'detail-hero-facts', 'detail-hero-summary', 'detail-play-action', 'detail-like']) {
      if (!c.d.exists(k(key))) problems.add('missing $key');
    }
    final heights = <String, double>{};
    for (final key in ['detail-play-action', 'detail-trailer', 'detail-like']) {
      final s = c.d.sizeOf(k(key));
      if (s != null) heights[key] = s.height;
    }
    if (heights.values.toSet().length > 1 &&
        (heights.values.reduce((a, b) => a > b ? a : b) - heights.values.reduce((a, b) => a < b ? a : b)) > 2) {
      problems.add('button heights differ: $heights');
    }
    var cast = c.d.exists(k('detail-section-cast'));
    for (var i = 0; i < 4 && !cast; i++) {
      await c.d.scroll(Dir.down, ticks: 8);
      await c.pause(600);
      cast = cast || c.d.exists(k('detail-section-cast'));
    }
    if (!cast) problems.add('no cast section');
    if (problems.isNotEmpty) throw StepFail(problems.join('; '));
    return 'button heights $heights';
  }),
  notRun('E2b', 'E', 'Movie detail: "More like this" shelf',
      'the app never gives the detail page related titles (no recommendations source is wired: '
      'MovieDetailPresentation.related is always empty); a missing feature for the owner to decide'),
  _s('E3', 'Like, Undo, Like, Liked page, Unlike',
      'tap Like, Undo in the toast, Like again, check Liked, unlike',
      'toast with Undo; liked list follows', (c) async {
    if (!c.d.exists(k('detail-like'))) await c.openHomeTitle();
    // Start un-liked: a title left liked by an earlier step would make the Like tap an unlike.
    final scroll = c.d.keysWithPrefix('detail-scroll-');
    if (scroll.isNotEmpty && (await c.app.favouritesRepository.all()).contains(scroll.first.substring('detail-scroll-'.length))) {
      await c.d.activate(k('detail-like'));
      await c.pause(600);
    }
    final base = await _likedCount(c);
    await c.d.activate(k('detail-like'));
    if (c.d.kind == 'tv') {
      // The toast's Undo is touch/pointer only by design (never focusable).
      await c.pause(600);
      c.check(await _likedCount(c) == base + 1, 'like did not store the title');
    } else {
      await c.waitFor(k('toast-action'), timeout: 3, record: false);
      c.check(await _likedCount(c) == base + 1, 'like did not store the title');
      // Wait for the 200 ms slide-in animation to settle before clicking.
      await c.pause(300);
      await c.d.activate(k('toast-action'));
      await c.pause(500);
      c.check(await _likedCount(c) == base, 'Undo did not remove the like');
      await c.d.activate(k('detail-like'));
      await c.pause(600);
      c.check(await _likedCount(c) == base + 1, 'second like not stored');
    }
    await c.d.back();
    await c.pause(500);
    await openDestination(c, 'liked');
    await c.waitFor(k('media-grid'), timeout: 6, record: false);
    await c.pause(500);
    c.check(c.d.keysWithPrefix('grid-item-').isNotEmpty, 'Liked page does not list the title');
    await c.d.activate(k('grid-item-0'));
    await c.waitFor(k('detail-like'), timeout: 8, record: false);
    final raw = c.rawDriver;
    final settle = Stopwatch()..start();
    while (settle.elapsedMilliseconds < 8000) {
      final ready = c.d.reachable(k('detail-like')) &&
          (raw is! ElementDriver || raw.isDetailSettled());
      if (ready) break;
      await c.pause(100);
    }
    await c.pause(150);
    await c.d.activate(k('detail-like'));
    await c.pause(600);
    c.check(await _likedCount(c) == base, 'unlike from detail did not update storage');
    return 'liked count $base -> ${base + 1} -> $base';
  }),
  _s('E4', 'Trailer', 'tap Trailer', 'trailer plays or a clear error', (c) async {
    if (!c.d.exists(k('detail-trailer'))) {
      await c.openHomeTitle();
    }
    if (!c.d.exists(k('detail-trailer'))) throw StepNotRun('this title has no Trailer button');
    await c.d.activate(k('detail-trailer'));
    await c.pause(3000);
    final r = c.d.exists(k('composed-player-screen')) ? 'player opened' : 'dialog/overlay: ${c.d.visibleTexts().take(4).join(' / ')}';
    await c.d.back();
    await c.pause(500);
    return r;
  }),
  _s('E5', 'Cast person page', 'tap the first cast member',
      'person page with photo and credits', (c) async {
    await c.openHomeTitle();
    final castKey = await waitForCastMember(c);
    await c.d.activate(k(castKey));
    await c.waitFor(k('person-detail-page'), timeout: 8);
    final p = c.d.exists(k('person-portrait'));
    await c.d.back();
    await c.pause(600);
    c.check(p, 'person page has no portrait');
    return 'person page opened';
  }, 2),
  _s('E6', 'TV show: seasons and episodes', 'open a show, each season, an episode',
      'seasons list episodes; episode opens play flow', (c) async {
    final epPattern = RegExp(r'^episode-\d+$');
    final lines = <String>[];
    String? nonEmptySeason;
    var foundSeasons = false;
    var matchedIdx = -1;

    await c.goHome();
    await c.waitFor(k('row-0-item-0'), timeout: 15, record: false);

    for (var idx = 0; idx < 6; idx++) {
      if (idx > 0 && !c.d.exists(k('home-screen'))) {
        await c.goHome();
      }
      final card = await c.titleIn('Trending Shows', index: idx);
      if (!c.d.exists(card)) break;
      await c.d.activate(card);
      await c.waitAny([k('detail-page'), k('series-detail-page')], timeout: 10, record: false);
      await c.pause(500);
      await c.waitFor(k('series-detail-page'), timeout: 5, record: false);
      await c.pause(2500);

      final seasons = c.d.keysWithPrefix('season-chip-');
      if (seasons.isEmpty) {
        await c.d.back();
        await c.pause(500);
        continue;
      }
      foundSeasons = true;
      lines.clear();
      nonEmptySeason = null;
      for (final s in seasons) {
        await c.d.activate(k(s));
        await c.pause(1200);
        final count = c.d.keysWithPrefix('episode-').where((e) => epPattern.hasMatch(e)).length;
        lines.add('$s: $count episodes');
        if (count > 0) nonEmptySeason = s;
      }
      if (nonEmptySeason != null) {
        matchedIdx = idx;
        break;
      }
      await c.d.back();
      await c.pause(500);
    }

    c.check(foundSeasons, 'no season chips');
    c.check(nonEmptySeason != null, 'no episodes listed');
    var eps = c.d.keysWithPrefix('episode-').where((e) => epPattern.hasMatch(e)).toList();
    if (eps.isEmpty && nonEmptySeason != null) {
      await c.d.activate(k(nonEmptySeason));
      await c.pause(1200);
      eps = c.d.keysWithPrefix('episode-').where((e) => epPattern.hasMatch(e)).toList();
    }
    c.check(eps.isNotEmpty, 'no episodes listed');
    await c.d.activate(k(eps.first));
    await c.waitAny([k('play-source-title'), k('play-source-providers'), k('play-source-loading'), k('play-source-streams'), k('composed-player-screen')], timeout: 8);
    await c.d.back();
    await c.pause(600);
    return 'show[$matchedIdx]: ${lines.join('; ')}';
  }),
  _s('E7', 'Back paths', 'top-back arrow, Esc, Cmd+[ equivalent',
      'each goes back exactly one page', (c) async {
    await c.openHomeTitle();
    await c.d.activate(k('top-back'));
    await c.pause(700);
    c.check(c.d.exists(k('home-screen')) && !c.d.exists(k('detail-page')), 'top-back did not return to Home');
    await c.openHomeTitle();
    await c.d.back();
    await c.pause(700);
    c.check(c.d.exists(k('home-screen')) && !c.d.exists(k('detail-page')), 'Esc did not return to Home');
    return 'top-back and Esc each pop one page (mouse back button / Cmd+[ not injectable)';
  }),
];
