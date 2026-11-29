// tvOS device probe (owner fixes 2026-10-30b): runs the real app, injects D-pad key presses
// into the engine's key pipeline and writes frame timings (build/raster ms) to navprobe.txt.
import 'dart:async';
import 'dart:developer' show Timeline;
import 'dart:io';

import 'dart:ui' as ui;

import 'package:core/core.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:video_player/main.dart' as app;

const _warmup = int.fromEnvironment('WARMUP_S', defaultValue: 25);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final out = File('${(await AppPaths(logger: ConsoleLogger()).cache).path}/navprobe.txt')
    ..writeAsStringSync('');
  void line(String s) => out.writeAsStringSync('NAVPROBE $s\n', mode: FileMode.append, flush: true);
  final frames = <FrameTiming>[];
  var recording = false;
  SchedulerBinding.instance.addTimingsCallback((t) {
    if (recording) frames.addAll(t);
  });
  var frameCount = 0;
  SchedulerBinding.instance.addPersistentFrameCallback((_) => frameCount++);
  unawaited(app.main());
  line('started, warmup ${_warmup}s');
  await Future<void>.delayed(const Duration(seconds: _warmup));
  Future<void> press(LogicalKeyboardKey key) async {
    final direction = key == LogicalKeyboardKey.arrowRight
        ? TraversalDirection.right
        : key == LogicalKeyboardKey.arrowLeft
        ? TraversalDirection.left
        : key == LogicalKeyboardKey.arrowDown
        ? TraversalDirection.down
        : TraversalDirection.up;
    final physical = switch (direction) {
      TraversalDirection.right => PhysicalKeyboardKey.arrowRight,
      TraversalDirection.left => PhysicalKeyboardKey.arrowLeft,
      TraversalDirection.down => PhysicalKeyboardKey.arrowDown,
      TraversalDirection.up => PhysicalKeyboardKey.arrowUp,
    };
    for (final KeyEvent event in [
      KeyDownEvent(physicalKey: physical, logicalKey: key, timeStamp: Duration.zero),
      KeyUpEvent(physicalKey: physical, logicalKey: key, timeStamp: Duration.zero),
    ]) {
      HardwareKeyboard.instance.handleKeyEvent(event);
      ServicesBinding.instance.keyEventManager.keyMessageHandler?.call(KeyMessage([event], null));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  const right = LogicalKeyboardKey.arrowRight;
  const left = LogicalKeyboardKey.arrowLeft;
  const down = LogicalKeyboardKey.arrowDown;
  const up = LogicalKeyboardKey.arrowUp;
  // (key, ms before the next key): slow single presses, then a held key (remote auto-repeat 80 ms).
  final path = <(LogicalKeyboardKey, int)>[
    (down, 600), (down, 600), (down, 600),
    for (var i = 0; i < 12; i++) (right, 90),
    for (var i = 0; i < 12; i++) (left, 90),
    (down, 600), (down, 600), (down, 600),
    for (var i = 0; i < 10; i++) (right, 350),
    (up, 600), (up, 600), (up, 600), (up, 600), (up, 600), (up, 600),
  ];
  final idleStart = frameCount;
  line('frames at start of idle window: $frameCount');
  await Future<void>.delayed(const Duration(seconds: 8));
  line('idle frames in 8 s: ${frameCount - idleStart}');
  final keyTimes = <(int, String)>[];
  recording = true;
  var last = Timeline.now;
  Timer.periodic(const Duration(milliseconds: 4), (_) {
    final now = Timeline.now;
    if (now - last > 30000) line('STALL ${(now - last) / 1000} ms ending t=$now');
    last = now;
  });
  for (final (k, gap) in path) {
    await press(k);
    final f = FocusManager.instance.primaryFocus;
    final now = Timeline.now;
    keyTimes.add((now, k.keyLabel));
    line('key=${k.keyLabel} t=$now at=${f?.rect.center} ${f?.rect}');
    await Future<void>.delayed(Duration(milliseconds: gap));
  }
  await Future<void>.delayed(const Duration(seconds: 6));
  recording = false;
  double ms(Duration d) => d.inMicroseconds / 1000;
  List<double> sorted(Iterable<double> v) => v.toList()..sort();
  double pct(List<double> s, double p) => s.isEmpty ? 0 : s[((s.length - 1) * p).round()];
  for (final entry in {
    'build': frames.map((f) => ms(f.buildDuration)),
    'raster': frames.map((f) => ms(f.rasterDuration)),
    'total': frames.map((f) => ms(f.totalSpan)),
  }.entries) {
    final s = sorted(entry.value);
    line('${entry.key} n=${s.length} p50=${pct(s, .5).toStringAsFixed(1)} p90=${pct(s, .9).toStringAsFixed(1)} '
        'p99=${pct(s, .99).toStringAsFixed(1)} max=${s.isEmpty ? 0 : s.last.toStringAsFixed(1)} '
        '>16.7=${s.where((v) => v > 16.7).length} >33=${s.where((v) => v > 33.4).length}');
  }
  for (final (t, label) in keyTimes.where((k) => k.$2 == 'Arrow Down' || k.$2 == 'Arrow Up').take(5)) {
    final offsets = [
      for (final f in frames)
        if (f.timestampInMicroseconds(ui.FramePhase.vsyncStart) >= t && f.timestampInMicroseconds(ui.FramePhase.vsyncStart) < t + 500000)
          '${((f.timestampInMicroseconds(ui.FramePhase.vsyncStart) - t) / 1000).round()}[b${ms(f.buildDuration).toStringAsFixed(0)} r${ms(f.rasterDuration).toStringAsFixed(0)} fin${((f.timestampInMicroseconds(ui.FramePhase.rasterFinish) - t) / 1000).round()}]',
    ];
    line('FRAMES after $label: $offsets');
  }
  final gaps = <double>[];
  for (var i = 1; i < frames.length; i++) {
    final gap = ms(Duration(microseconds: frames[i].timestampInMicroseconds(ui.FramePhase.vsyncStart) - frames[i - 1].timestampInMicroseconds(ui.FramePhase.vsyncStart)));
    if (gap < 100) gaps.add(gap);
    if (gap > 20 && gap < 100) {
      line('GAP ${gap.toStringAsFixed(1)} ms at t=${frames[i].timestampInMicroseconds(ui.FramePhase.vsyncStart)} build=${ms(frames[i].buildDuration).toStringAsFixed(1)} raster=${ms(frames[i].rasterDuration).toStringAsFixed(1)} prevRaster=${ms(frames[i - 1].rasterDuration).toStringAsFixed(1)}');
    }
  }
  final g = sorted(gaps);
  line('vsync-gap (active only) n=${g.length} p50=${pct(g, .5).toStringAsFixed(1)} p90=${pct(g, .9).toStringAsFixed(1)} max=${g.isEmpty ? 0 : g.last.toStringAsFixed(1)} >20=${g.where((v) => v > 20).length}');
  line('keys=${path.length} done');
}
