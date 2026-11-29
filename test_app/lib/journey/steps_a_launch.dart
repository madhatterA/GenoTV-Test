// Section A: launch and speed.
import 'dart:io';

import 'package:core/core.dart' show buildMode;

import 'package:flutter/widgets.dart' show Size;

import 'element_driver.dart' show TouchDriver;
import 'journey_core.dart';

JourneyStep _s(String id, String title, String action, String expect,
        Future<String?> Function(JourneyContext) run, [double limit = 0]) =>
    JourneyStep(id: id, section: 'A', title: title, action: action,
        expectation: expect, run: run, limitSec: limit);

StepList stepsA() => [
  _s('A1', 'Launch to Home', 'app boots, Home shows posters',
      'Home with posters within 4 s', (c) async {
    final boot = c.shared['bootSeconds'] as double?;
    if (boot == null) throw StepNotRun('run started by hand: launch time is only measured when the app starts the run (GENOTV_AUTORUN)');
    c.measured = boot;
    c.must(k('home-screen'));
    final posters = c.d.keysWithPrefix('row-0-item-').length;
    c.check(posters > 0, 'no posters in first row');
    return 'composition+first poster ${boot.toStringAsFixed(2)}s, $posters posters in row 0';
  }, 4),
  _s('A2', 'Grey posters after 5 s', 'wait 5 s, look for unloaded pictures',
      '0 posters still loading', (c) async {
    await c.d.pause(const Duration(seconds: 5));
    throw StepNotRun('judging a picture as grey needs pixels; image load '
        'errors are in the debug log (K section)');
  }),
  _s('A3', 'Home scroll down to bottom', 'mouse wheel 10 ticks x N, frame timings recorded',
      'rows fill, no crash, frames recorded', (c) async {
    c.frames.start('A3 Home scroll down');
    final driver = c.rawDriver;
    var last = -1;
    for (var i = 0; i < 6; i++) {
      if (driver is TouchDriver && driver.homeAtEdge(Dir.down)) break;
      await c.d.scroll(Dir.down, ticks: 10,
          over: driver is TouchDriver ? k('home-scroll') : null);
      await c.pause(250);
      final rows = c.d.keysWithPrefix('row-').length;
      if (driver is! TouchDriver && rows == last && i > 2) break;
      last = rows;
    }
    final r = c.frames.stop();
    return '${r.frames} frames, ${r.over} over 16.7 ms, ${c.d.keysWithPrefix('row-').length} row keys onstage';
  }),
  _s('A3b', 'Home scroll back to top', 'mouse wheel up, frame timings',
      'top reached', (c) async {
    c.frames.start('A3b Home scroll up');
    final driver = c.rawDriver;
    for (var i = 0; i < 6; i++) {
      if (driver is TouchDriver && driver.homeAtEdge(Dir.up)) break;
      await c.d.scroll(Dir.up, ticks: 10,
          over: driver is TouchDriver ? k('home-scroll') : null);
      await c.pause(200);
      // On a phone more upward swipes at the top are a pull-to-refresh: stop there.
      if (c.d.kind == 'phone' && c.d.exists(k('hero-focus-play'))) break;
    }
    final r = c.frames.stop();
    if (c.d.kind == 'phone') {
      c.check(c.d.exists(k('hero-backdrop-band')) || c.d.exists(k('hero-focus-play')), 'hero not back on screen');
    } else {
      c.must(k('hero-focus-play'), 'hero not back on screen');
    }
    return '${r.frames} frames, ${r.over} over 16.7 ms';
  }),
  _s('A4', 'Home Down x10 then Up x10', 'arrow keys, 0.5 s apart',
      'focus stays on screen', (c) async {
    if (c.d.kind == 'phone') throw StepNotRun('Home arrow keys require a keyboard or remote');
    c.frames.start('A4 Home keyboard down/up');
    await c.d.move(Dir.down, times: 1);
    var lost = 0;
    for (var i = 0; i < 10; i++) {
      await c.d.move(Dir.down, gap: const Duration(milliseconds: 500));
      if (!c.d.hasFocus()) lost++;
    }
    for (var i = 0; i < 10; i++) {
      await c.d.move(Dir.up, gap: const Duration(milliseconds: 500));
      if (!c.d.hasFocus()) lost++;
    }
    final r = c.frames.stop();
    c.check(lost == 0, 'focus lost $lost times');
    return 'focus kept every press; ${r.frames} frames, ${r.over} over 16.7 ms';
  }),
  _s('A5', 'Home rows Right x8 / Left x8', 'arrow keys in a row',
      'focus visible every time', (c) async {
    if (c.d.kind == 'phone') throw StepNotRun('Home arrow keys require a keyboard or remote');
    await c.goHome();
    await c.d.move(Dir.down, times: 2);
    var lost = 0;
    for (var i = 0; i < 8; i++) {
      await c.d.move(Dir.right, gap: const Duration(milliseconds: 150));
      if (!c.d.hasFocus()) lost++;
    }
    for (var i = 0; i < 8; i++) {
      await c.d.move(Dir.left, gap: const Duration(milliseconds: 150));
      if (!c.d.hasFocus()) lost++;
    }
    c.check(lost == 0, 'focus lost $lost times');
    return 'ok';
  }),
  _s('A6', 'Window 1000 wide then 1400 wide', 'resize the window',
      'sidebar hides + menu pill at 1000; sidebar back at 1400', (c) async {
    c.desktopOnly('resizing the window');
    await c.d.setViewport(const Size(1000, 800));
    final narrow = c.d.exists(k('menu-pill'));
    await c.d.setViewport(const Size(1400, 800));
    final wide = c.d.exists(k('desktop-sidebar')) || c.d.exists(k('app-sidebar'));
    await c.d.resetViewport();
    c.check(narrow, 'no menu pill at 1000 px');
    c.check(wide, 'no sidebar at 1400 px');
    return 'pill at 1000, sidebar at 1400';
  }),
  _s('A7', 'Idle memory and frames', 'leave Home idle 10 s',
      'memory recorded; no frame storm while idle', (c) async {
    await c.goHome();
    c.frames.start('A7 Home idle 10 s');
    await c.d.pause(const Duration(seconds: 10));
    final r = c.frames.stop();
    final rss = ProcessInfo.currentRss ~/ (1024 * 1024);
    c.metrics['rss idle Home (MB)'] = '$rss';
    c.metrics['frames in 10 s idle Home'] = '${r.frames}';
    // The flutter_test live binding draws ~120 frames/s even for an empty app
    // (integration_test/probe_idle_frames_test.dart: bare app 606 vs Home 596
    // frames in 5 s), so the ceiling is the harness rate, not a Home animation.
    c.check(r.frames < 1300, 'idle Home drew ${r.frames} frames in 10 s (above the harness rate of ~120/s)');
    // A debug build (JIT, asserts) uses several times the memory: rebuild with tool/build_test_app.sh.
    c.check(buildMode != 'debug', 'debug build: rss $rss MB and frame times are not the app\'s');
    return 'rss $rss MB, ${r.frames} frames in 10 s idle (harness draws ~120/s with nothing on screen)';
  }),
];
