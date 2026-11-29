import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

void main() {
  final report = CapabilityReport(
    hardwareDecode: false,
    decoders: [],
    hdrOutput: false,
    hdrFormats: [],
    displayModeSwitching: false,
    audioPassthrough: false,
    passthroughFormats: [],
    diagnostics: {},
  );
  testWidgets(
    'restart notice and existing copy action export actual crash stack',
    (tester) async {
      String? copied;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppStrings.localizationsDelegates,
          supportedLocales: AppStrings.supportedLocales,
          theme: AppTheme.dark(tv: false),
          home: DiagnosticsScreen(
            report: report,
            previousCrash: true,
            crashLogText: () => 'native fatal signal 6\nstack 0x1234',
            copyText: (text) async => copied = text,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('previous-crash-notice')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('copy-diagnostics')));
      await tester.pumpAndSettle();
      expect(copied, contains('native fatal signal 6'));
      expect(copied, contains('stack 0x1234'));
      expect(copied, contains('hardwareDecode: false'));
    },
  );
  testWidgets('fresh start has no unexpected-close notice', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppStrings.localizationsDelegates,
        supportedLocales: AppStrings.supportedLocales,
        theme: AppTheme.dark(tv: false),
        home: DiagnosticsScreen(report: report),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('previous-crash-notice')), findsNothing);
  });

  testWidgets('export result goes under an intact title; log size shows after clear', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var bytes = (1.2 * 1024 * 1024).round();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppStrings.localizationsDelegates,
        supportedLocales: AppStrings.supportedLocales,
        theme: AppTheme.dark(tv: false),
        home: DiagnosticsScreen(
          report: report,
          onExportLogs: (_) async =>
              '/var/mobile/Containers/Data/Application/AAAAAAAA-BBBB/Documents/genotv_log_0.2.2-5_20261102-174838.txt',
          onClearLogs: () async => bytes = 0,
          logSizeBytes: () => bytes,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('log-size')),
        matching: find.text('1.2 MB'),
      ),
      findsOneWidget,
    );
    await tester.ensureVisible(find.byKey(const ValueKey('export-logs')));
    await tester.tap(find.byKey(const ValueKey('export-logs')));
    await tester.pumpAndSettle(const Duration(seconds: 5));
    final title = find.descendant(
      of: find.byKey(const ValueKey('export-logs')),
      matching: find.text('Export logs'),
    );
    expect(title, findsOneWidget);
    // One line: a wrapped one-letter-per-line title would be many lines tall.
    expect(tester.getSize(title).height, lessThan(30));
    await tester.tap(find.byKey(const ValueKey('clear-logs')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('confirm-ok')));
    await tester.pumpAndSettle(const Duration(seconds: 5));
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('log-size')),
        matching: find.text('0 B'),
      ),
      findsOneWidget,
    );
  });
}
