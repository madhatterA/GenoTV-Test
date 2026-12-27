import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/settings_shell_host.dart';

final _now = DateTime.utc(2026, 11, 15, 12);

List<UiRouteTarget> _targets() => [
  UiRouteTarget(
    id: 'meta',
    rows: [
      UiRouteRow(
        label: 'direct',
        result: UiRouteResult.working,
        ms: 212,
        checkedAt: _now.subtract(const Duration(minutes: 2)),
        inUse: true,
      ),
      UiRouteRow(
        label: 'proxy',
        result: UiRouteResult.blocked,
        checkedAt: _now.subtract(const Duration(minutes: 2)),
      ),
    ],
  ),
  UiRouteTarget(
    id: 'img',
    rows: [
      UiRouteRow(
        label: 'wsrv.nl',
        result: UiRouteResult.wrongAnswer,
        checkedAt: _now.subtract(const Duration(hours: 3)),
      ),
    ],
  ),
  const UiRouteTarget(
    id: 'knaben.org',
    name: 'Torrents',
    rows: [UiRouteRow(label: 'direct', result: UiRouteResult.untested)],
  ),
];

Widget _app(Widget home, {bool tv = false}) => MaterialApp(
  localizationsDelegates: AppStrings.localizationsDelegates,
  supportedLocales: AppStrings.supportedLocales,
  theme: AppTheme.dark(tv: tv),
  home: AdaptiveBehavior(
    capabilities: PlatformCapabilities(isTv: tv),
    child: home,
  ),
);

void main() {
  for (final (name, size, tv) in [
    ('phone', const Size(400, 800), false),
    ('desktop', const Size(1280, 800), false),
    ('tv', const Size(1920, 1080), true),
  ]) {
    testWidgets('page shows targets, routes, results and the one in use ($name)', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        _app(NetworkRoutesScreen(load: _targets, onTestAgain: () async {}, now: () => _now), tv: tv),
      );
      await tester.pumpAndSettle();
      expect(find.text('Our database'), findsOneWidget);
      expect(find.text('Pictures'), findsOneWidget);
      expect(find.text('Torrents'), findsOneWidget);
      expect(find.text('Working · 212 ms · 2 min ago'), findsOneWidget);
      expect(find.text('Blocked · 2 min ago'), findsOneWidget);
      expect(find.text('Wrong answer · 3 h ago'), findsOneWidget);
      expect(find.text('Not tested'), findsOneWidget);
      expect(find.text('In use'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Test again starts a run, shows Testing, then the new results', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final run = ChangeNotifier();
    addTearDown(run.dispose);
    var results = _targets();
    var runs = 0;
    await tester.pumpWidget(
      _app(
        NetworkRoutesScreen(
          load: () => results,
          changes: run,
          now: () => _now,
          onTestAgain: () async {
            runs++;
            await Future<void>.delayed(const Duration(milliseconds: 10));
            results = [
              UiRouteTarget(
                id: 'meta',
                rows: [UiRouteRow(label: 'direct', result: UiRouteResult.noAnswer, checkedAt: _now)],
              ),
            ];
            // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
            run.notifyListeners();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('routes-test-again')));
    await tester.pump();
    expect(find.text('Testing...'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle();
    expect(runs, 1);
    expect(find.text('Test again'), findsOneWidget);
    expect(find.text('No answer · just now'), findsOneWidget);
    expect(find.text('Pictures'), findsNothing);
  });

  testWidgets('Copy results puts every route on the clipboard', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    String? copied;
    await tester.pumpWidget(
      _app(
        NetworkRoutesScreen(
          load: _targets,
          onTestAgain: () async {},
          now: () => _now,
          copyText: (text) async => copied = text,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('routes-copy')));
    await tester.pumpAndSettle(const Duration(seconds: 4));
    expect(copied, contains('Our database'));
    expect(copied, contains('  Direct: Working · 212 ms · 2 min ago *'));
    expect(copied, contains('  wsrv.nl: Wrong answer · 3 h ago'));
  });

  testWidgets('Farsi strings load', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('fa'),
        localizationsDelegates: AppStrings.localizationsDelegates,
        supportedLocales: AppStrings.supportedLocales,
        theme: AppTheme.dark(tv: false),
        home: NetworkRoutesScreen(load: _targets, onTestAgain: () async {}, now: () => _now),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('مسیرهای شبکه'), findsOneWidget);
    expect(find.text('آزمایش دوباره'), findsOneWidget);
  });

  testWidgets('the row sits in Settings > Advanced, and only with Advanced on', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final off = AppSettings(MemorySettingsStore());
    await pumpSettings(
      tester,
      off,
      available: SettingCapability.values.toSet(),
      networkRoutesPage: (_) => NetworkRoutesScreen(load: _targets, onTestAgain: () async {}),
    );
    expect(find.byKey(const ValueKey<String>('section-advanced')), findsNothing);
    expect(find.text('Network routes'), findsNothing);

    final on = AppSettings(MemorySettingsStore());
    await on.setShowAdvanced(true);
    await pumpSettings(
      tester,
      on,
      available: SettingCapability.values.toSet(),
      networkRoutesPage: (_) => NetworkRoutesScreen(load: _targets, onTestAgain: () async {}),
    );
    await tester.tap(find.byKey(const ValueKey<String>('section-advanced')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('section-network-routes')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('routes-test-again')), findsOneWidget);
  });

  testWidgets('proxy and directProxy use distinct labels in en and fa', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    List<UiRouteTarget> loadProxyTargets() => const [
      UiRouteTarget(
        id: 'interface.30nama.com',
        name: '30nama',
        rows: [
          UiRouteRow(label: 'direct', result: UiRouteResult.working),
          UiRouteRow(label: 'proxy', result: UiRouteResult.working),
          UiRouteRow(label: 'directProxy', result: UiRouteResult.untested),
        ],
      ),
    ];

    await tester.pumpWidget(
      _app(
        NetworkRoutesScreen(load: loadProxyTargets, onTestAgain: () async {}),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Direct'), findsOneWidget);
    expect(find.text('Backup proxy (Cloudflare)'), findsOneWidget);
    expect(find.text('Backup proxy (Direct)'), findsOneWidget);

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('fa'),
        localizationsDelegates: AppStrings.localizationsDelegates,
        supportedLocales: AppStrings.supportedLocales,
        theme: AppTheme.dark(tv: false),
        home: NetworkRoutesScreen(
          load: loadProxyTargets,
          onTestAgain: () async {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('مستقیم'), findsOneWidget);
    expect(find.text('پروکسی پشتیبان (کلودفلر)'), findsOneWidget);
    expect(find.text('پروکسی پشتیبان (مستقیم)'), findsOneWidget);
    expect(find.text('از طریق پروکسی پشتیبان'), findsNothing);
  });
}
