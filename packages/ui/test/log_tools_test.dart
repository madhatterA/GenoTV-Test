import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:contracts/contracts.dart';
import 'package:ui/src/settings/diagnostics_screen.dart';
import 'package:ui/src/settings/log_view_screen.dart';
import 'package:ui/src/settings/settings_controls.dart';
import 'package:ui/ui.dart';

Widget _app(Widget home, {Locale? locale}) => MaterialApp(
  locale: locale,
  supportedLocales: const [Locale('en'), Locale('fa')],
  localizationsDelegates: AppStrings.localizationsDelegates,
  theme: AppTheme.dark(tv: false),
  home: home,
);

void main() {
  _logToolsTests();
  testWidgets('View logs: monospace, left to right even in Persian', (tester) async {
    tester.view.physicalSize = const Size(900, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _app(
        LogViewScreen(load: () async => ['2026 INFO app: first', '2026 DEBUG app: second']),
        locale: const Locale('fa'),
      ),
    );
    await tester.pumpAndSettle();
    final line = find.text('2026 INFO app: first');
    expect(line, findsOneWidget);
    expect(tester.widget<Text>(line).style!.fontFamily, 'monospace');
    expect(Directionality.of(tester.element(line)), TextDirection.ltr);
  });

  testWidgets('View logs ends with the device info block', (tester) async {
    tester.view.physicalSize = const Size(900, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _app(
        LogViewScreen(
          load: () async => ['a line'],
          deviceInfo: () => 'appVersion: 0.2.1+3\nos: ios',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('=== Device info ==='), findsOneWidget);
    expect(find.text('appVersion: 0.2.1+3'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('os: ios')).dy,
      greaterThan(tester.getTopLeft(find.text('a line')).dy),
    );
  });

  testWidgets('empty log says so', (tester) async {
    await tester.pumpWidget(_app(LogViewScreen(load: () async => const [])));
    await tester.pumpAndSettle();
    expect(find.textContaining('No log lines yet'), findsOneWidget);
  });

  testWidgets('Clear logs asks first; Cancel clears nothing, confirm clears', (tester) async {
    tester.view.physicalSize = const Size(900, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var cleared = 0;
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: SettingActionRow(
            title: 'Clear logs',
            confirm: 'Delete all?',
            run: () async {
              cleared++;
              return 'done';
            },
          ),
        ),
      ),
    );
    await tester.tap(find.text('Clear logs'));
    await tester.pumpAndSettle();
    expect(find.text('Delete all?'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('confirm-cancel')));
    await tester.pumpAndSettle();
    expect(cleared, 0);
    await tester.tap(find.text('Clear logs'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('confirm-ok')));
    await tester.pumpAndSettle();
    expect(cleared, 1);
    expect(find.text('done'), findsOneWidget);
  });
}

void _logToolsTests() {
  testWidgets('Diagnostics shows View/Export/Clear logs without Advanced', (tester) async {
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _app(
        DiagnosticsScreen(
          report: CapabilityReport(
            hardwareDecode: false,
            decoders: [],
            hdrOutput: false,
            hdrFormats: [],
            displayModeSwitching: false,
            audioPassthrough: false,
            passthroughFormats: [],
            diagnostics: {},
          ),
          readLogTail: () async => ['x'],
          onExportLogs: (_) async => '/tmp/x.log',
          onClearLogs: () async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('view-logs')), findsOneWidget);
    expect(find.byKey(const ValueKey('export-logs')), findsOneWidget);
    expect(find.byKey(const ValueKey('clear-logs')), findsOneWidget);
  });

  testWidgets('the log viewer export button calls onExport with the device info', (tester) async {
    tester.view.physicalSize = const Size(900, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    String? got;
    await tester.pumpWidget(
      _app(
        LogViewScreen(
          load: () async => ['a'],
          deviceInfo: () => 'os: test',
          onExport: (info) async {
            got = info;
            return '/dl/log.txt';
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('log-view-export')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(got, 'os: test');
    expect(find.textContaining('/dl/log.txt'), findsOneWidget);
    await tester.pumpAndSettle(const Duration(seconds: 6));
  });
}
