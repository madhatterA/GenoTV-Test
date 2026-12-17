// Device-agnostic journey core. No flutter_test imports: steps only talk to
// the JourneyDriver interface, so the same step list can run from an in-app
// self-test later. Only the driver implementation may use test tooling.
import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart' show AppFailure, SettingsStore;
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:video_player/composition.dart';

import 'element_driver.dart' show ElementDriver, TouchDriver;
import 'journey_report.dart';
import 'steps_b_sidebar.dart' show destinationMarkers;

/// How a widget is addressed: by key, by exact visible text, or by semantics.
class Target {
  const Target.key(this.value) : kind = 'key';
  const Target.text(this.value) : kind = 'text';
  const Target.textContaining(this.value) : kind = 'textContaining';
  const Target.label(this.value) : kind = 'label';
  final String kind, value;
  @override
  String toString() => '$kind:$value';
}

Target k(String key) => Target.key(key);
Target t(String text) => Target.text(text);

enum Dir { up, down, left, right }

/// Logical intents. Desktop maps them to Cmd/Ctrl combos, a TV to remote keys,
/// a phone to taps on the matching controls.
enum JourneyIntent {
  search, // Cmd+F
  searchSlash, // "/"
  settings, // Cmd+,
  refresh, // Cmd+R
  help, // "?"
  playPause,
  seekBack,
  seekForward,
  volumeUp,
  volumeDown,
  mute,
  fullscreen,
  subtitles,
}

abstract class JourneyDriver {
  String get name;

  /// 'desktop' (mouse + keyboard), 'tv' (D-pad remote) or 'phone' (touch).
  String get kind;

  /// Multiplier for step time limits (emulator speed, D-pad pace).
  double get timeFactor;

  /// Pumps the app in. Slot for other devices: provide your own boot.
  Future<void> boot(Widget app);
  Future<void> pause(Duration d);

  // --- reading the screen ---
  bool exists(Target target);
  int count(Target target);
  List<String> keysWithPrefix(String prefix);
  List<String> visibleTexts();
  List<String> textsWithin(Target target);
  Size? sizeOf(Target target);
  Rect? rectOf(Target target);
  bool hasFocus();
  String focusInfo();
  bool focusWithin(Target target);
  bool isToggle(String key);
  bool toggleValue(String key);
  PlaybackController? get player;
  AppFailure? get playbackFailure;
  String? get errorBannerMessage;
  Size get viewport;

  // --- acting (logical) ---
  /// Scrolls enclosing scrollable(s) so [target] lies inside the visible
  /// viewport. When [within] is given and [target] is not yet built in a lazy
  /// scrollable inside [within], steps that scrollable until [target] appears.
  /// Returns true if [target] exists after revealing.
  Future<bool> ensureVisible(Target target, {Target? within});
  /// Mouse click / touch tap / remote OK on the target.
  Future<void> activate(Target target);
  Future<void> activateAt(Target target, Offset fraction);
  Future<void> activateTwice(Target target);

  /// Right-click / long-press / remote menu key.
  Future<void> contextMenu(Target target);
  Future<void> hover(Target target);

  /// Brings up auto-hiding player controls and returns true once [reach] can
  /// receive input (mouse move / D-pad press / tap, depending on the device).
  Future<bool> wake(Target reach);

  /// True when input at the centre of [target] would reach it (not hidden or covered).
  bool reachable(Target target);
  Future<void> move(Dir dir, {int times = 1, Duration gap = Duration.zero});
  Future<void> select();
  Future<void> back();
  Future<void> intent(JourneyIntent intent);
  Future<void> typeInto(Target field, String text);
  Future<void> scroll(Dir dir, {int ticks = 5, Target? over});
  Future<void> dragBy(Target target, Offset fractionDelta);
  Future<void> setViewport(Size size);
  Future<void> resetViewport();
}

/// A driver that wraps another one (see logging_driver.dart).
abstract interface class LoggingDriverBase implements JourneyDriver {
  JourneyDriver get inner;
}

class StepFail implements Exception {
  StepFail(this.message);
  final String message;
  @override
  String toString() => message;
}

class StepNotRun implements Exception {
  StepNotRun(this.reason);
  final String reason;
  @override
  String toString() => reason;
}

/// One record of the journey. `run` returns a one-line detail on success.
class JourneyStep {
  const JourneyStep({
    required this.id,
    required this.section,
    required this.title,
    required this.action,
    required this.expectation,
    required this.run,
    this.limitSec = 0,
    this.needs = const [],
  });
  final String id, section, title, action, expectation;
  final double limitSec;

  /// Ids of steps that must have PASSed (or been SLOW) first; otherwise this step is NOT RUN.
  final List<String> needs;

  JourneyStep withNeeds(List<String> ids) => JourneyStep(
    id: id, section: section, title: title, action: action,
    expectation: expectation, run: run, limitSec: limitSec, needs: ids,
  );
  final Future<String?> Function(JourneyContext ctx) run;
}

/// A step that cannot be automated: recorded as NOT RUN with the reason.
JourneyStep notRun(String id, String section, String title, String reason) =>
    JourneyStep(
      id: id,
      section: section,
      title: title,
      action: 'manual',
      expectation: 'n/a',
      run: (_) async => throw StepNotRun(reason),
    );

class FrameRecorder {
  final _build = <double>[];
  final _raster = <double>[];
  String? _label;
  final reports = <FrameReport>[];

  void _on(List<FrameTiming> timings) {
    if (_label == null) return;
    for (final f in timings) {
      _build.add(f.buildDuration.inMicroseconds / 1000);
      _raster.add(f.rasterDuration.inMicroseconds / 1000);
    }
  }

  void install() => SchedulerBinding.instance.addTimingsCallback(_on);
  void uninstall() => SchedulerBinding.instance.removeTimingsCallback(_on);

  void start(String label) {
    _build.clear();
    _raster.clear();
    _label = label;
  }

  FrameReport stop() {
    final label = _label ?? '?';
    _label = null;
    List<double> pct(List<double> v) {
      if (v.isEmpty) return [0, 0, 0];
      final s = [...v]..sort();
      double at(double p) => s[((s.length - 1) * p).round()];
      return [at(.5), at(.9), at(.99)];
    }

    var over = 0;
    for (var i = 0; i < _build.length; i++) {
      if (_build[i] > 16.7 || _raster[i] > 16.7) over++;
    }
    final r = FrameReport(label, _build.length, pct(_build), pct(_raster), over);
    reports.add(r);
    return r;
  }
}

/// Notices when the window stops drawing: a frame is scheduled but none was
/// drawn for more than 2 s (hidden, minimised, OS-suspended). A step that
/// failed during such a stall did not fail on its own account.
class FrameWatch {
  FrameWatch({
    Duration Function()? clock,
    bool Function()? frameScheduled,
    Future<void> Function()? nextFrame,
    String? Function()? lifecycleState,
    this.log,
    this.maxWait = const Duration(minutes: 10),
  }) : _clock = clock ?? _stopwatchClock(),
       _frameScheduled =
           frameScheduled ??
           (() => SchedulerBinding.instance.hasScheduledFrame),
       _nextFrame = nextFrame ?? _scheduleAndAwaitFrame,
       _lifecycle =
           lifecycleState ??
           (() => WidgetsBinding.instance.lifecycleState?.name);

  static Duration Function() _stopwatchClock() {
    final sw = Stopwatch()..start();
    return () => sw.elapsed;
  }

  static Future<void> _scheduleAndAwaitFrame() {
    // endOfFrame completes at once when no frame is scheduled.
    SchedulerBinding.instance.scheduleFrame();
    return SchedulerBinding.instance.endOfFrame.timeout(
      const Duration(seconds: 5),
    );
  }

  static const stall = Duration(seconds: 2);
  final Duration Function() _clock;
  final bool Function() _frameScheduled;
  final Future<void> Function() _nextFrame;
  final String? Function() _lifecycle;
  final void Function(String line)? log;
  final Duration maxWait;
  Duration _lastFrame = Duration.zero;
  Timer? _timer;
  bool _installed = false;

  /// True once the window stayed dark for [maxWait]: every later step is NOT RUN.
  bool gaveUp = false;

  /// Longest stall seen since [resetStep], in ms.
  int stalledMs = 0;
  String? get lifecycle => _lifecycle();

  void install() {
    if (_installed) return;
    _installed = true;
    _lastFrame = _clock();
    SchedulerBinding.instance.addPersistentFrameCallback((_) {
      if (_installed) markFrame();
    });
    _timer = Timer.periodic(const Duration(milliseconds: 250), (_) => check());
  }

  void uninstall() {
    _installed = false;
    _timer?.cancel();
  }

  void markFrame() => _lastFrame = _clock();

  void check() {
    // A hidden window schedules no frames while a step polls on timers: its darkness counts too
    // (macOS A3b ran 8.5 min hidden and was judged on stale state, TEST-09).
    if (!_frameScheduled() && !hidden) return;
    final gap = _clock() - _lastFrame;
    if (gap > stall && gap.inMilliseconds > stalledMs)
      stalledMs = gap.inMilliseconds;
  }

  void resetStep() => stalledMs = 0;

  /// The window is hidden or the app paused: nothing on it can be judged.
  bool get hidden => lifecycle == 'hidden' || lifecycle == 'paused';

  /// Waits until the window draws a frame. False after [maxWait] of darkness.
  Future<bool> waitForFrames() async {
    if (gaveUp) return false;
    final started = _clock();
    var lastLog = started;
    while (true) {
      try {
        await _nextFrame();
        return true;
      } on TimeoutException {
        final now = _clock();
        if (now - started >= maxWait) return gaveUp = true;
        if (now - lastLog >= const Duration(seconds: 30)) {
          lastLog = now;
          log?.call('JOURNEY waiting for the window to draw');
        }
      }
    }
  }
}

class JourneyContext {
  JourneyContext({
    required this.driver,
    AppComposition? app,
    required this.frames,
    this.hostNote = '',
    FrameWatch? watch,
    bool? isTv,
    SettingsStore? settingsStore,
    List<({String id, String name})>? playProviderNames,
  }) : watch = watch ?? FrameWatch(),
       _isTvOverride = isTv,
       _settingsStoreOverride = settingsStore,
       _playProviderNamesOverride = playProviderNames {
    if (app != null) this.app = app;
  }
  final JourneyDriver driver;

  /// Unset only in runner tests that run steps which never touch the app.
  late AppComposition app;
  final bool? _isTvOverride;
  final SettingsStore? _settingsStoreOverride;
  final List<({String id, String name})>? _playProviderNamesOverride;
  final FrameRecorder frames;
  final FrameWatch watch;
  final String hostNote;

  /// Whether this run is on a TV surface (defaults to [app.isTv]).
  bool get isTv => _isTvOverride ?? app.isTv;

  /// Settings store for the run (defaults to [app.settingsStore]).
  SettingsStore get settingsStore => _settingsStoreOverride ?? app.settingsStore;

  /// Provider ids and display names for play-flow lookup (defaults to [app.playProviders]).
  List<({String id, String name})> get playProviderNames =>
      _playProviderNamesOverride ??
      [for (final p in app.playProviders) (id: p.id, name: p.name)];

  /// Flutter framework errors (overflow, exceptions) seen so far.
  final flutterErrors = <String>[];

  /// Host hook: restart the app in-process (dispose + create + mount).
  /// Null where the host cannot (NOT RUN).
  Future<AppComposition> Function()? relaunch;

  /// State handed from one step to the next (chosen title, timings...).
  final shared = <String, Object?>{};
  final metrics = <String, String>{};

  /// Set by a step to report the timed part (default: whole step).
  double? measured;

  JourneyDriver get d => driver;

  /// The device driver itself, under any logging wrapper (for driver-only counters).
  JourneyDriver get rawDriver => switch (driver) {
    final LoggingDriverBase w => w.inner,
    final x => x,
  };

  Future<void> pause([int ms = 300]) => d.pause(Duration(milliseconds: ms));

  /// Waits for any target; returns seconds until it appeared.
  Future<double> waitFor(
    Target target, {
    double timeout = 10,
    bool record = true,
  }) async {
    final (_, s) = await waitAny([target], timeout: timeout, record: record);
    return s;
  }

  Future<(Target, double)> waitAny(
    List<Target> targets, {
    double timeout = 10,
    bool record = true,
  }) async {
    final sw = Stopwatch()..start();
    while (true) {
      for (final x in targets) {
        if (d.exists(x)) {
          final s = sw.elapsedMilliseconds / 1000;
          if (record) measured = s;
          return (x, s);
        }
      }
      if (sw.elapsedMilliseconds > timeout * 1000) {
        throw StepFail('timeout ${timeout}s waiting for ${targets.join(' | ')} (screen: ${d.visibleTexts().where((x) => x.length > 2).take(8).join(' / ')}; ${d.focusInfo()})');
      }
      await d.pause(const Duration(milliseconds: 100));
    }
  }

  Future<void> waitGone(Target target, {double timeout = 10}) async {
    final sw = Stopwatch()..start();
    while (d.exists(target)) {
      if (sw.elapsedMilliseconds > timeout * 1000) {
        throw StepFail('timeout ${timeout}s waiting for $target to go');
      }
      await d.pause(const Duration(milliseconds: 100));
    }
    measured = sw.elapsedMilliseconds / 1000;
  }

  void must(Target target, [String? what]) {
    if (!d.exists(target)) throw StepFail('missing ${what ?? target}');
  }

  void check(bool ok, String message) {
    if (!ok) throw StepFail(message);
  }

  Future<void> tap(Target target) async {
    must(target);
    await d.activate(target);
    await pause(150);
  }

  /// Steps that only make sense with a mouse and keyboard report NOT RUN elsewhere.
  void desktopOnly(String why) {
    if (d.kind != 'desktop') throw StepNotRun('desktop only: $why (${d.kind} has its own steps)');
  }

  bool hasText(String needle) =>
      d.visibleTexts().any((s) => s.contains(needle));

  /// Opens the collapsed menu (narrow window pill, phone pill, TV side panel).
  Future<void> showMenu() async {
    bool open() => d.keysWithPrefix('menu-item-').isNotEmpty;
    if (d.kind == 'tv') {
      // The panel opens when focus moves off the left edge of the page. Items
      // exist while it opens and closes, so wait for focus to be inside it.
      for (var i = 0; i < 14; i++) {
        if (open() && d.focusWithin(k('app-sidebar-widget'))) {
          await pause(200);
          if (open()) return;
        }
        if (!open()) await d.move(Dir.left);
        await pause(300);
      }
    } else {
      if (open()) return;
      if (d.exists(k('menu-pill'))) {
        await d.activate(k('menu-pill'));
        for (var i = 0; i < 20 && !open(); i++) {
          await pause(100);
        }
        if (open()) await pause(300);
      }
    }
  }

  /// Scrolls the open sidebar `ListView` (if present) until [item] is built and
  /// inside the visible viewport.
  Future<bool> _revealMenuItem(Target item) async {
    final menuContainer = d.exists(k('menu-panel'))
        ? k('menu-panel')
        : d.exists(k('desktop-sidebar'))
            ? k('desktop-sidebar')
            : d.exists(k('app-sidebar-widget'))
                ? k('app-sidebar-widget')
                : null;
    if (await d.ensureVisible(item, within: menuContainer)) {
      return true;
    }
    if (menuContainer == null) return false;
    for (final dir in const [Dir.down, Dir.up]) {
      for (var step = 0; step < 8; step++) {
        if (d.kind == 'tv') {
          await d.move(dir);
        } else {
          await d.scroll(dir, ticks: 3, over: menuContainer);
        }
        await pause(120);
        if (d.exists(item)) {
          await d.ensureVisible(item, within: menuContainer);
          return d.exists(item);
        }
      }
    }
    return false;
  }

  /// Opens the menu and activates entry [id]. The panel animates open and
  /// closed; if it slips away between looking and pressing (as it would under
  /// a user's thumb) it is opened again.
  Future<void> pickMenuItem(String id) async {
    final item = k('menu-item-$id');
    for (var attempt = 0; attempt < 3; attempt++) {
      await showMenu();
      final visible = await _revealMenuItem(item);
      if (!visible) continue;
      try {
        await d.activate(item);
        if (d.kind != 'tv' && d.exists(k('menu-panel'))) {
          await waitGone(k('menu-panel'), timeout: 2);
        }
        final marker = destinationMarkers[id];
        if (marker != null) {
          try {
            await waitAny(marker, timeout: 6, record: false);
          } on StepFail {
            // A tap while the phone's menu was still sliding in is lost (TEST-15): try again while
            // attempts are left; after that the caller checks the page and reports what is missing.
            if (attempt < 2 && d.exists(item)) continue;
          }
        }
        return;
      } on StepFail {
        await pause(500);
      }
    }
    throw StepFail('no menu entry $id');
  }

  /// Leaves whatever is open and lands on Home (used between steps).
  Future<void> goHome() async {
    // Pushed pages keep the shell (and its menu) in the tree underneath, so
    // leave every pushed page first.
    const pushed = [
      'detail-page', 'series-detail-page', 'composed-player-screen', 'stream-opening-back',
      'play-source-providers', 'play-source-streams', 'play-source-loading', 'play-source-failed',
      'stream-row-0', 'person-page',
      // The player's own error page ("Unable to continue") after a failed open.
      'error-icon', 'player-error-overlay',
    ];
    for (var i = 0; i < 12; i++) {
      final onPage = pushed.any((x) => d.exists(k(x)));
      if (!onPage && (d.exists(k('menu-item-home')) || d.exists(k('menu-pill')))) break;
      // Every other try uses the page's own Back button, in case Esc does not
      // reach a page that holds no focus.
      if (i.isOdd && d.exists(k('top-back'))) {
        try {
          await d.activate(k('top-back'));
        } on StepFail {
          // The page closed between the check and the tap (slow Windows, TEST-07): the loop looks again.
        }
      } else {
        await d.back();
      }
      await pause(500);
    }
    await pickMenuItem('home');
    await pause(600);
    if (rawDriver case final TouchDriver touch) {
      touch.resetHomeScroll();
      await pause(150);
      return;
    }
    // Home keeps its scroll position: bring row 0 back into the built range.
    for (var i = 0; i < 4 && !d.exists(k('row-0-item-0')); i++) {
      await d.scroll(Dir.up, ticks: 12);
      await pause(400);
    }
    await pause(600);
  }

  /// Home index N of the row keyed `row-<name>` (English title in every locale), or null.
  int? rowIndexOf(String name) {
    final row = d.rectOf(k('row-$name'));
    if (row == null) return null;
    for (var n = 0; n < 12; n++) {
      final first = d.rectOf(k('row-$n-item-0'));
      if (first != null && row.contains(first.center)) return n;
    }
    return null;
  }

  /// The [index]-th poster of the Home row [name]. Rows are built lazily, so
  /// Home is scrolled down (up to 6 times) before giving up.
  Future<Target> titleIn(String name, {int index = 0}) async {
    var n = rowIndexOf(name);
    for (var i = 0; n == null && i < 6; i++) {
      await d.scroll(Dir.down, ticks: 6);
      await pause(400);
      n = rowIndexOf(name);
    }
    if (n == null) throw StepNotRun('Home has no $name row (TMDB unreachable)');
    return k('row-$n-item-$index');
  }

  /// The first poster of the Trending Movies row on Home.
  Future<Target> firstTitle() => titleIn('Trending Movies');

  /// Opens the [index]-th poster of the Home row [rowName].
  Future<void> openHomeTitle({String rowName = 'Trending Movies', int index = 0}) async {
    await goHome();
    await waitFor(k('row-0-item-0'), timeout: 15, record: false);
    final target = await titleIn(rowName, index: index);
    await waitFor(target, timeout: 15, record: false);
    await d.activate(target);
    await waitAny([
      k('detail-page'),
      k('series-detail-page'),
    ], timeout: 10, record: false);
    await pause(400);
  }
}

typedef StepList = List<JourneyStep>;

/// Runs the steps in order, never aborting on a failure.
Future<List<StepResult>> runSteps(
  JourneyContext ctx,
  StepList steps, {
  void Function(JourneyStep s)? onStart,
  void Function(StepResult r)? onResult,
}) async {
  final out = <StepResult>[];
  final verdicts = <String, Verdict>{};
  for (final s in steps) {
    onStart?.call(s);
    ctx.measured = null;
    final errorsBefore = ctx.flutterErrors.length;
    final sw = Stopwatch()..start();
    var verdict = Verdict.pass;
    var detail = '';
    final blocked = s.needs.where(
      (id) => verdicts[id] != Verdict.pass && verdicts[id] != Verdict.slow,
    );
    if (blocked.isNotEmpty) {
      verdict = Verdict.notRun;
      detail =
          'blocked: ${blocked.first} ${verdicts[blocked.first]?.name ?? 'not run'}';
    } else if (!await ctx.watch.waitForFrames()) {
      verdict = Verdict.notRun;
      detail =
          'window not drawing for ${ctx.watch.maxWait.inMinutes} min (lifecycle=${ctx.watch.lifecycle})';
    } else {
      ctx.watch.resetStep();
      try {
        detail =
            await s
                .run(ctx)
                .timeout(
                  Duration(minutes: ctx.d.kind == 'desktop' ? 4 : 14),
                  onTimeout: () => throw StepFail(
                    'step exceeded ${ctx.d.kind == 'desktop' ? 4 : 14} min',
                  ),
                ) ??
            '';
      } on StepNotRun catch (e) {
        verdict = Verdict.notRun;
        detail = e.reason;
      } on StepFail catch (e) {
        verdict = Verdict.fail;
        detail = e.message;
      } catch (e, st) {
        verdict = Verdict.fail;
        detail = 'exception: $e ${st.toString().split('\n').take(2).join(' ')}';
      }
    }
    if (detail.contains('did not attach') && ctx.rawDriver is ElementDriver) {
      // Diagnosis (android-tv r02): which PlayerScreens are mounted when the native surface never attached.
      final players = (ctx.rawDriver as ElementDriver).players;
      ctx.app.logger.info('JOURNEY ${s.id} surface did not attach: ${players.length} PlayerScreen(s) mounted, '
          'controllers ${players.map((p) => identityHashCode(p).toRadixString(16)).join(', ')}');
    }
    if (verdict != Verdict.notRun && ctx.flutterErrors.length > errorsBefore) {
      final fresh = ctx.flutterErrors.sublist(errorsBefore);
      verdict = Verdict.fail;
      detail = '${fresh.length} Flutter error(s): ${fresh.first}${detail.isEmpty ? '' : ' | $detail'}';
    }
    if ((verdict == Verdict.fail || verdict == Verdict.slow) &&
        ctx.watch.stalledMs > FrameWatch.stall.inMilliseconds) {
      detail = 'window not drawing for ${ctx.watch.stalledMs ~/ 1000} s during this step (lifecycle=${ctx.watch.lifecycle}); was: $detail';
      verdict = Verdict.notRun;
    }
    verdicts[s.id] = verdict;
    final secs = verdict == Verdict.notRun
        ? null
        : (ctx.measured ?? sw.elapsedMilliseconds / 1000);
    // Android runs on emulators (software-rendered, slower than a device) and a
    // D-pad walk presses one key per step: limits scale by the driver's factor
    // (desktop 1, tv 2.5, phone 2); the report shows the scaled limit.
    final limit = s.limitSec * ctx.d.timeFactor;
    if (verdict == Verdict.pass && limit > 0 && secs != null && secs > limit) {
      verdict = Verdict.slow;
    }
    final r = StepResult(
      id: s.id,
      section: s.section,
      title: s.title,
      action: s.action,
      expectation: s.expectation,
      limitSec: limit,
      verdict: verdict,
      seconds: secs,
      detail: detail,
    );
    out.add(r);
    onResult?.call(r);
    // A failed step may leave a dialog/page open: get back to a known place.
    // Section G steps share one playing video: a failure must not close it.
    if (verdict == Verdict.fail && s.section != 'G') {
      try {
        await ctx.goHome();
      } catch (_) {}
    }
  }
  return out;
}
