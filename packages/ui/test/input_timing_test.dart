import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

void main() {
  tearDown(() {
    verboseLoggingRuntime = false;
    InputTiming.logger = null;
  });

  testWidgets(
    'tap logs touch, didPush, first frame; silent when Verbose is off',
    (tester) async {
      final log = MemoryLogger();
      InputTiming.logger = log;
      verboseLoggingRuntime = true;
      await tester.pumpWidget(
        MaterialApp(
          navigatorObservers: <NavigatorObserver>[InputTimingObserver()],
          builder: (_, child) => TouchLog(child: child!),
          home: Builder(
            builder: (context) => GestureDetector(
              behavior: HitTestBehavior.opaque,
              key: const ValueKey<String>('title-card-x'),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  settings: const RouteSettings(name: 'TitlePage'),
                  builder: (_) => const SizedBox(),
                ),
              ),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey<String>('title-card-x')));
      await tester.pumpAndSettle();
      final lines = [for (final r in log.records) r.message];
      final order = [
        lines.indexWhere(
          (l) =>
              l.startsWith('touch down #1') &&
              l.contains('target=title-card-x'),
        ),
        lines.indexWhere(
          (l) => l.startsWith('didPush TitlePage since input #1: +'),
        ),
        lines.indexWhere((l) => l.startsWith('first frame TitlePage +')),
      ];
      expect(order, everyElement(isNonNegative), reason: '$lines');
      expect(order, orderedEquals([...order]..sort()));

      verboseLoggingRuntime = false;
      final before = log.records.length;
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(log.records.length, before);
    },
  );

  testWidgets('every push and pop bumps NavigationEpoch', (tester) async {
    final navigatorKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigatorKey,
        navigatorObservers: <NavigatorObserver>[InputTimingObserver()],
        home: const SizedBox(),
      ),
    );
    final before = NavigationEpoch.value;
    navigatorKey.currentState!.push(
      MaterialPageRoute<void>(builder: (_) => const SizedBox()),
    );
    await tester.pumpAndSettle();
    navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    expect(NavigationEpoch.value, before + 2);
  });

  group('perf lines (SPEED_PLAN P0)', () {
    final lines = InputTiming.perfLines;
    setUp(lines.clear);

    test('the line is `perf <flow>.<mark> <ms>`', () {
      expect(InputTiming.perfLine('title', 'pushed', 123), 'perf title.pushed 123');
    });

    test('a mark logs once per begin, only after a begin; a new begin counts again', () async {
      InputTiming.flowMark('never', 'x');
      InputTiming.flowBegin('search');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      InputTiming.flowMark('search', 'results');
      InputTiming.flowMark('search', 'results');
      expect(lines, hasLength(1));
      final ms = int.parse(lines.single.split(' ').last);
      expect(lines.single, startsWith('perf search.results '));
      expect(ms, greaterThanOrEqualTo(15));
      InputTiming.flowBegin('search');
      InputTiming.flowMark('search', 'results');
      expect(lines, hasLength(2));
    });

    test('the poster summary lists only the slowest 5% and the count, then clears', () {
      expect(InputTiming.logPosterSummary(), isNull);
      for (var i = 1; i <= 100; i++) {
        InputTiming.posterDone(i, bytes: 10);
      }
      expect(InputTiming.logPosterSummary(), 'perf poster.slowest5pct 100,99,98,97,96 count=100 bytes=1000');
      expect(lines, ['perf poster.slowest5pct 100,99,98,97,96 count=100 bytes=1000']);
      expect(InputTiming.logPosterSummary(), isNull);
    });

    test('lines reach the verbose log too, only while Verbose is on', () {
      final log = MemoryLogger();
      InputTiming.logger = log;
      verboseLoggingRuntime = true;
      InputTiming.flowBegin('grid');
      InputTiming.flowMark('grid', 'first_page');
      verboseLoggingRuntime = false;
      InputTiming.flowBegin('grid');
      InputTiming.flowMark('grid', 'first_page');
      expect([for (final r in log.records) r.message], [startsWith('perf grid.first_page ')]);
    });
  });
}
