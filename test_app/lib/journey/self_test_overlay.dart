// In-app entry: a "Test" page in the sidebar. "Run all tests" runs every
// stage of the journey inside the app; while it runs, a small panel in the
// corner shows each stage going waiting -> running -> done (or failed), and at
// the end the Test page shows the stage results, the headline timings and
// where the report and the verbose log are. Launching with
// --dart-define=GENOTV_AUTORUN=<section letters> starts a run by itself.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:core/core.dart' show appLanguageSetting, settingById;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:ui/ui.dart'
    show
        AdaptiveBehavior,
        AppDestination,
        FormFactor,
        RivuletSpacing,
        topControlsTop;
import 'package:video_player/composition.dart';

import 'catalog.dart';
import 'element_driver.dart';
import 'journey_core.dart';
import 'journey_report.dart';
import 'journey_runner.dart';
import 'logging_driver.dart';
import 'rerun_list.dart';
import 'state_snapshot.dart';

/// 'tv' = D-pad remote driver, 'phone' = touch driver, 'desktop' = keyboard and mouse.
/// Unset/empty: TV builds (`app.isTv == true`, covering Android TV and Apple TV /
/// tvOS) automatically select `'tv'`; phones (iOS, Android) get `'phone'`, and
/// everything else gets `'desktop'`.
const _driverDefine = String.fromEnvironment('GENOTV_DRIVER');

/// Resolves the journey driver kind (`'tv'`, `'phone'`, or `'desktop'`).
String resolveDriverKind({
  required bool isTv,
  String driverDefine = _driverDefine,
  bool? isMobileOs,
}) {
  final explicit = driverDefine.trim();
  if (explicit.isNotEmpty) return explicit;
  if (isTv) return 'tv';
  final mobile = isMobileOs ?? (Platform.isIOS || Platform.isAndroid);
  return mobile ? 'phone' : 'desktop';
}

/// Optional comma-separated step ids (`--dart-define=GENOTV_STEPS=P35,P60`):
/// only those steps run (for re-checking a few without the whole stage).
/// Same matching as the rerun list (rerun_list.dart).
const _onlySteps = String.fromEnvironment('GENOTV_STEPS');

/// Builds the [JourneyDriver] for this device, defaulting to [TvDriver]
/// whenever [isTv] is true and [driverDefine] is unset or empty.
JourneyDriver createJourneyDriver({
  required bool isTv,
  required void Function(String) log,
  String driverDefine = _driverDefine,
  String? platformName,
  bool? isMobileOs,
}) {
  final os = platformName ?? Platform.operatingSystem;
  return switch (resolveDriverKind(
    isTv: isTv,
    driverDefine: driverDefine,
    isMobileOs: isMobileOs,
  )) {
    'tv' => TvDriver(platformName: os, log: log),
    'phone' => TouchDriver(platformName: os),
    _ => ElementDriver(platformName: os),
  };
}

enum StageState { waiting, running, done, failed }

/// One run of the journey, shared by the Test page and the progress panel.
class TestRun extends ChangeNotifier {
  TestRun(this.app, {this.autoRun = false}) {
    unawaited(_loadRerun());
  }
  final AppComposition app;

  /// This device's entries in assets/rerun.txt, and how many steps they pick.
  Set<String> rerun = {};
  int rerunCount = 0;

  Future<void> _loadRerun() async {
    final device = createJourneyDriver(
      isTv: app.isTv,
      log: app.logger.info,
    ).name;
    rerun = rerunEntries(
      await rootBundle.loadString('assets/rerun.txt'),
      device,
    );
    rerunCount = stepsFor(allSections)
        .where((s) => rerunMatches(s, rerun))
        .length;
    app.logger.info(
      'JOURNEY rerun list for $device: $rerunCount steps ${rerun.join(',')}',
    );
    notifyListeners();
  }

  /// Started by GENOTV_AUTORUN at launch (not by hand from the Test page).
  final bool autoRun;
  final _boot = Stopwatch()..start();

  bool running = false;
  final state = <String, StageState>{};
  final results = <StepResult>[];
  String current = '';
  JourneyReport? report;
  String? reportDir;
  String? logDir;
  double? bootSeconds;
  String selectionError = '';
  final selectedIds = TextEditingController();

  @override
  void dispose() {
    selectedIds.dispose();
    super.dispose();
  }

  List<StepResult> resultsOf(String section) =>
      results.where((r) => r.section == section).toList();

  /// Runs [sections]; with [only] (rerun-list entries) just the steps they match.
  Future<void> run(String sections, {Set<String>? only}) async {
    if (running) return;
    final filter =
        only ??
        (_onlySteps.isEmpty ? null : rerunEntries('all:$_onlySteps', 'all'));
    final all = stepsFor(sections);
    final picked = [
      for (final s in all)
        if (filter == null || rerunMatches(s, filter)) s,
    ];
    // A picked step's prerequisites (G steps need G0-web) run too, in suite order.
    final needed = {for (final s in picked) ...s.needs};
    final steps = [
      for (final s in all)
        if (picked.contains(s) || needed.contains(s.id)) s,
    ];
    await _execute(steps);
  }

  Future<void> _execute(List<JourneyStep> steps) async {
    running = true;
    results.clear();
    report = null;
    state
      ..clear()
      ..addAll({
        for (final (id, _) in stages)
          if (steps.any((s) => s.section == id)) id: StageState.waiting,
      });
    notifyListeners();
    final inner = createJourneyDriver(
      isTv: app.isTv,
      log: app.logger.info,
    );
    final ctx = JourneyContext(
      driver: LoggingDriver(inner, app.logger),
      app: app,
      frames: FrameRecorder(),
      watch: FrameWatch(log: app.logger.info),
    );
    // Started by hand from the Test page: Home is not on screen and the launch is long
    // over, so go Home and leave launch time unmeasured (GENOTV_AUTORUN measures it).
    final byHand = !autoRun;
    if (byHand) await ctx.goHome();
    final wait = Stopwatch()..start();
    while (!ctx.d.exists(k('row-0-item-0')) && wait.elapsed.inSeconds < 40) {
      await ctx.d.pause(const Duration(milliseconds: 50));
    }
    if (!byHand) bootSeconds ??= _boot.elapsedMilliseconds / 1000;
    ctx.shared['bootSeconds'] = bootSeconds;
    if (bootSeconds != null) {
      ctx.metrics['App start to first Home poster (s)'] = bootSeconds!
          .toStringAsFixed(2);
    }
    final logs = await app.paths.logs;
    logDir = logs.path;
    reportDir = '${logs.path}/journey';
    // The run changes settings and likes: start from the user's saved state
    // (also after an aborted run) and put it back afterwards.
    final snapshot = StateSnapshot(
      app.settingsStore,
      app.favouritesRepository,
      File('$reportDir/state_snapshot.json'),
    );
    await snapshot.restoreIfLeftOver();
    await snapshot.take();
    String? section;
    void finishSection() {
      if (section == null) return;
      final bad = resultsOf(section!).any((r) => r.verdict == Verdict.fail);
      state[section!] = bad ? StageState.failed : StageState.done;
    }

    // The desktop steps are written for the wide layout (sidebar, poster
    // hover menus), which needs a window at least 1100 wide: run fullscreen
    // through the app's own Fullscreen setting and put it back afterwards.
    final fullscreen = settingById('display.fullscreenMode');
    final wasFullscreen = app.settings.values.read<String>(fullscreen);
    final cache = settingById('streaming.cacheSizeLimit');
    final wasCache = app.settings.values.read<String>(cache);
    // The steps read English labels: run in English, put the user's language back afterwards.
    final wasLanguage = app.settings.values.read<String>(appLanguageSetting);
    await app.settings.values.write(appLanguageSetting, 'en');
    // A test step needs only a few seconds of each clip: read at most 5 s and
    // 32 MB ahead instead of the default 2 minutes, so a run downloads about
    // what it plays (the clips are on the public Cloudflare R2 bucket). Put back afterwards.
    final readAhead = settingById('playback.readAhead');
    final ramCache = settingById('playback.demuxerCacheSize');
    final wasReadAhead = app.settings.values.read<double>(readAhead);
    final wasRamCache = app.settings.values.read<double>(ramCache);
    await app.settings.values.write(readAhead, 5.0);
    await app.settings.values.write(ramCache, 32.0);
    if (ctx.d.kind == 'desktop') {
      await app.settings.values.write(fullscreen, 'Fullscreen');
      await ctx.d.pause(const Duration(milliseconds: 1500));
      app.logger.info(
        'JOURNEY desktop run fullscreen, viewport ${ctx.d.viewport}',
      );
    }
    // English and fullscreen rebuild Home (a narrow window shows a grid, not rows): wait for its rows again.
    await ctx.goHome();
    final settle = Stopwatch()..start();
    while (!ctx.d.exists(k('row-0-item-0')) && settle.elapsed.inSeconds < 40) {
      await ctx.d.pause(const Duration(milliseconds: 100));
    }
    app.logger.info(
      'JOURNEY Home ready after setup in ${settle.elapsedMilliseconds} ms, viewport ${ctx.d.viewport}',
    );
    try {
      report = await runJourney(
        ctx,
        steps,
        outDir: reportDir!,
        tag: DateTime.now().millisecondsSinceEpoch.toString(),
        onStart: (s) {
          if (s.section != section) {
            finishSection();
            section = s.section;
            state[s.section] = StageState.running;
          }
          current = '${s.id} ${s.title}';
          notifyListeners();
        },
        onResult: (r) {
          results.add(r);
          notifyListeners();
        },
      );
    } finally {
      await snapshot.restore();
    }
    finishSection();
    if (ctx.d.kind == 'desktop')
      await app.settings.values.write(fullscreen, wasFullscreen);
    await app.settings.values.write(cache, wasCache);
    await app.settings.values.write(appLanguageSetting, wasLanguage);
    await app.settings.values.write(readAhead, wasReadAhead);
    await app.settings.values.write(ramCache, wasRamCache);
    // Stages with no steps on this device (for example K on a desktop).
    state.updateAll((id, s) => s == StageState.waiting ? StageState.done : s);
    running = false;
    current = '';
    notifyListeners();
    try {
      // The last step can leave a pushed page (player, detail) over the menu (TEST-14).
      await ctx.goHome();
      await ctx.pickMenuItem('selftest');
    } on StepFail catch (e) {
      app.logger.warn('JOURNEY could not reopen the Test page: ${e.message}');
    }
  }

  Future<void> runSelected(String input) async {
    if (running) return;
    try {
      final steps = selectExactSteps(stepsFor(allSections), input);
      selectionError = '';
      notifyListeners();
      await _execute(steps);
    } on FormatException catch (error) {
      selectionError = error.message;
      notifyListeners();
    }
  }
}

class SelfTestHost extends StatefulWidget {
  const SelfTestHost({
    super.key,
    required this.composition,
    this.autoRunSections = '',
  });
  final AppComposition composition;
  final String autoRunSections;

  @override
  State<SelfTestHost> createState() => _SelfTestHostState();
}

class _SelfTestHostState extends State<SelfTestHost> {
  late final TestRun _run = TestRun(
    widget.composition,
    autoRun: widget.autoRunSections.isNotEmpty,
  );
  late final Widget _app = widget.composition.buildApp(
    logoAsset: 'assets/official_logo.png',
    extraDestinations: [
      AppDestination(
        id: 'selftest',
        label: 'Test',
        labelOf: (s) => s.localeName.startsWith('fa') ? 'آزمون' : 'Test',
        icon: Icons.science_outlined,
        activeIcon: Icons.science,
        builder: (_) => TestPage(run: _run),
      ),
    ],
  );

  @override
  void initState() {
    super.initState();
    if (widget.autoRunSections.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => unawaited(_run.run(widget.autoRunSections)),
      );
    }
  }

  @override
  void dispose() {
    _run.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final safeTop = MediaQuery.paddingOf(context).top;
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Stack(
        fit: StackFit.expand,
        children: [
          _app,
          // Never takes input: the journey drives the app underneath it.
          PositionedDirectional(
            end: 8,
            top: safeTop + 8,
            child: IgnorePointer(child: _ProgressPanel(run: _run)),
          ),
        ],
      ),
    );
  }
}

String _mark(StageState s) => switch (s) {
  StageState.waiting => '·',
  StageState.running => '▶',
  StageState.done => '✓',
  StageState.failed => '✗',
};

Color _colour(StageState s) => switch (s) {
  StageState.waiting => const Color(0xFF9E9E9E),
  StageState.running => const Color(0xFF64B5F6),
  StageState.done => const Color(0xFF81C784),
  StageState.failed => const Color(0xFFE57373),
};

/// The small corner panel shown only while a run is going.
class _ProgressPanel extends StatelessWidget {
  const _ProgressPanel({required this.run});
  final TestRun run;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: run,
    builder: (_, _) {
      if (!run.running) return const SizedBox.shrink();
      var n = 0;
      final maxWidth = math.max(
        180.0,
        math.min(300.0, MediaQuery.sizeOf(context).width - 16),
      );
      return Container(
        key: const ValueKey<String>('selftest-progress'),
        width: maxWidth,
        padding: const EdgeInsets.all(10),
        color: const Color(0xE6101010),
        child: DefaultTextStyle(
          style: const TextStyle(
            color: Color(0xFFFFFFFF),
            fontSize: 12,
            decoration: TextDecoration.none,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final (id, name) in stages)
                if (run.state[id] case final s?)
                  Text(
                    '${++n}. ${_mark(s)} $name',
                    style: TextStyle(color: _colour(s)),
                  ),
              const SizedBox(height: 6),
              Text(
                'now: ${run.current}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// The sidebar's Test page.
class TestPage extends StatelessWidget {
  const TestPage({super.key, required this.run});
  final TestRun run;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: run,
    builder: (context, _) {
      final report = run.report;
      final theme = Theme.of(context).textTheme;
      final timings = <String>[
        if (run.bootSeconds case final s?)
          'App start to first Home poster: ${s.toStringAsFixed(2)} s',
        for (final r in run.results)
          if (headlineTimings[r.id] case final label? when r.seconds != null)
            '$label: ${r.seconds!.toStringAsFixed(2)} s (${verdictLabel(r.verdict)})',
      ];
      final bad = run.results.where(
        (r) => r.verdict == Verdict.fail || r.verdict == Verdict.slow,
      );
      final isDesktop =
          AdaptiveBehavior.formFactorOf(context) == FormFactor.desktop;
      final viewPadding = MediaQuery.paddingOf(context);
      final topPadding = isDesktop
          ? 24.0
          : topControlsTop(context) +
                AdaptiveBehavior.sizesOf(context).menuPillHeight +
                RivuletSpacing.s16;
      final bottomPadding = 24.0 + viewPadding.bottom;
      final startPadding = 24.0 + viewPadding.left;
      final endPadding = 24.0 + viewPadding.right;
      var n = 0;
      return Material(
        type: MaterialType.transparency,
        child: ListView(
          key: const ValueKey<String>('selftest-page'),
          padding: EdgeInsets.fromLTRB(
            startPadding,
            topPadding,
            endPadding,
            bottomPadding,
          ),
          children: [
          Text('Device test', style: theme.headlineSmall),
          const SizedBox(height: 12),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: FilledButton.icon(
              key: const ValueKey<String>('selftest-run'),
              onPressed: run.running
                  ? null
                  : () => unawaited(run.run(allSections)),
              icon: const Icon(Icons.play_arrow),
              label: Text(run.running ? 'Running…' : 'Run all tests'),
            ),
          ),
          if (run.rerunCount > 0) ...[
            const SizedBox(height: 8),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: OutlinedButton.icon(
                key: const ValueKey<String>('selftest-rerun'),
                onPressed: run.running
                    ? null
                    : () => unawaited(run.run(allSections, only: run.rerun)),
                icon: const Icon(Icons.replay),
                label: Text('Run rerun list (${run.rerunCount})'),
              ),
            ),
          ],
          const SizedBox(height: 16),
          TextField(
            key: const ValueKey<String>('selftest-selected-ids'),
            controller: run.selectedIds,
            enabled: !run.running,
            textInputAction: TextInputAction.go,
            decoration: const InputDecoration(
              labelText: 'Test IDs',
              hintText: 'C2-movies, D3, G12-web',
              helperText: 'Comma-separated exact IDs',
            ),
            onSubmitted: (_) {
              FocusScope.of(context).unfocus();
              unawaited(run.runSelected(run.selectedIds.text));
            },
          ),
          if (run.selectionError.isNotEmpty)
            Text(
              run.selectionError,
              key: const ValueKey<String>('selftest-selection-error'),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          const SizedBox(height: 8),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: OutlinedButton.icon(
              key: const ValueKey<String>('selftest-run-selected'),
              onPressed: run.running
                  ? null
                  : () {
                      FocusScope.of(context).unfocus();
                      unawaited(run.runSelected(run.selectedIds.text));
                    },
              icon: const Icon(Icons.play_arrow),
              label: const Text('Run selected tests'),
            ),
          ),
          const SizedBox(height: 16),
          for (final (id, name) in stages)
            ListTile(
              dense: true,
              leading: Text(
                _mark(run.state[id] ?? StageState.waiting),
                style: TextStyle(
                  color: _colour(run.state[id] ?? StageState.waiting),
                  fontSize: 18,
                ),
              ),
              title: Text('${++n}. $name'),
              subtitle: Text(_summary(run.resultsOf(id), run.state[id])),
              // Tap (or OK on a remote) runs this chapter alone.
              onTap: run.running ? null : () => unawaited(run.run(id)),
            ),
          if (timings.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text('Timings', style: theme.titleMedium),
            for (final line in timings) Text(line),
          ],
          if (report != null) ...[
            const SizedBox(height: 16),
            Text(
              'PASS ${report.count(Verdict.pass)}  FAIL ${report.count(Verdict.fail)}  '
              'SLOW ${report.count(Verdict.slow)}  NOT RUN ${report.count(Verdict.notRun)}',
              style: theme.titleMedium,
            ),
            for (final r in bad)
              Text(
                '${verdictLabel(r.verdict)} ${r.id} ${r.title}: ${r.detail}',
              ),
            const SizedBox(height: 12),
            SelectableText(
              'Report: ${run.reportDir}\nVerbose log (every step and action): ${run.logDir}',
            ),
          ],
        ],
        ),
      );
    },
  );

  static String _summary(List<StepResult> rs, StageState? s) {
    if (rs.isEmpty) return s == StageState.running ? 'running…' : 'not started';
    int c(Verdict v) => rs.where((r) => r.verdict == v).length;
    final secs = rs.fold<double>(0, (t, r) => t + (r.seconds ?? 0));
    return '${c(Verdict.pass)} pass, ${c(Verdict.fail)} fail, ${c(Verdict.slow)} slow, '
        '${c(Verdict.notRun)} not run · ${secs.toStringAsFixed(1)} s';
  }
}
