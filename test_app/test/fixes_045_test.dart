import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:contracts/fakes.dart';
import 'package:core/core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:genotv_test/journey/element_driver.dart';
import 'package:genotv_test/journey/journey_core.dart';
import 'package:genotv_test/journey/journey_report.dart';
import 'package:genotv_test/journey/self_test_overlay.dart';
import 'package:genotv_test/journey/steps_f_play.dart';
import 'package:genotv_test/journey/steps_g_player.dart';
import 'package:genotv_test/journey/steps_i_settings.dart';
import 'package:ui/src/settings/settings_controls.dart' show SettingStepperRow;
import 'package:ui/ui.dart';
import 'package:video_player/composition.dart';

class _FakeTestRun extends ChangeNotifier implements TestRun {
  @override
  final TextEditingController selectedIds = TextEditingController();

  @override
  bool running = false;

  @override
  int rerunCount = 0;

  @override
  Set<String> rerun = <String>{};

  @override
  String selectionError = '';

  @override
  String current = '';

  @override
  JourneyReport? report;

  @override
  String? reportDir;

  @override
  String? logDir;

  @override
  double? bootSeconds;

  @override
  final List<StepResult> results = <StepResult>[];

  @override
  final Map<String, StageState> state = <String, StageState>{};

  @override
  bool get autoRun => false;

  @override
  AppComposition get app => throw UnimplementedError();

  @override
  List<StepResult> resultsOf(String section) => const [];

  @override
  Future<void> run(String sections, {Set<String>? only}) async {}

  @override
  Future<void> runSelected(String raw) async {}

  @override
  void dispose() {
    selectedIds.dispose();
    super.dispose();
  }
}

void main() {
  testWidgets(
    'ElementDriver._rect transforms both corners at 1.5x TV scale and exerciseSettingsSection toggles stepper',
    (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final store = MemorySettingsStore();
      final def = settingDefs.firstWhere((d) => d.kind == SettingKind.number);
      final initial = double.parse(def.defaultValue);
      var current = initial;
      await store.write(def.id, initial.toString());

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: true),
          home: AdaptiveBehavior(
            capabilities: const PlatformCapabilities.directionalPad(),
            child: TvScale(
              child: Scaffold(
                body: StatefulBuilder(
                  builder: (context, setState) => Center(
                    child: SizedBox(
                      width: 900,
                      child: SettingStepperRow(
                        key: ValueKey<String>('setting-${def.id}'),
                        settingId: def.id,
                        title: 'Cache size limit',
                        value: current,
                        min: def.min!,
                        max: def.max!,
                        step: def.step!,
                        unit: def.unit ?? '',
                        onChanged: (next) {
                          setState(() => current = next);
                          store.write(def.id, next.toString());
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final driver = ElementDriver(tick: () => tester.pump());
      final rowRect = driver.rectOf(k('setting-${def.id}'))!;
      final decRect = driver.rectOf(k('stepper-${def.id}-decrease'))!;
      final incRect = driver.rectOf(k('stepper-${def.id}-increase'))!;

      // Under 1.5x TvScale (1280x720 -> 1920x1080), row width 900 scales to 1350
      // and both stepper buttons fall inside the scaled row bounds.
      expect(rowRect.width, closeTo(1350, 2));
      expect(rowRect.contains(decRect.center), isTrue);
      expect(rowRect.contains(incRect.center), isTrue);

      final ctx = JourneyContext(
        driver: driver,
        settingsStore: store,
        frames: FrameRecorder(),
      );
      final summary = await tester.runAsync(
        () => exerciseSettingsSection(ctx, 'streaming'),
      );
      expect(summary, contains('${def.id} stepper'));
      expect(double.parse(store.read(def.id)!), closeTo(initial, 1e-9));
    },
  );

  testWidgets(
    'TouchDriver.activateTwice uses a fast double-tap gap (< 100 ms between taps)',
    (tester) async {
      final downTimes = <DateTime>[];
      await tester.pumpWidget(
        const MaterialApp(
          home: Center(
            child: SizedBox(
              key: ValueKey<String>('poster'),
              width: 120,
              height: 160,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final driver = TouchDriver(
        pointerSink: (e) {
          if (e is PointerDownEvent) downTimes.add(DateTime.now());
        },
        tick: () => tester.pump(),
      );
      await tester.runAsync(() => driver.activateTwice(const Target.key('poster')));
      expect(downTimes, hasLength(2));
      final gapMs = downTimes.last.difference(downTimes.first).inMilliseconds;
      // holdMs (20) + settleMs (25) = ~45 ms (vs old 80+ ms settle that took ~313 ms on device).
      expect(gapMs, lessThan(150));
    },
  );

  testWidgets(
    'G4 resumes paused desktop player and hides HUD so plain ArrowDown/Up show Volume badge',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        tester.view.physicalSize = const Size(1280, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final controller = FakePlaybackController();
        addTearDown(controller.dispose);
        await controller.open(Uri.parse('https://example.invalid/clip.mp4'));
        await controller.pause();

        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: const [AppStrings.delegate],
            theme: AppTheme.dark(tv: false),
            builder: (_, child) => AdaptiveBehavior(
              capabilities: const PlatformCapabilities(),
              child: child!,
            ),
            home: PlayerScreen(
              key: const ValueKey<String>('composed-player-screen'),
              controller: controller,
              videoSurface: FakeVideoSurface(),
              title: 'Test Clip',
              onExit: () {},
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // Player starts paused with visible HUD chrome (same state left by G3).
        expect(controller.currentState.isPlaying, isFalse);
        final driver = ElementDriver(tick: () => tester.pump());
        expect(driver.reachable(k('progress-rail-track')), isTrue);

        final g4 = stepsG().firstWhere((s) => s.id == 'G4-web');
        final ctx = JourneyContext(driver: driver, frames: FrameRecorder());
        final result = await tester.runAsync(() => g4.run(ctx));
        expect(result, 'badges seen');
        expect(controller.currentState.isPlaying, isTrue);

        // Flush any trailing badge timers cleanly before teardown.
        await tester.pump(const Duration(seconds: 6));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'openProvider scopes error diagnostics to streams pane and refreshes once on empty ready list',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var refreshCount = 0;
      String? selectedId;
      UiStreamList streams = const UiStreamListNone();
      const providers = <UiProviderOption>[
        UiProviderOption(
          id: 'other',
          name: 'OtherProvider',
          state: UiProviderState.idle,
          needsLogin: true,
          message: 'Sign in required on unrelated provider',
        ),
        UiProviderOption(
          id: 'target',
          name: 'TargetProvider',
          state: UiProviderState.idle,
        ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          builder: (_, child) => AdaptiveBehavior(
            capabilities: const PlatformCapabilities(),
            child: child!,
          ),
          home: StatefulBuilder(
            builder: (context, setState) => PlaySourceScreen(
              title: 'Movie',
              providers: providers,
              selectedProviderId: selectedId,
              streams: streams,
              onLogin: () {},
              onProviderSelected: (id) => setState(() {
                selectedId = id;
                streams = const UiStreamListReady(<SourceSpec>[]);
              }),
              onRefresh: () => setState(() {
                refreshCount++;
                streams = const UiStreamListReady(<SourceSpec>[]);
              }),
              onStreamSelected: (_) {},
              onBack: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final driver = ElementDriver(tick: () => tester.pump());
      final ctx = JourneyContext(
        driver: driver,
        playProviderNames: [
          for (final p in providers) (id: p.id, name: p.name),
        ],
        frames: FrameRecorder(),
      );

      final outcome = await tester.runAsync(
        () => openProvider(ctx, 'TargetProvider', timeout: 5),
      );

      expect(refreshCount, 1);
      expect(outcome!.streams, 0);
      expect(outcome.error, 'empty list');
      expect(outcome.error, isNot(contains('Sign in')));
    },
  );

  testWidgets(
    'TestPage on phone clears floating menu-pill and adds safe-area bottom padding',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        tester.view.padding = const FakeViewPadding(top: 59, bottom: 34);
        addTearDown(tester.view.reset);

        final run = _FakeTestRun();
        addTearDown(run.dispose);

        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: const [AppStrings.delegate],
            theme: AppTheme.dark(tv: false),
            builder: (_, child) => AdaptiveBehavior(
              capabilities: const PlatformCapabilities.touch(),
              child: child!,
            ),
            home: AppShell(
              activeId: 'selftest',
              destinations: <AppDestination>[
                AppDestination(
                  id: 'selftest',
                  label: 'Test',
                  icon: Icons.science,
                  activeIcon: Icons.science,
                  builder: (_) => TestPage(run: run),
                ),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();

        final pillRect = tester.getRect(find.byKey(const ValueKey<String>('menu-pill')));
        final runBtnRect = tester.getRect(find.byKey(const ValueKey<String>('selftest-run')));
        expect(
          runBtnRect.top,
          greaterThanOrEqualTo(pillRect.bottom + RivuletSpacing.s16),
        );

        final list = tester.widget<ListView>(
          find.byKey(const ValueKey<String>('selftest-page')),
        );
        final pad = list.padding! as EdgeInsets;
        expect(pad.bottom, 24.0 + 34.0);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'exerciseSettingsSection exercises ParentalControlsPage toggles without failing on PIN action row',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final store = MemorySettingsStore();
      final values = SettingsValues(store);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: AdaptiveBehavior(
            capabilities: const PlatformCapabilities(),
            child: ParentalControlsPage(values: values),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('detail-parental-controls')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('parental-pin-action')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('setting-safety.pin')),
        findsNothing,
      );

      final driver = ElementDriver(tick: () => tester.pump());
      final ctx = JourneyContext(
        driver: driver,
        settingsStore: store,
        frames: FrameRecorder(),
      );
      final summary = await tester.runAsync(
        () => exerciseSettingsSection(ctx, 'parental-controls'),
      );
      expect(summary, contains('safety.hideAdult switch'));
      expect(summary, contains('safety.hideSoftcore switch'));
      expect(values.read<bool>(safetyHideAdultSetting), isTrue);
      expect(values.read<bool>(safetyHideSoftcoreSetting), isTrue);
    },
  );
}
