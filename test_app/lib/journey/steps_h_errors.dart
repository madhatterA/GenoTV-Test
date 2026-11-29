// Section H: errors a user will hit, produced by domain overrides (always reset).

import 'journey_core.dart';
import 'steps_b_sidebar.dart';
import 'steps_p_engine.dart' show submitPlayLink;

JourneyStep _s(String id, String title, String action, String expect,
        Future<String?> Function(JourneyContext) run, [double limit = 0]) =>
    JourneyStep(id: id, section: 'H', title: title, action: action,
        expectation: expect, run: run, limitSec: limit);

StepList stepsH() => [
  _s('H2', 'Title API order and dead top entry', 'reorder, dead domain on top entry, refresh Home, reset',
      'Home still loads from the next entry', (c) async {
    final d = c.app.domains;
    final before = d.titleOrder;
    try {
      await d.reorderTitle(0, before.length - 1);
      final moved = d.titleOrder;
      c.check(moved.first != before.first, 'reorder did not move the top entry: $moved');
      await d.resetTitle();
      c.check(d.titleOrder.join() == before.join(), 'reset did not restore the order');
      await d.setTitleDomain(before.first, 'https://nonexistent-domain-xyz.invalid');
      await c.goHome();
      await c.d.intent(JourneyIntent.refresh);
      final sw = Stopwatch()..start();
      await c.pause(500);
      await c.waitFor(k('row-0-item-0'), timeout: 40, record: false);
      c.measured = sw.elapsedMilliseconds / 1000;
      return 'Home loaded in ${c.measured!.toStringAsFixed(1)}s with ${before.first} dead';
    } finally {
      await d.resetTitle();
    }
  }, 10),
  _s('H2b', 'Invalid domains are rejected', 'save ftp://x and "not a url"',
      'validation error, old value kept', (c) async {
    final d = c.app.domains;
    final before = d.titleApi().map((e) => '${e.id}=${e.override}').join(',');
    var rejected = 0;
    for (final bad in ['ftp://x', 'not a url']) {
      try {
        await d.setTitleDomain('tmdb', bad);
      } on FormatException {
        rejected++;
      }
    }
    final after = d.titleApi().map((e) => '${e.id}=${e.override}').join(',');
    c.check(rejected == 2, 'only $rejected of 2 invalid values were rejected');
    c.check(before == after, 'a rejected value changed the stored domain');
    return '2 of 2 rejected, old values kept';
  }),
  notRun('H3', 'H', 'Network off (Wi-Fi)',
      'switching the Mac network off needs system commands and would cut the test itself'),
  _s('H4', 'Broken stream URL in Play link', 'type http://127.0.0.1:9/none.mkv in Play link, Play',
      'a clear error, no endless spinner', (c) async {
    await c.goHome();
    await c.showMenu();
    if (!c.d.exists(k('menu-item-play-link'))) {
      throw StepNotRun('this device has no Play link entry (tvOS by design)');
    }
    await openDestination(c, 'play-link');
    await c.waitFor(k('playlink-field'), timeout: 5, record: false);
    await c.d.typeInto(k('playlink-field'), 'http://127.0.0.1:9/none.mkv');
    await submitPlayLink(c);
    await c.pause(1500);
    if (c.d.exists(k('playlink-field'))) await c.d.activate(t('Play')); // Enter did not submit: press the button
    final sw = Stopwatch()..start();
    final errorKeys = [k('player-error-message'), k('play-source-failed'), k('source-retry'), k('error-view')];
    // The Play link page shows its error under the field ("Could not reach 127.0.0.1.").
    bool inlineError() => c.hasText('Could not reach') || c.hasText('Unsupported') || c.hasText('Invalid');
    while (sw.elapsedMilliseconds < 40000 && !errorKeys.any(c.d.exists) && !inlineError()) {
      await c.pause(250);
    }
    final secs = sw.elapsedMilliseconds / 1000;
    c.measured = secs;
    await c.pause(1500);
    final shown = c.d.visibleTexts().where((s) => s.length > 6).take(5).join(' / ');
    c.check(inlineError() || c.d.exists(k('player-error-message')) || c.d.exists(k('source-retry')) ||
        c.d.exists(k('play-source-failed')) || c.d.exists(k('error-view')),
        'no error shown for a dead link; screen says: $shown');
    return 'error after ${secs.toStringAsFixed(1)}s: $shown';
  }, 20),
];
