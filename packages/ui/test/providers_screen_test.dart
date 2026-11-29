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
                      id: 'source-a',
                      name: 'Source A',
                      login: UiProviderLogin.credentials,
                      buyUrl: Uri.parse('https://source-a.example/account/register'),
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
    expect(find.byKey(const ValueKey('playlink-no-files')), findsOneWidget);
    expect(find.text('Import .torrent'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('provider-buy-source-a')));
    await tester.pumpAndSettle();
    expect(bought, isEmpty);
    expect(find.byKey(const ValueKey('link-qr')), findsOneWidget);
    expect(find.text('source-a.example/account/register'), findsOneWidget);
  });

  testWidgets('free first with Free tag; Buy while signed out; sign in refreshes', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var digiSignedIn = false;
    final bought = <Uri>[];
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: ProvidersScreen(
          load: () async => <UiProviderAccount>[
            UiProviderAccount(
              id: 'source-a',
              name: 'Source A',
              login: UiProviderLogin.credentials,
              buyUrl: Uri.parse('https://source-a.example/account/register'),
              loggedIn: digiSignedIn,
            ),
            const UiProviderAccount(id: 'source-b', name: 'Source B'),
            UiProviderAccount(
              id: 'source-c',
              name: 'Source C',
              login: UiProviderLogin.unavailable,
              buyUrl: Uri.parse('https://source-c.example'),
            ),
          ],
          onCredentials: (id, user, password) async {
            if (password == 'network') throw StateError('Login failed');
            if (password != 'right') return 'Wrong password';
            digiSignedIn = true;
            return null;
          },
          onStartQr: (_) async => throw UnimplementedError(),
          onPollQr: (_, _) async => false,
          onLogout: (_) async => digiSignedIn = false,
          onBuy: (url) async => bought.add(url),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final sourceB = tester.getTopLeft(
      find.byKey(const ValueKey('provider-card-source-b')),
    );
    final sourceA = tester.getTopLeft(
      find.byKey(const ValueKey('provider-card-source-a')),
    );
    expect(sourceB.dy, lessThan(sourceA.dy));
    expect(find.byKey(const ValueKey('provider-free-source-b')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('provider-free-source-a')),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('provider-buy-source-b')), findsNothing);
    expect(
      find.byKey(const ValueKey('provider-buy-source-c')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('provider-login-source-c')),
      findsNothing,
    );

    await tester.tap(find.byKey(const ValueKey('provider-buy-source-a')));
    expect(bought.single.host, 'source-a.example');

    await tester.tap(find.byKey(const ValueKey('provider-login-source-a')));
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
      find.byKey(const ValueKey('provider-logout-source-a')),
      findsOneWidget,
    );
    // Buy goes away once signed in.
    expect(find.byKey(const ValueKey('provider-buy-source-a')), findsNothing);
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
              UiProviderAccount(id: 'qr', name: 'QR Source', login: UiProviderLogin.qr),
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
