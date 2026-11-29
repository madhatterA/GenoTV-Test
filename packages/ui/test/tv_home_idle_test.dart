import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/fixture_artwork.dart';

// Part 01 p02: an idle TV Home with the hero visible schedules no frames.
void main() {
  testWidgets('idle TV Home with hero schedules no frames', (tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);
    final resolver = await loadFixtureArtworkResolver(tester);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppStrings.localizationsDelegates,
        supportedLocales: AppStrings.supportedLocales,
        theme: AppTheme.dark(tv: true),
        home: AdaptiveBehavior(
          capabilities: const PlatformCapabilities.directionalPad(),
          child: ArtworkResolverScope(
            resolver: resolver,
            child: Scaffold(
              body: HomeScreen(
                viewModel: HomeViewModel(rows: fixtureHomeRows()),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle(const Duration(seconds: 1), EnginePhase.sendSemanticsUpdate, const Duration(seconds: 10));
    expect(find.byKey(const ValueKey<String>('hero-backdrop-band')), findsOneWidget);
    expect(tester.binding.hasScheduledFrame, isFalse);
    await tester.pump(const Duration(seconds: 10));
    expect(tester.binding.hasScheduledFrame, isFalse);
  });
}
