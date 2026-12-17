import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

void main() {
  testWidgets('tvOS: Buy shows a QR and short URL, no browser; no file picker message', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final bought = <Uri>[];
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: true),
        home: Scaffold(
          body: Column(
            children: [
              Expanded(
                child: ProvidersScreen(
                  buyAsQr: true,
                  load: () async => <UiProviderAccount>[
                    UiProviderAccount(
                      id: 'moviejavan',
                      name: 'MovieJavan',
                      login: UiProviderLogin.credentials,
                      buyUrl: Uri.parse('https://moviejavan.com/register'),
                    ),
                    const UiProviderAccount(
                      id: 'ccloud',
                      name: 'CCloud',
                      login: UiProviderLogin.apiKey,
                      loggedIn: true,
                    ),
                  ],
                  onCredentials: (_, _, _) async => null,
                  onStartQr: (_) async => throw UnimplementedError(),
                  onPollQr: (_, _) async => false,
                  onLogout: (_) async {},
                  onBuy: (url) async => bought.add(url),
                ),
              ),
              PlayLinkInput(onPlay: (_) async => null, pickTorrent: null),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('provider-card-ccloud')),
        matching: find.text('Change API Key'),
      ),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('playlink-no-files')), findsOneWidget);
    expect(find.text('Import .torrent'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('provider-buy-moviejavan')));
    await tester.pumpAndSettle();
    expect(bought, isEmpty);
    expect(find.byKey(const ValueKey('link-qr')), findsOneWidget);
    expect(find.text('moviejavan.com/register'), findsOneWidget);
  });

  testWidgets('free first with Free tag; Buy while signed out; sign in refreshes', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var mjSignedIn = false;
    final bought = <Uri>[];
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: ProvidersScreen(
          load: () async => <UiProviderAccount>[
            UiProviderAccount(
              id: 'moviejavan',
              name: 'MovieJavan',
              login: UiProviderLogin.credentials,
              buyUrl: Uri.parse('https://moviejavan.com/register'),
              loggedIn: mjSignedIn,
            ),
            const UiProviderAccount(id: 'ccloud', name: 'CCloud'),
            UiProviderAccount(
              id: 'unavailable-p',
              name: 'Unavailable',
              login: UiProviderLogin.unavailable,
              buyUrl: Uri.parse('https://unavailable.example'),
            ),
          ],
          onCredentials: (id, user, password) async {
            if (password == 'network') throw StateError('Login failed');
            if (password != 'right') return 'Wrong password';
            mjSignedIn = true;
            return null;
          },
          onStartQr: (_) async => throw UnimplementedError(),
          onPollQr: (_, _) async => false,
          onLogout: (_) async => mjSignedIn = false,
          onBuy: (url) async => bought.add(url),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final ccloud = tester.getTopLeft(
      find.byKey(const ValueKey('provider-card-ccloud')),
    );
    final mj = tester.getTopLeft(
      find.byKey(const ValueKey('provider-card-moviejavan')),
    );
    expect(ccloud.dy, lessThan(mj.dy));
    expect(find.byKey(const ValueKey('provider-free-ccloud')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('provider-free-moviejavan')),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('provider-buy-ccloud')), findsNothing);
    expect(
      find.byKey(const ValueKey('provider-buy-unavailable-p')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('provider-login-unavailable-p')),
      findsNothing,
    );

    await tester.tap(find.byKey(const ValueKey('provider-buy-moviejavan')));
    expect(bought.single.host, 'moviejavan.com');

    await tester.tap(find.byKey(const ValueKey('provider-login-moviejavan')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.descendant(
        of: find.byKey(const ValueKey('provider-user')),
        matching: find.byType(EditableText),
      ),
      'me',
    );
    await tester.enterText(
      find.descendant(
        of: find.byKey(const ValueKey('provider-password')),
        matching: find.byType(EditableText),
      ),
      'wrong',
    );
    await tester.tap(find.byKey(const ValueKey('provider-submit')));
    await tester.pumpAndSettle();
    expect(
      find.ancestor(
        of: find.byKey(const ValueKey('provider-user')),
        matching: find.byType(GlassSurface),
      ),
      findsOneWidget,
    );
    expect(find.text('Username or email'), findsWidgets);
    expect(find.text('Wrong password'), findsOneWidget);
    await tester.enterText(
      find.descendant(
        of: find.byKey(const ValueKey('provider-password')),
        matching: find.byType(EditableText),
      ),
      'network',
    );
    await tester.tap(find.byKey(const ValueKey('provider-submit')));
    await tester.pumpAndSettle();
    expect(find.text('Bad state: Login failed'), findsOneWidget);
    expect(
      tester
          .widget<AppButton>(find.byKey(const ValueKey('provider-submit')))
          .onActivate,
      isNotNull,
    );
    await tester.enterText(
      find.descendant(
        of: find.byKey(const ValueKey('provider-password')),
        matching: find.byType(EditableText),
      ),
      'right',
    );
    await tester.tap(find.byKey(const ValueKey('provider-submit')));
    await tester.pumpAndSettle();
    expect(find.text('Signed in'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('provider-logout-moviejavan')),
      findsOneWidget,
    );
    // Buy goes away once signed in.
    expect(find.byKey(const ValueKey('provider-buy-moviejavan')), findsNothing);
  });

  testWidgets('DigiMoviez always enforces QR-only sign-in across TV/mobile/desktop', (
    tester,
  ) async {
    for (final tv in [false, true]) {
      tester.view.physicalSize = tv ? const Size(1920, 1080) : const Size(800, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: tv),
          home: Scaffold(
            body: ProvidersScreen(
              buyAsQr: tv,
              load: () async => const [
                // Even if passed UiProviderLogin.credentials, ProvidersScreen enforces QR-only.
                UiProviderAccount(
                  id: 'digimoviez',
                  name: 'DigiMoviez',
                  login: UiProviderLogin.credentials,
                ),
              ],
              onCredentials: (_, _, _) async =>
                  throw StateError('DigiMoviez must never invoke password login'),
              onStartQr: (_) async => UiQrLogin(
                code: 'dm-qr-1',
                url: Uri.parse('https://digimoviez.com/qr/dm-qr-1'),
                expiresIn: const Duration(minutes: 2),
                pollEvery: const Duration(seconds: 2),
              ),
              onPollQr: (_, _) async => false,
              onLogout: (_) async {},
              onBuy: (_) async {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Sign in with QR code'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('provider-login-digimoviez')));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('provider-qr')), findsOneWidget);
      expect(find.byKey(const ValueKey('provider-password')), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
    }
  });

  Future<void> pumpQr(
    WidgetTester tester, {
    required Future<bool> Function() poll,
  }) async {
    tester.view.physicalSize = const Size(1280, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: Scaffold(
          body: ProvidersScreen(
            load: () async => const [
              UiProviderAccount(id: 'qr', name: '30nama', login: UiProviderLogin.qr),
            ],
            onCredentials: (_, _, _) async => null,
            onStartQr: (_) async => UiQrLogin(
              code: '1234',
              url: Uri.parse('https://example.com/login'),
              expiresIn: const Duration(minutes: 5),
              pollEvery: const Duration(seconds: 2),
            ),
            onPollQr: (_, _) => poll(),
            onLogout: (_) async {},
            onBuy: (_) async {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('provider-login-qr')));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('QR sign-in keeps polling after one failed poll and signs in on the next', (tester) async {
    var polls = 0;
    await pumpQr(
      tester,
      poll: () async {
        polls++;
        if (polls == 1) throw Exception('dead socket');
        return polls >= 3;
      },
    );
    await tester.pump(const Duration(seconds: 2));
    expect(polls, 1);
    expect(find.byKey(const ValueKey('provider-qr')), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 2));
    expect(polls, 3);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('provider-qr')), findsNothing);
  });

  testWidgets('QR sign-in stops and shows the error after three failed polls in a row', (tester) async {
    var polls = 0;
    await pumpQr(
      tester,
      poll: () async {
        polls++;
        throw Exception('offline');
      },
    );
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(seconds: 2));
    }
    expect(polls, 3);
    expect(find.textContaining('offline'), findsOneWidget);
  });

  testWidgets('coming back to the app polls at once', (tester) async {
    var polls = 0;
    await pumpQr(
      tester,
      poll: () async {
        polls++;
        return false;
      },
    );
    expect(polls, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(polls, 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
  });
}
