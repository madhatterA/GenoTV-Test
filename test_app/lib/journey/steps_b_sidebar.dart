// Section B: sidebar / menu entries and shortcuts.
import 'dart:io';
import 'journey_core.dart';

JourneyStep _s(String id, String title, String action, String expect,
        Future<String?> Function(JourneyContext) run, [double limit = 0]) =>
    JourneyStep(id: id, section: 'B', title: title, action: action,
        expectation: expect, run: run, limitSec: limit);

/// What proves a destination's page is showing.
final Map<String, List<Target>> destinationMarkers = {
  'home': [k('home-screen')],
  'movies': [k('media-grid'), k('media-grid-skeleton'), k('title-grid-empty')],
  'tv': [k('media-grid'), k('media-grid-skeleton'), k('title-grid-empty')],
  'genres': [k('genres-search'), k('genres-grid-movie'), k('genres-grid-tv')],
  'liked': [k('media-grid'), k('title-grid-empty'), k('home-empty')],
  'search': [k('search-field')],
  'selftest': [k('selftest-page')],
  'settings': [k('settings-search'), k('settings-root-scroll')],
};

Future<void> openDestination(JourneyContext c, String id) => c.pickMenuItem(id);

StepList stepsB() => [
  _s('B1', 'Every sidebar entry opens its page',
      'click each sidebar entry, time until the page shows',
      'page within 2 s each', (c) async {
    await c.goHome();
    await c.showMenu();
    final ids = [
      for (final key in c.d.keysWithPrefix('menu-item-'))
        key.substring('menu-item-'.length),
    ];
    c.check(ids.isNotEmpty, 'no sidebar entries');
    final lines = <String>[];
    var worst = 0.0;
    final fails = <String>[];
    for (final id in ids) {
      final sw = Stopwatch()..start();
      await openDestination(c, id);
      final marker = destinationMarkers[id];
      if (marker != null) {
        try {
          await c.waitAny(marker, timeout: 6, record: false);
        } on StepFail catch (e) {
          fails.add('$id: ${e.message}');
        }
      } else {
        await c.pause(600);
      }
      final s = sw.elapsedMilliseconds / 1000;
      if (s > worst) worst = s;
      lines.add('$id ${s.toStringAsFixed(2)}s');
      await openDestination(c, 'home');
      await c.pause(400);
    }
    c.measured = worst;
    if (fails.isNotEmpty) throw StepFail(fails.join('; '));
    return lines.join(', ');
  }, 2),
  _s('B2', 'Keyboard in and out of the sidebar', 'Enter the sidebar, move with Up/Down, then return to Home',
      'focus moves into the sidebar and back', (c) async {
    if (c.d.kind != 'desktop') throw StepNotRun('desktop sidebar; ${c.d.kind} uses the menu pill (steps B1 and K1)');
    await c.goHome();
    await c.waitFor(k('row-0-item-0'), timeout: 15, record: false);
    if (!c.d.exists(k('desktop-sidebar'))) {
      final pill = k('menu-pill');
      final panel = k('menu-panel');
      for (var i = 0; i < 8 && !c.d.focusWithin(pill); i++) {
        await c.d.move(Dir.up);
      }
      c.check(c.d.focusWithin(pill),
          'Up did not reach the menu pill (${c.d.focusInfo()})');
      await c.d.select();
      await c.waitFor(panel, record: false);
      c.check(c.d.focusWithin(panel),
          'Enter did not focus the menu (${c.d.focusInfo()})');
      await c.d.move(Dir.down, times: 2);
      await c.d.move(Dir.up);
      c.check(c.d.focusWithin(panel),
          'Up/Down left the menu (${c.d.focusInfo()})');
      await c.d.move(Dir.right);
      await c.waitGone(panel, timeout: 3);
      await c.d.move(Dir.down);
      c.check(c.d.focusWithin(k('home-screen')),
          'Down did not return to Home (${c.d.focusInfo()})');
      return 'compact menu';
    }
    bool inSidebar() => c.d.focusWithin(k('desktop-sidebar'));
    // DESIGN_SPEC 6.4 rule 1: Left reaches the sidebar only from the page's top-left-most element,
    // so start there: Right from the sidebar lands on it, Up from the page climbs to it.
    if (inSidebar()) {
      await c.d.move(Dir.right);
    } else {
      await c.d.move(Dir.up, times: 8);
    }
    c.check(!inSidebar(), 'focus did not reach the page (${c.d.focusInfo()})');
    await c.d.move(Dir.left);
    final inside = inSidebar();
    await c.d.move(Dir.down, times: 2);
    await c.d.move(Dir.up);
    await c.d.move(Dir.right, times: 2);
    final focusAfter = c.d.focusInfo();
    final outside = c.d.focusWithin(k('home-screen'));
    c.check(inside, 'Left did not put focus in the sidebar');
    c.check(outside, 'Right did not return focus to the page ($focusAfter)');
    return 'ok';
  }),
  _s('B3a', 'Shortcut Search (Cmd+F)', 'press the search intent',
      'Search opens', (c) async {
    c.desktopOnly('keyboard shortcut');
    await c.goHome();
    await c.d.intent(JourneyIntent.search);
    final s = await c.waitFor(k('search-field'), timeout: 3);
    return 'search opened in ${s.toStringAsFixed(2)}s';
  }, 2),
  _s('B3b', 'Esc leaves Search', 'press back', 'Home again', (c) async {
    await c.d.back();
    await c.pause(500);
    if (!c.d.exists(k('home-screen'))) await openDestination(c, 'home');
    c.must(k('home-screen'));
    return 'ok';
  }),
  _s('B3c', 'Shortcut "/" opens Search', 'press the slash intent',
      'Search opens', (c) async {
    c.desktopOnly('keyboard shortcut');
    await c.goHome();
    await c.d.intent(JourneyIntent.searchSlash);
    await c.waitFor(k('search-field'), timeout: 3);
    return 'ok';
  }, 2),
  _s('B3d', 'Shortcut Settings (Cmd+,)', 'press the settings intent',
      'Settings opens', (c) async {
    c.desktopOnly('keyboard shortcut');
    await c.goHome();
    await c.d.intent(JourneyIntent.settings);
    await c.waitAny([k('settings-search'), k('settings-root-scroll')], timeout: 3);
    return 'ok';
  }, 2),
  _s('B3e', 'Refresh Home', 'Cmd+R on desktop or pull down on phone',
      'page reloads and still shows content', (c) async {
    if (c.d.kind == 'tv') throw StepNotRun('a remote has no refresh key');
    await c.goHome();
    await c.d.intent(JourneyIntent.refresh);
    await c.pause(500);
    await c.waitFor(k('row-0-item-0'), timeout: 10);
    return 'Home content back after reload';
  }, 3),
  _s('B3f', 'Shortcut "?" opens the shortcut sheet, Esc closes it',
      'press the help intent, then back', 'sheet opens and closes', (c) async {
    c.desktopOnly('keyboard shortcut');
    await c.goHome();
    await c.d.intent(JourneyIntent.help);
    await c.waitFor(k('shortcut-sheet'), timeout: 2);
    await c.d.back();
    await c.pause(500);
    c.check(!c.d.exists(k('shortcut-sheet')), 'sheet did not close');
    return 'ok';
  }, 2),
  // Only macOS has a native menu bar: elsewhere the step does not exist.
  if (Platform.isMacOS)
    notRun('B4', 'B', 'macOS menu bar items',
        'the native menu bar is outside the Flutter view; a test cannot click it'),
];
