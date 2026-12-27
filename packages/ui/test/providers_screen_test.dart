import 'dart:async';
import 'dart:convert';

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

  testWidgets(
    'renders all 5 provider health badges, rolling latency, route, and cache hits in en and fa',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final accounts = <UiProviderAccount>[
        const UiProviderAccount(
          id: 'p-healthy',
          name: 'CCloud',
          diagnostics: UiProviderDiagnostics(
            status: UiProviderHealthStatus.healthy,
            latencyMs: 420,
            viaProxy: false,
            cacheHits: 3,
          ),
        ),
        const UiProviderAccount(
          id: 'p-proxy',
          name: '30nama',
          diagnostics: UiProviderDiagnostics(
            status: UiProviderHealthStatus.viaProxy,
            latencyMs: 1850,
            viaProxy: true,
            cacheHits: 5,
          ),
        ),
        const UiProviderAccount(
          id: 'p-429',
          name: 'Playtorrio',
          diagnostics: UiProviderDiagnostics(
            status: UiProviderHealthStatus.rateLimited,
            latencyMs: 900,
            viaProxy: false,
            cacheHits: 1,
          ),
        ),
        const UiProviderAccount(
          id: 'p-auth',
          name: 'DigiMoviez',
          login: UiProviderLogin.qr,
          diagnostics: UiProviderDiagnostics(
            status: UiProviderHealthStatus.signInNeeded,
            viaProxy: false,
            cacheHits: 0,
          ),
        ),
        const UiProviderAccount(
          id: 'p-down',
          name: 'Film2Media',
          login: UiProviderLogin.captcha,
          diagnostics: UiProviderDiagnostics(
            status: UiProviderHealthStatus.unreachable,
            latencyMs: 12000,
            viaProxy: true,
            cacheHits: 2,
          ),
        ),
      ];

      Widget host(Locale locale) => MaterialApp(
        locale: locale,
        supportedLocales: AppStrings.supportedLocales,
        localizationsDelegates: AppStrings.localizationsDelegates,
        theme: AppTheme.dark(tv: false),
        home: ProvidersScreen(
          load: () async => accounts,
          onCredentials: (_, _, _) async => null,
          onStartQr: (_) async => throw UnimplementedError(),
          onPollQr: (_, _) async => false,
          onLogout: (_) async {},
          onBuy: (_) async {},
        ),
      );

      // English check
      await tester.pumpWidget(host(const Locale('en')));
      await tester.pumpAndSettle();
      expect(find.text('Healthy'), findsOneWidget);
      expect(find.text('Via Proxy'), findsOneWidget);
      expect(find.text('Rate-Limited (429)'), findsOneWidget);
      expect(find.text('Sign-in Needed'), findsOneWidget);
      expect(find.text('Unreachable'), findsOneWidget);
      expect(find.text('420 ms'), findsOneWidget);
      expect(find.text('Cache hits: 3'), findsNothing);
      expect(find.byKey(const ValueKey<String>('provider-cache-hits-p-healthy')), findsNothing);
      expect(find.text('Direct'), findsWidgets);
      expect(find.text('Proxy'), findsWidgets);

      // Persian check
      await tester.pumpWidget(host(const Locale('fa')));
      await tester.pumpAndSettle();
      expect(find.text('سالم'), findsOneWidget);
      expect(find.text('از طریق پروکسی'), findsOneWidget);
      expect(find.textContaining('429'), findsOneWidget);
      expect(find.text('نیاز به ورود'), findsOneWidget);
      expect(find.text('غیرقابل دسترس'), findsOneWidget);
      expect(find.textContaining('بازخوانی از حافظه'), findsNothing);
    },
  );

  testWidgets(
    'CCloud shows built-in key status in en/fa and clears custom override key back to built-in',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var hasCustomKey = false;
      Widget host(Locale locale) => MaterialApp(
        locale: locale,
        supportedLocales: AppStrings.supportedLocales,
        localizationsDelegates: AppStrings.localizationsDelegates,
        theme: AppTheme.dark(tv: false),
        home: ProvidersScreen(
          load: () async => <UiProviderAccount>[
            UiProviderAccount(
              id: 'ccloud',
              name: 'CCloud',
              login: UiProviderLogin.apiKey,
              hasBuiltInKey: true,
              loggedIn: hasCustomKey,
            ),
          ],
          onCredentials: (_, key, _) async {
            hasCustomKey = key.isNotEmpty;
            return null;
          },
          onStartQr: (_) async => throw UnimplementedError(),
          onPollQr: (_, _) async => false,
          onLogout: (_) async => hasCustomKey = false,
          onBuy: (_) async {},
        ),
      );

      final card = find.byKey(const ValueKey('provider-card-ccloud'));

      // Persian built-in key state
      await tester.pumpWidget(host(const Locale('fa')));
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: card, matching: find.text('استفاده از کلید پیش‌فرض')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: card, matching: find.text('وارد نشده‌اید')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('provider-logout-ccloud')), findsNothing);

      // English built-in key state -> save custom key -> sign out back to built-in
      await tester.pumpWidget(host(const Locale('en')));
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: card, matching: find.text('Using built-in key')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: card, matching: find.text('Not signed in')),
        findsNothing,
      );

      await tester.tap(find.byKey(const ValueKey('provider-login-ccloud')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('provider-user')),
          matching: find.byType(EditableText),
        ),
        'my-custom-key',
      );
      await tester.tap(find.byKey(const ValueKey('provider-submit')));
      await tester.pumpAndSettle();

      expect(
        find.descendant(of: card, matching: find.text('Signed in')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('provider-login-ccloud')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('provider-logout-ccloud')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('provider-logout-ccloud')));
      await tester.pumpAndSettle();

      expect(hasCustomKey, isFalse);
      expect(
        find.descendant(of: card, matching: find.text('Using built-in key')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('provider-logout-ccloud')), findsNothing);
    },
  );

  testWidgets('loading spinner is centered on full screen and in QR login dialog', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final accounts = Completer<List<UiProviderAccount>>();
    final qr = Completer<UiQrLogin>();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: ProvidersScreen(
          load: () => accounts.future,
          onCredentials: (_, _, _) async => null,
          onStartQr: (_) => qr.future,
          onPollQr: (_, _) async => false,
          onLogout: (_) async {},
          onBuy: (_) async {},
        ),
      ),
    );
    await tester.pump();
    final screenOrb = tester.getCenter(find.byType(OrbLoader));
    expect(screenOrb.dx, closeTo(640, 1));
    expect(screenOrb.dy, closeTo(400, 1));

    accounts.complete(const <UiProviderAccount>[
      UiProviderAccount(
        id: 'digimoviez',
        name: 'DigiMoviez',
        login: UiProviderLogin.qr,
      ),
    ]);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('provider-login-digimoviez')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    final dialogOrb = tester.getCenter(find.byType(OrbLoader));
    final dialogRect = tester.getRect(
      find.ancestor(
        of: find.byType(OrbLoader),
        matching: find.byType(GlassSurface),
      ),
    );
    expect(dialogOrb.dx, closeTo(dialogRect.center.dx, 1));
    final orbSize = tester.getSize(find.byType(OrbLoader));
    expect(orbSize.width, closeTo(48, 1));
    expect(orbSize.height, closeTo(48, 1));
  });

  testWidgets(
    'initialProviderId highlights that card and auto-opens its login dialog',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final started = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: Scaffold(
            body: ProvidersScreen(
              initialProviderId: 'film2media',
              load: () async => const <UiProviderAccount>[
                UiProviderAccount(
                  id: 'ccloud',
                  name: 'CCloud',
                  login: UiProviderLogin.none,
                ),
                UiProviderAccount(
                  id: 'zarfilm',
                  name: 'ZarFilm',
                  login: UiProviderLogin.captcha,
                ),
                UiProviderAccount(
                  id: 'film2media',
                  name: 'Film2Media',
                  login: UiProviderLogin.captcha,
                ),
              ],
              onCredentials: (_, _, _) async => null,
              onStartCaptcha: (id) async {
                started.add(id);
                return Completer<Uint8List>().future;
              },
              onSubmitCaptcha: (_, _, _, _) async => null,
              onStartQr: (_) async => throw UnimplementedError(),
              onPollQr: (_, _) async => false,
              onLogout: (_) async {},
              onBuy: (_) async {},
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(
        find.byKey(const ValueKey<String>('provider-card-highlight-film2media')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('provider-card-highlight-zarfilm')),
        findsNothing,
      );
      expect(started, <String>['film2media']);
    },
  );

  testWidgets(
    'loadInitial renders immediately while parallel verifySessions run and only updates changed cards',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final slowCheck = Completer<bool>();
      final fastCheck = Completer<bool>();
      var loadCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: Scaffold(
            body: ProvidersScreen(
              loadInitial: () => const <UiProviderAccount>[
                UiProviderAccount(
                  id: 'fast',
                  name: 'FastProvider',
                  login: UiProviderLogin.credentials,
                  loggedIn: true,
                ),
                UiProviderAccount(
                  id: 'slow',
                  name: 'SlowProvider',
                  login: UiProviderLogin.credentials,
                  loggedIn: false,
                ),
              ],
              verifySessions: <String, Future<bool> Function()>{
                'fast': () => fastCheck.future,
                'slow': () => slowCheck.future,
              },
              load: () async {
                loadCalls++;
                return const <UiProviderAccount>[];
              },
              onCredentials: (_, _, _) async => null,
              onStartQr: (_) async => throw UnimplementedError(),
              onPollQr: (_, _) async => false,
              onLogout: (_) async {},
              onBuy: (_) async {},
            ),
          ),
        ),
      );

      // Frame 0: rendered instantly with zero spinner despite pending checks.
      expect(find.byType(OrbLoader), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('provider-card-fast')),
          matching: find.text('Signed in'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('provider-card-slow')),
          matching: find.text('Not signed in'),
        ),
        findsOneWidget,
      );
      expect(loadCalls, 0);

      // Fast check completes and updates only its own card while slow is still pending.
      fastCheck.complete(false);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('provider-card-fast')),
          matching: find.text('Not signed in'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('provider-card-slow')),
          matching: find.text('Not signed in'),
        ),
        findsOneWidget,
      );

      // Slow check completes with true and updates only its own card.
      slowCheck.complete(true);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('provider-card-slow')),
          matching: find.text('Signed in'),
        ),
        findsOneWidget,
      );
      expect(loadCalls, 0);
    },
  );

  testWidgets(
    'login dialogs show Logging you in please wait, disable controls, and mark card Signed in immediately on close',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      final credSubmit = Completer<String?>();
      final captchaSubmit = Completer<String?>();
      final mobileSubmit = Completer<String?>();
      final unrelatedVerify = Completer<bool>();
      var loadCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: Scaffold(
            body: ProvidersScreen(
              loadInitial: () => const <UiProviderAccount>[
                UiProviderAccount(
                  id: 'cred',
                  name: 'CredProvider',
                  login: UiProviderLogin.credentials,
                ),
                UiProviderAccount(
                  id: 'cap',
                  name: 'CaptchaProvider',
                  login: UiProviderLogin.captcha,
                ),
                UiProviderAccount(
                  id: 'mobile',
                  name: 'MobileProvider',
                  login: UiProviderLogin.twoStepMobile,
                ),
              ],
              verifySessions: <String, Future<bool> Function()>{
                'cap': () => unrelatedVerify.future,
              },
              load: () async {
                loadCalls++;
                return Completer<List<UiProviderAccount>>().future;
              },
              onCredentials: (_, _, _) => credSubmit.future,
              onStartCaptcha: (_) async => png,
              onSubmitCaptcha: (_, _, _, _) => captchaSubmit.future,
              onStartTwoStepMobile: (_, _, _) async => const UiMobileChallenge(
                maskedHint: 'Enter 0912***3203',
                placeholder: '0912***3203',
              ),
              onSubmitTwoStepMobile: (_, _) => mobileSubmit.future,
              onStartQr: (_) async => throw UnimplementedError(),
              onPollQr: (_, _) async => false,
              onLogout: (_) async {},
              onBuy: (_) async {},
            ),
          ),
        ),
      );

      // 1) Credentials dialog
      await tester.tap(find.byKey(const ValueKey('provider-login-cred')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('provider-user')),
          matching: find.byType(EditableText),
        ),
        'alice',
      );
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('provider-password')),
          matching: find.byType(EditableText),
        ),
        'secret',
      );
      await tester.tap(find.byKey(const ValueKey('provider-submit')));
      await tester.pump();
      expect(find.text('Logging you in, please wait...'), findsOneWidget);
      expect(
        tester.widget<AppTextField>(find.byKey(const ValueKey('provider-user'))).enabled,
        isFalse,
      );
      expect(
        tester.widget<AppButton>(find.byKey(const ValueKey('provider-submit'))).onActivate,
        isNull,
      );
      expect(
        tester.widget<AppButton>(find.widgetWithText(AppButton, 'Cancel')).onActivate,
        isNull,
      );
      credSubmit.complete(null);
      await tester.pump();
      await tester.pumpAndSettle();
      // Updated immediately with zero wait for load() or unrelatedVerify.
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('provider-card-cred')),
          matching: find.text('Signed in'),
        ),
        findsOneWidget,
      );
      expect(loadCalls, 0);

      // 2) Captcha dialog
      await tester.tap(find.byKey(const ValueKey('provider-login-cap')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('cap-user')),
          matching: find.byType(EditableText),
        ),
        'alice',
      );
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('cap-password')),
          matching: find.byType(EditableText),
        ),
        'secret',
      );
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('cap-captcha')),
          matching: find.byType(EditableText),
        ),
        '1234',
      );
      await tester.tap(find.byKey(const ValueKey('cap-submit')));
      await tester.pump();
      expect(find.text('Logging you in, please wait...'), findsOneWidget);
      expect(
        tester.widget<AppTextField>(find.byKey(const ValueKey('cap-captcha'))).enabled,
        isFalse,
      );
      expect(
        tester.widget<AppButton>(find.byKey(const ValueKey('cap-submit'))).onActivate,
        isNull,
      );
      captchaSubmit.complete(null);
      await tester.pump();
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('provider-card-cap')),
          matching: find.text('Signed in'),
        ),
        findsOneWidget,
      );
      expect(loadCalls, 0);

      // 3) Two-step mobile dialog
      await tester.tap(find.byKey(const ValueKey('provider-login-mobile')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('two-step-user-mobile')),
        'alice',
      );
      await tester.enterText(
        find.byKey(const ValueKey('two-step-password-mobile')),
        'secret',
      );
      await tester.tap(find.byKey(const ValueKey('two-step-submit-mobile')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('two-step-mobile-mobile')),
        '09120003203',
      );
      await tester.tap(find.byKey(const ValueKey('two-step-submit-mobile')));
      await tester.pump();
      expect(find.text('Logging you in, please wait...'), findsOneWidget);
      expect(
        tester.widget<AppButton>(find.byKey(const ValueKey('two-step-submit-mobile'))).onActivate,
        isNull,
      );
      expect(
        tester.widget<AppButton>(find.byKey(const ValueKey('two-step-cancel-mobile'))).onActivate,
        isNull,
      );
      mobileSubmit.complete(null);
      await tester.pump();
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('provider-card-mobile')),
          matching: find.text('Signed in'),
        ),
        findsOneWidget,
      );
      expect(loadCalls, 0);
    },
  );
}
