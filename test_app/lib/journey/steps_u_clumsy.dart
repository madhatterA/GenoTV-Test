// Section U: a clumsy, impatient user. Double taps, Back mashed several times,
// scrolling fast then opening something at once, Back while sources load, the
// menu opened and closed over and over. The app must stay on a sensible page,
// never stack duplicate pages and never throw.
import 'journey_core.dart';
import 'steps_b_sidebar.dart';
import 'steps_f_play.dart' show openPlayFlow;

JourneyStep _s(String id, String title, String action, String expect,
        Future<String?> Function(JourneyContext) run, [double limit = 0]) =>
    JourneyStep(id: id, section: 'U', title: title, action: action,
        expectation: expect, run: run, limitSec: limit);

final _detail = [k('detail-page'), k('series-detail-page')];
bool _onDetail(JourneyContext c) => _detail.any(c.d.exists);

/// Back until Home shows; returns how many presses it took.
Future<int> _backToHome(JourneyContext c, {int max = 6}) async {
  var presses = 0;
  while (!c.d.exists(k('home-screen')) || _onDetail(c)) {
    if (presses == max) throw StepFail('still not on Home after $max Back presses (${c.d.visibleTexts().take(6)})');
    await c.d.back();
    presses++;
    await c.pause(600);
  }
  return presses;
}

StepList stepsU() => [
  _s('U1', 'Double tap a poster by mistake', 'double tap the first Home poster',
      'one title page opens; one Back returns Home', (c) async {
    await c.goHome();
    await c.waitFor(k('row-0-item-0'), timeout: 15, record: false);
    await c.d.activateTwice(await c.firstTitle());
    await c.waitAny(_detail, timeout: 10);
    await c.pause(800);
    final presses = await _backToHome(c);
    c.check(presses == 1, 'needed $presses Back presses: the double tap stacked pages');
    return 'one page, one Back';
  }, 3),
  _s('U2', 'Mash Back three times on a title page', 'open a title, Back x3 quickly',
      'ends on Home, app alive', (c) async {
    await c.openHomeTitle();
    for (var i = 0; i < 3; i++) {
      await c.d.back();
      await c.pause(120);
    }
    await c.pause(1500);
    // Desktop/phone may ask "leave the app?" on a root Back: dismiss it.
    if (!c.d.exists(k('home-screen'))) await c.d.back();
    await c.pause(800);
    c.check(c.d.exists(k('home-screen')), 'not on Home after mashing Back (${c.d.visibleTexts().take(6)})');
    return 'on Home';
  }),
  _s('U3', 'Scroll fast, then open a title at once', 'scroll Home down fast, tap the first visible poster',
      'its title page opens', (c) async {
    await c.goHome();
    await c.d.scroll(Dir.down, ticks: 20);
    await c.pause(200);
    final posters = c.d.keysWithPrefix('row-').where((x) => x.contains('-item-')).toList();
    c.check(posters.isNotEmpty, 'no poster on screen after fast scroll');
    final sw = Stopwatch()..start();
    await c.d.activate(k(posters.first));
    await c.waitAny(_detail, timeout: 10, record: false);
    c.measured = sw.elapsedMilliseconds / 1000;
    await _backToHome(c);
    return 'opened ${posters.first} in ${c.measured!.toStringAsFixed(2)}s';
  }, 3),
  _s('U4', 'Open and close the same title 5 times', 'open first poster, Back, five times',
      'every open within 3 s', (c) async {
    final times = <double>[];
    for (var i = 0; i < 5; i++) {
      await c.goHome();
      await c.waitFor(k('row-0-item-0'), timeout: 15, record: false);
      final sw = Stopwatch()..start();
      await c.d.activate(await c.firstTitle());
      await c.waitAny(_detail, timeout: 10, record: false);
      times.add(sw.elapsedMilliseconds / 1000);
      await _backToHome(c);
    }
    times.sort();
    c.measured = times.last;
    return 'opens ${times.map((s) => s.toStringAsFixed(2)).join(', ')} s';
  }, 3),
  _s('U5', 'Press Play twice quickly', 'on a title page, Play then Play again at once',
      'one source list, no duplicate flow', (c) async {
    await c.openHomeTitle();
    await c.waitFor(k('detail-play-action'), timeout: 10, record: false);
    await c.d.activateTwice(k('detail-play-action'));
    const providers = 'play-source-providers';
    const streams = 'play-source-streams';
    final (seen, _) = await c.waitAny(
      [k(providers), k(streams)],
      timeout: 10,
      record: false,
    );
    final totalOpen = c.d.count(k(providers)) + c.d.count(k(streams));
    c.check(totalOpen == 1, 'expected one source flow, saw $totalOpen');
    var backs = 0;
    if (seen.value == streams) {
      // Narrow phone with a remembered provider opens directly on streams;
      // the first Back returns to the provider list.
      await c.d.back();
      backs++;
      await c.waitFor(k(providers), timeout: 5, record: false);
      c.check(c.d.count(k(providers)) == 1, 'expected one source list after Back from streams');
    }
    await c.d.back();
    backs++;
    await c.waitGone(k(providers), timeout: 3);
    await c.waitAny(_detail, timeout: 10, record: false);
    c.check(!c.d.exists(k(providers)) && !c.d.exists(k(streams)), 'a second source list survived Back');
    await c.goHome();
    return backs == 1 ? 'one source list, one Back' : 'one source flow (remembered provider), closed cleanly';
  }),
  _s('U6', 'Back while sources are still loading', 'Play, then Back straight away',
      'back on the title page, no spinner left behind', (c) async {
    final opened = await openPlayFlow(c);
    await c.d.back();
    await c.pause(1200);
    c.check(_onDetail(c) || c.d.exists(k('detail-play-action')), 'not back on the title page');
    c.check(!c.d.exists(k('play-source-loading')), 'source spinner still showing');
    await c.goHome();
    return 'flow opened in ${opened.toStringAsFixed(2)}s, Back returned to the title';
  }),
  _s('U7', 'Open and close the menu four times', 'menu open/close x4, then Movies',
      'menu still works; Movies opens', (c) async {
    await c.goHome();
    for (var i = 0; i < 4; i++) {
      await c.showMenu();
      await c.d.back();
      await c.pause(300);
    }
    await openDestination(c, 'movies');
    await c.waitAny(destinationMarkers['movies']!, timeout: 8);
    return 'Movies opened after four menu toggles';
  }, 2),
  _s('U8', 'Genre, Back, another genre quickly', 'open a genre, Back at once, open the next',
      'each genre list opens', (c) async {
    await c.goHome();
    await openDestination(c, 'genres');
    for (var i = 0; i < 100 && c.d.keysWithPrefix('genre-tile-').length < 2; i++) {
      await c.pause(100);
    }
    final tiles = c.d.keysWithPrefix('genre-tile-');
    c.check(tiles.length >= 2, 'fewer than 2 genres (${tiles.length})');
    final sw = Stopwatch()..start();
    await c.d.activate(k(tiles[0]));
    await c.pause(150);
    await c.d.back();
    await c.pause(300);
    await c.d.activate(k(tiles[1]));
    await c.waitAny([k('media-grid'), k('title-grid-empty')], timeout: 10, record: false);
    c.measured = sw.elapsedMilliseconds / 1000;
    await c.d.back();
    await c.waitFor(k(tiles[1]), timeout: 5, record: false);
    await c.goHome();
    return '${tiles[1]} opened ${c.measured!.toStringAsFixed(2)}s after the first tap';
  }, 4),
];
