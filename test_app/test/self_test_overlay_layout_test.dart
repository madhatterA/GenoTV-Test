import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:genotv_test/journey/journey_report.dart';
import 'package:genotv_test/journey/self_test_overlay.dart';
import 'package:ui/ui.dart';
import 'package:video_player/composition.dart';

class _StubTestRun extends ChangeNotifier implements TestRun {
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
  for (final scenario in <(String, Size, TextDirection, FakeViewPadding)>[
    (
      '360x800 Android phone LTR',
      const Size(360, 800),
      TextDirection.ltr,
      const FakeViewPadding(top: 28, bottom: 16),
    ),
    (
      '360x800 Android phone RTL',
      const Size(360, 800),
      TextDirection.rtl,
      const FakeViewPadding(top: 28, bottom: 16),
    ),
    (
      '320x640 narrow phone LTR zero status bar',
      const Size(320, 640),
      TextDirection.ltr,
      FakeViewPadding.zero,
    ),
  ]) {
    testWidgets(
      'S24: floating Test menu pill does not overlap Run all tests on ${scenario.$1}',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        try {
          tester.view.physicalSize = scenario.$2;
          tester.view.devicePixelRatio = 1.0;
          tester.view.padding = scenario.$4;
          addTearDown(tester.view.reset);

          final run = _StubTestRun();
          addTearDown(run.dispose);

          await tester.pumpWidget(
            MaterialApp(
              localizationsDelegates: const [AppStrings.delegate],
              theme: AppTheme.dark(tv: false),
              builder: (_, child) => Directionality(
                textDirection: scenario.$3,
                child: AdaptiveBehavior(
                  capabilities: const PlatformCapabilities.touch(),
                  child: child!,
                ),
              ),
              home: AppShell(
                activeId: 'selftest',
                destinations: <AppDestination>[
                  AppDestination(
                    id: 'selftest',
                    label: 'Test',
                    icon: Icons.science_outlined,
                    activeIcon: Icons.science,
                    builder: (_) => TestPage(run: run),
                  ),
                ],
              ),
            ),
          );
          await tester.pumpAndSettle();

          final pillRect = tester.getRect(
            find.byKey(const ValueKey<String>('menu-pill')),
          );
          final runAllRect = tester.getRect(
            find.byKey(const ValueKey<String>('selftest-run')),
          );
          expect(
            pillRect.overlaps(runAllRect),
            isFalse,
            reason:
                'menu-pill ($pillRect) must not overlap selftest-run ($runAllRect)',
          );
          expect(runAllRect.top, greaterThanOrEqualTo(pillRect.bottom));
          expect(tester.takeException(), isNull);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  }
}
