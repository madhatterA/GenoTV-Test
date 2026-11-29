import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/settings_shell_host.dart';

void main() {
  final credit = find.byKey(const ValueKey<String>('tmdb-credit'));

  testWidgets('Settings shows the TMDB notice on the root page, not on a section', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpSettings(tester, AppSettings(MemorySettingsStore()));
    await tester.ensureVisible(credit);
    expect(find.text('Credits'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('tmdb-credit-logo')), findsOneWidget);
    expect(
      find.text('This product uses the TMDB API but is not endorsed or certified by TMDB.'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey<String>('section-languages')));
    await tester.pumpAndSettle();
    expect(credit, findsNothing);
  });

  testWidgets('the notice is in Farsi too', (tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('fa'),
        localizationsDelegates: AppStrings.localizationsDelegates,
        supportedLocales: AppStrings.supportedLocales,
        theme: AppTheme.dark(tv: false),
        home: SettingsScreen(
          settings: AppSettings(MemorySettingsStore()),
          capabilities: settingsTestReport(),
          available: const {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('TMDB تأیید یا گواهی نشده است'), findsOneWidget);
  });
}
