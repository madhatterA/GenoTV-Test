// Debug-only probe for the TV menu (section Z, not part of the journey).
import 'journey_core.dart';

StepList stepsZ() => [
  JourneyStep(
    id: 'Z3', section: 'Z', title: 'play flow probe', action: 'open Play and log', expectation: 'a log',
    run: (c) async {
      await c.openHomeTitle();
      await c.d.activate(k('detail-play-action'));
      final log = <String>[];
      for (var i = 0; i < 6; i++) {
        await c.pause(1500);
        log.add('t$i: keys=${[...c.d.keysWithPrefix('play-source-'), ...c.d.keysWithPrefix('stream-'), ...c.d.keysWithPrefix('player-error'), ...c.d.keysWithPrefix('source-')].take(10)} player=${c.d.exists(k('composed-player-screen'))} texts=${c.d.visibleTexts().where((x) => x.length > 3).take(8).toList()}');
      }
      return log.join(' || ');
    }),
  JourneyStep(
    id: 'Z2', section: 'Z', title: 'phone scroll probe', action: 'scroll and log', expectation: 'a log',
    run: (c) async {
      await c.goHome();
      final log = <String>[];
      String snap(String tag) => '$tag: rows=${c.d.keysWithPrefix('row-').length} texts=${c.d.visibleTexts().length} hero=${c.d.exists(k('hero-backdrop-band'))} play=${c.d.exists(k('hero-focus-play'))}';
      log.add(snap('start'));
      for (var i = 0; i < 4; i++) {
        await c.d.scroll(Dir.down, ticks: 1);
        await c.pause(500);
        log.add(snap('down$i'));
      }
      for (var i = 0; i < 4; i++) {
        await c.d.scroll(Dir.up, ticks: 1);
        await c.pause(500);
        log.add(snap('up$i'));
      }
      return log.join(' || ');
    }),
  JourneyStep(
    id: 'Z1', section: 'Z', title: 'TV menu probe', action: 'open the menu with Left and log it',
    expectation: 'a log', run: (c) async {
      await c.goHome();
      final log = <String>[];
      String snap(String tag) =>
          '$tag: items=${c.d.keysWithPrefix('menu-item-').length} home=${c.d.exists(k('menu-item-home'))} ${c.d.focusInfo()}';
      log.add(snap('start'));
      if (c.d.kind == 'phone') {
        log.add('pill=${c.d.exists(k('menu-pill'))} rect=${c.d.rectOf(k('menu-pill'))} vp=${c.d.viewport}');
        await c.d.activate(k('menu-pill'));
      } else {
        await c.d.move(Dir.left);
      }
      for (final ms in [100, 300, 600, 1000]) {
        await c.pause(ms == 100 ? 100 : 200);
        log.add(snap('after Left +$ms'));
      }
      await c.d.activate(k('menu-item-movies')); // leave the menu on the Movies page
      await c.pause(1500);
      log.add(snap('on movies'));
      if (c.d.kind == 'phone') return log.join(' || ');
      for (var i = 0; i < 12 && c.d.keysWithPrefix('menu-item-').isEmpty; i++) {
        await c.d.move(Dir.left);
        await c.pause(350);
        log.add(snap('Left#$i'));
      }
      for (final id in ['home', 'movies']) {
        try {
          await c.showMenu();
          log.add(snap('menu open for $id'));
          await c.d.activate(k('menu-item-$id'));
          await c.pause(600);
          log.add(snap('after activate $id'));
        } catch (e) {
          log.add('ERR $id: $e ${snap('now')}');
        }
      }
      return log.join(' || ');
    }),
];
