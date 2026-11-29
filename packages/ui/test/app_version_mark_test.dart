import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'package:core/core.dart';

import 'support/settings_shell_host.dart';
import 'support/surface_size.dart';

void main() {
  test('format: v<version> (<build>)', () {
    expect(formatAppVersion('0.2.1+3'), 'v0.2.1 (3)');
    expect(formatAppVersion('1.0.0'), 'v1.0.0');
  });

  Widget app({String? version, Locale? locale}) => MaterialApp(
    locale: locale,
    supportedLocales: const [Locale('en'), Locale('fa')],
    localizationsDelegates: AppStrings.localizationsDelegates,
    theme: AppTheme.dark(tv: false),
    home: AppShell(
      sidebarMinWindow: double.infinity,
      appVersion: version,
      activeId: 'home',
      destinations: [
        AppDestination(
          id: 'home',
          label: 'Home',
          icon: Icons.home,
          builder: (_) => const Scaffold(),
        ),
        AppDestination(
          id: 'settings',
          label: 'Settings',
          icon: Icons.settings,
          builder: (_) => const Scaffold(),
        ),
      ],
    ),
  );

  testWidgets('the open side bar shows a low-opacity version footer, LTR, above the safe area', (tester) async {
    await setLogicalSize(tester, const Size(400, 800));
    tester.view.padding = const FakeViewPadding(bottom: 48);
    addTearDown(tester.view.resetPadding);
    await tester.pumpWidget(app(version: '0.2.1+3', locale: const Locale('fa')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('menu-pill')));
    await tester.pumpAndSettle();
    final mark = find.byKey(const ValueKey('app-version-mark'));
    expect(mark, findsOneWidget);
    expect(find.text('v0.2.1 (3)'), findsOneWidget);
    expect(Directionality.of(tester.element(mark)), TextDirection.ltr);
    expect(tester.widget<Opacity>(find.ancestor(of: mark, matching: find.byType(Opacity)).first).opacity, lessThan(0.7));
    expect(tester.getRect(mark).bottom, lessThanOrEqualTo(800 - 48));
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/app_version_sidebar_400x800.png'));
  });

  testWidgets('no version, no mark', (tester) async {
    await setLogicalSize(tester, const Size(400, 800));
    await tester.pumpWidget(app());
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('menu-pill')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('app-version-mark')), findsNothing);
  });

  testWidgets('Settings ends with the version footer', (tester) async {
    await setLogicalSize(tester, const Size(400, 800));
    await pumpSettings(tester, AppSettings(MemorySettingsStore()));
    // pumpSettings has no shell; provide the scope the shell would.
    await tester.pumpWidget(
      AppVersionScope(
        version: '0.2.1+3',
        child: MaterialApp(
          localizationsDelegates: AppStrings.localizationsDelegates,
          theme: AppTheme.dark(tv: false),
          home: SettingsScreen(
            settings: AppSettings(MemorySettingsStore()),
            capabilities: settingsTestReport(),
            available: const {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.drag(find.byKey(const ValueKey('settings-root-scroll')), const Offset(0, -3000));
    await tester.pumpAndSettle();
    expect(find.text('v0.2.1 (3)'), findsOneWidget);
  });
}
