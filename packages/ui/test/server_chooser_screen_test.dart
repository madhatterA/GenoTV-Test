import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

void main() {
  testWidgets(
    'ServerChooserScreen renders 3 servers with health tags and preserves screen on player back',
    (tester) async {
      final source = SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('https://danny.robert-altman.com/dln/tok/1/2/movie.mkv?lc='),
        quality: '1080p',
        expectedBytes: 2400000000,
        label: 'Dubbed',
        cacheKey: 'dlrooz:1:2',
        serverVariants: [
          ServerVariant(
            id: 'de',
            label: 'Germany Server',
            role: 'Primary',
            uri: Uri.parse('https://danny.robert-altman.com/dln/tok/1/2/movie.mkv?lc='),
          ),
          ServerVariant(
            id: 'nl',
            label: 'Netherlands Server',
            role: 'Relay',
            uri: Uri.parse('https://danny.robert-altman.com/dln/tok/1/2/movie.mkv?lc=nl'),
          ),
          ServerVariant(
            id: 'us',
            label: 'US Server',
            role: 'Relay',
            uri: Uri.parse('https://danny.robert-altman.com/dln/tok/1/2/movie.mkv?lc=u'),
          ),
        ],
      );

      final nlGate = Completer<bool>();
      String? playedServer;

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: Builder(
            builder: (context) => ServerChooserScreen(
              mediaTitle: 'The Matrix Resurrections',
              source: source,
              providerName: 'DLRooz',
              providerSubtitle: 'Robert Altman',
              resolveServer: (v) async =>
                  Uri.parse('https://iedge4.content-amazon.com/dl/${v.id}/movie.mkv'),
              checkHealth: (resolved) => switch (resolved.uri.pathSegments[1]) {
                'de' => Future.value(true),
                'nl' => nlGate.future,
                _ => Future.value(false),
              },
              onBack: () => Navigator.of(context).maybePop(),
              onServerSelected: (variant, resolved) {
                playedServer = variant.id;
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (playerContext) => Scaffold(
                      body: Center(
                        child: ElevatedButton(
                          onPressed: () => Navigator.of(playerContext).pop(),
                          child: const Text('Close Player'),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Verify dual name and all 3 servers appear.
      expect(find.text('DLRooz — Robert Altman'), findsOneWidget);
      expect(find.text('Germany Server'), findsOneWidget);
      expect(find.text('Netherlands Server'), findsOneWidget);
      expect(find.text('US Server'), findsOneWidget);
      expect(find.byKey(const ValueKey('server-health-de-works')), findsOneWidget);
      expect(find.byKey(const ValueKey('server-health-nl-checking')), findsOneWidget);
      expect(find.byKey(const ValueKey('server-health-us-dead')), findsOneWidget);

      nlGate.complete(true);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('server-health-nl-works')), findsOneWidget);

      // Select Germany server -> pushes player route.
      await tester.tap(find.byKey(const ValueKey('server-row-de')));
      await tester.pumpAndSettle();
      expect(playedServer, 'de');
      expect(find.text('Close Player'), findsOneWidget);

      // Back from player returns straight to the SAME server chooser with health tags preserved.
      await tester.tap(find.text('Close Player'));
      await tester.pumpAndSettle();
      expect(find.text('Germany Server'), findsOneWidget);
      expect(find.byKey(const ValueKey('server-health-de-works')), findsOneWidget);
      expect(find.byKey(const ValueKey('server-health-nl-works')), findsOneWidget);
      expect(find.byKey(const ValueKey('server-health-us-dead')), findsOneWidget);
    },
  );

  testWidgets(
    'ProvidersScreen shows dual name and completes two-step mobile login dialog',
    (tester) async {
      String? savedUser;
      String? savedMobile;
      var loggedIn = false;

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: Scaffold(
            body: ProvidersScreen(
              load: () async => [
                UiProviderAccount(
                  id: 'dlrooz',
                  name: 'DLRooz',
                  subtitle: 'Robert Altman • danny.robert-altman.com',
                  login: UiProviderLogin.twoStepMobile,
                  loggedIn: loggedIn,
                  domain: 'https://danny.robert-altman.com',
                ),
              ],
              onCredentials: (_, _, _) async => null,
              onStartTwoStepMobile: (_, user, password) async {
                savedUser = user;
                return const UiMobileChallenge(
                  maskedHint: 'Enter 3203***0912 (no SMS sent)',
                  placeholder: '0912***3203',
                );
              },
              onSubmitTwoStepMobile: (_, mobile) async {
                savedMobile = mobile;
                loggedIn = true;
                return null;
              },
              onStartQr: (_) async => throw UnimplementedError(),
              onPollQr: (_, _) async => false,
              onLogout: (_) async {},
              onBuy: (_) async {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('DLRooz'), findsOneWidget);
      expect(
        find.text('Robert Altman • danny.robert-altman.com'),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('provider-login-dlrooz')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const ValueKey('two-step-user-dlrooz')),
        'viewer@example.com',
      );
      await tester.enterText(
        find.byKey(const ValueKey('two-step-password-dlrooz')),
        'secret',
      );
      await tester.tap(find.byKey(const ValueKey('two-step-submit-dlrooz')));
      await tester.pumpAndSettle();

      expect(find.text('Enter 3203***0912 (no SMS sent)'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('two-step-mobile-dlrooz')),
        '09120003203',
      );
      await tester.tap(find.byKey(const ValueKey('two-step-submit-dlrooz')));
      await tester.pumpAndSettle();

      expect(savedUser, 'viewer@example.com');
      expect(savedMobile, '09120003203');
      expect(find.byKey(const ValueKey('provider-logout-dlrooz')), findsOneWidget);
    },
  );

  testWidgets(
    'PlaySourceScreen renders dual provider name cleanly on 360px phone without overflow',
    (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: PlaySourceScreen(
            title: 'The Matrix Resurrections',
            providers: const [
              UiProviderOption(
                id: 'dlrooz',
                name: 'DLRooz',
                subtitle: 'Robert Altman',
                state: UiProviderState.idle,
              ),
            ],
            streams: const UiStreamListNone(),
            onProviderSelected: (_) {},
            onStreamSelected: (_) {},
            onBack: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('DLRooz'), findsOneWidget);
      expect(find.text('Robert Altman'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
