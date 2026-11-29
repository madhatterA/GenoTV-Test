// Section J: window sizes and relaunch persistence.
import 'package:flutter/widgets.dart' show Size;

import 'journey_core.dart';
import 'steps_b_sidebar.dart';
import 'steps_f_play.dart';

JourneyStep _s(String id, String title, String action, String expect,
        Future<String?> Function(JourneyContext) run, [double limit = 0]) =>
    JourneyStep(id: id, section: 'J', title: title, action: action,
        expectation: expect, run: run, limitSec: limit);

StepList stepsJ() => [
  _s('J1', 'Smallest window 800x560', 'Home, detail, Settings, source list at 800x560',
      'no overflow errors, nothing cut', (c) async {
    await c.d.setViewport(const Size(800, 560));
    try {
      await c.goHome();
      await c.pause(1200);
      await c.openHomeTitle();
      await c.pause(1500);
      await openDestination(c, 'settings');
      await c.pause(1000);
      await c.goHome();
      await openPlayFlow(c);
      await c.pause(1000);
      return 'four screens at 800x560 (overflow errors would fail this step)';
    } finally {
      await c.d.resetViewport();
    }
  }),
  _s('J2', 'Very wide window', 'Home at 2560x1000', 'content stays inside the window', (c) async {
    await c.d.setViewport(const Size(2560, 1000));
    try {
      await c.goHome();
      await c.pause(1500);
      final r = c.d.rectOf(k('row-0-item-0'));
      c.check(r != null, 'no poster');
      return 'first poster at x=${r!.left.round()}..${r.right.round()} of 2560';
    } finally {
      await c.d.resetViewport();
    }
  }),
  notRun('J3', 'J', 'Thin scrollbars on scrollable pages', 'a visual judgement'),
  _s('J4', 'Relaunch keeps likes and settings', 'write a like and a setting, restart the app, read them back',
      'both survive; second launch timed', (c) async {
    final relaunch = c.relaunch;
    if (relaunch == null) throw StepNotRun('this host cannot restart the app in-process');
    await c.app.favouritesRepository.setFavourite('journey-probe', true);
    await c.app.settingsStore.write('journey.probe', '1');
    final sw = Stopwatch()..start();
    try {
      c.app = await relaunch();
      await c.waitFor(k('row-0-item-0'), timeout: 40, record: false);
      c.measured = sw.elapsedMilliseconds / 1000;
      c.check(await c.app.favouritesRepository.isFavourite('journey-probe'), 'like lost after relaunch');
      c.check(c.app.settingsStore.read('journey.probe') == '1', 'setting lost after relaunch');
    } finally {
      await c.app.favouritesRepository.setFavourite('journey-probe', false);
      await c.app.settingsStore.delete('journey.probe');
    }
    c.metrics['second launch to Home (s)'] = c.measured!.toStringAsFixed(2);
    return 'second launch ${c.measured!.toStringAsFixed(2)}s; like + setting kept';
  }, 4),
];
