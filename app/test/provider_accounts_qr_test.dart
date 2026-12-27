import 'dart:async';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/provider_accounts.dart';

class _FakeProviderHttp extends ProviderHttp {
  final List<Uri> hits = <Uri>[];
  String qrStatus = 'waiting';
  String qrToken = 'digi-qr-1';
  int qrStarts = 0;

  @override
  Future<String?> getText(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
  }) async {
    hits.add(uri);
    if (uri.path == '/account/login/') {
      return "<script>var nonce = 'nonce-abc';</script>";
    }
    return null;
  }

  @override
  Future<Object?> postForm(
    Uri uri,
    Map<String, String> form, {
    Map<String, String> headers = const {},
    List<String>? setCookies,
    bool redactLastPathSegment = false,
    bool idempotent = false,
    RequestCancelToken? cancel,
  }) async {
    hits.add(uri);
    final action = form['action'];
    if (action == 'digi_qr_login_create') {
      qrStarts++;
      final code = 'digi-qr-$qrStarts';
      qrToken = code;
      return {
        'success': true,
        'data': {
          'token': code,
          'url': 'https://digimoviez.com/qr/$code',
        },
      };
    }
    if (action == 'digi_qr_login_poll') {
      if (form['token'] != qrToken) {
        return {
          'success': true,
          'data': {'status': 'expired'},
        };
      }
      if (qrStatus == 'logged_in') {
        return {
          'success': true,
          'data': {'status': 'logged_in', 'auth_token': 'tok-$qrToken'},
        };
      }
      if (qrStatus == 'expired') {
        return {
          'success': true,
          'data': {'status': 'expired'},
        };
      }
      return {
        'success': true,
        'data': {'status': 'waiting'},
      };
    }
    return {'success': false};
  }
}

class _RejectingThirtyNamaHttp extends ProviderHttp {
  int requests = 0;

  @override
  Future<Object?> postForm(
    Uri uri,
    Map<String, String> form, {
    Map<String, String> headers = const {},
    List<String>? setCookies,
    bool redactLastPathSegment = false,
    bool idempotent = false,
    RequestCancelToken? cancel,
  }) async {
    requests++;
    throw StateError('30nama must not be called for DigiMoviez QR login: $uri');
  }
}

void main() {
  late Directory dir;
  late _FakeProviderHttp digiHttp;
  late _RejectingThirtyNamaHttp thirtyHttp;
  late DigiMoviezProvider digiMoviez;
  late ThirtyNamaProvider thirtyNama;
  late MovieJavanAccount movieJavan;
  late Film2MediaAccount film2media;
  late ValaMovieAccount valaMovie;
  late ZarFilmAccount zarFilm;
  late DlRoozAccount dlRooz;
  late SubtitleAccounts subtitles;
  late CCloudProvider cCloud;
  late DomainSettings domains;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('provider-accounts-qr-');
    digiHttp = _FakeProviderHttp();
    thirtyHttp = _RejectingThirtyNamaHttp();
    digiMoviez = DigiMoviezProvider(
      http: digiHttp,
      logger: MemoryLogger(),
      sessionFile: File('${dir.path}/.digimoviez-session.json'),
      siteRoot: Uri.parse('https://digimoviez.com'),
      apiRoot: Uri.parse('https://digimoviez.com/api/app/v1'),
    );
    thirtyNama = ThirtyNamaProvider(
      http: thirtyHttp,
      logger: MemoryLogger(),
      sessionFile: File('${dir.path}/.30nama-session.json'),
    );
    movieJavan = MovieJavanAccount(
      http: ProviderHttp(),
      logger: MemoryLogger(),
      sessionFile: File('${dir.path}/.moviejavan-session.json'),
    );
    film2media = Film2MediaAccount(
      http: ProviderHttp(),
      sessionFile: File('${dir.path}/.film2media-session.json'),
    );
    valaMovie = ValaMovieAccount(
      http: ProviderHttp(),
      sessionFile: File('${dir.path}/.valamovie-session.json'),
    );
    zarFilm = ZarFilmAccount(
      http: ProviderHttp(),
      sessionFile: File('${dir.path}/.zarfilm-session.json'),
    );
    dlRooz = DlRoozAccount(
      http: ProviderHttp(),
      sessionFile: File('${dir.path}/.dlrooz-session.json'),
      domain: () => domains.provider('dlrooz'),
    );
    subtitles = SubtitleAccounts(
      http: ProviderHttp(),
      logger: MemoryLogger(),
      dir: dir,
    );
    cCloud = CCloudProvider(http: ProviderHttp(), logger: MemoryLogger());
    domains = DomainSettings(
      MemorySettingsStore(),
      titleDefaults: {
        'meta': Uri.parse('https://meta.example'),
        'moviejavan': Uri.parse('http://cdntmp.dnstmp10.q5eapp.ir'),
        'ccloud': Uri.parse('https://server-hi-speed-iran.info'),
      },
    );
  });

  tearDown(() async {
    await digiMoviez.dispose();
    await thirtyNama.dispose();
    await dir.delete(recursive: true);
  });

  Widget buildProviders({required bool tv}) => MaterialApp(
    localizationsDelegates: const [AppStrings.delegate],
    theme: AppTheme.dark(tv: tv),
    home: Scaffold(
      body: providersPage(
        thirtyNama: thirtyNama,
        digiMoviez: digiMoviez,
        movieJavan: movieJavan,
        film2media: film2media,
        valaMovie: valaMovie,
        zarFilm: zarFilm,
        dlRooz: dlRooz,
        subtitles: subtitles,
        cCloud: cCloud,
        cCloudTitles: cCloud,
        logger: MemoryLogger(),
        domains: domains,
      ),
    ),
  );

  Future<void> pumpIo(WidgetTester tester, [Finder? untilPresent]) async {
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 30));
      if (untilPresent != null && untilPresent.evaluate().isNotEmpty) {
        return;
      }
      if (untilPresent == null &&
          find.byKey(const ValueKey('provider-card-digimoviez')).evaluate().isNotEmpty &&
          find.byType(OrbLoader).evaluate().isEmpty) {
        return;
      }
    }
  }

  for (final layout in [
    (label: 'desktop', size: const Size(1280, 800), tv: false),
    (label: 'mobile', size: const Size(390, 844), tv: false),
    (label: 'Android TV', size: const Size(1920, 1080), tv: true),
  ]) {
    testWidgets(
      'DigiMoviez uses QR-only sign-in (no password fields) on ${layout.label}',
      (tester) async {
        tester.view.physicalSize = layout.size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(buildProviders(tv: layout.tv));
        await pumpIo(tester);

        final digiCard = find.byKey(const ValueKey('provider-card-digimoviez'));
        expect(digiCard, findsOneWidget);
        expect(
          find.descendant(of: digiCard, matching: find.text('Sign in with QR code')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: digiCard, matching: find.text('Sign in')),
          findsNothing,
        );

        await Scrollable.ensureVisible(
          tester.element(find.byKey(const ValueKey('provider-login-digimoviez'))),
          alignment: 0.5,
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('provider-login-digimoviez')));
        await pumpIo(tester, find.byKey(const ValueKey('provider-qr')));

        // Never shows password dialog; renders QR dialog routed to DigiMoviez only.
        expect(find.byKey(const ValueKey('provider-password')), findsNothing);
        expect(find.byKey(const ValueKey('provider-user')), findsNothing);
        expect(find.byKey(const ValueKey('provider-qr')), findsOneWidget);
        expect(thirtyHttp.requests, 0);
        expect(digiHttp.qrStarts, 1);

        // Expiry -> Retry with New code -> Poll approved -> Signed in -> Sign out.
        digiHttp.qrStatus = 'expired';
        await tester.pump(const Duration(seconds: 2));
        final strings = lookupAppStrings(const Locale('en'));
        await pumpIo(tester, find.text(strings.providers_newCode));
        expect(find.textContaining('expired'), findsOneWidget);
        expect(find.text(strings.providers_newCode), findsOneWidget);

        digiHttp.qrStatus = 'waiting';
        await tester.tap(find.text(strings.providers_newCode));
        await pumpIo(tester, find.byKey(const ValueKey('provider-qr')));
        expect(digiHttp.qrStarts, 2);

        digiHttp.qrStatus = 'logged_in';
        await tester.pump(const Duration(seconds: 2));
        await pumpIo(tester, find.byKey(const ValueKey('provider-logout-digimoviez')));
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.byKey(const ValueKey('provider-qr')), findsNothing);
        expect(
          await tester.runAsync(() => digiMoviez.signedIn),
          isTrue,
        );
        expect(
          find.byKey(const ValueKey('provider-logout-digimoviez')),
          findsOneWidget,
        );
        expect(thirtyHttp.requests, 0);

        await Scrollable.ensureVisible(
          tester.element(find.byKey(const ValueKey('provider-logout-digimoviez'))),
          alignment: 0.5,
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('provider-logout-digimoviez')));
        await pumpIo(tester, find.byKey(const ValueKey('provider-login-digimoviez')));
        expect(
          await tester.runAsync(() => digiMoviez.signedIn),
          isFalse,
        );
        expect(
          find.byKey(const ValueKey('provider-login-digimoviez')),
          findsOneWidget,
        );
      },
    );
  }

  testWidgets('preserves existing valid DigiMoviez session and other providers auth modes', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.runAsync(
      () => writeSession(digiMoviez.sessionFile, {
        'auth_token': 'preexisting-valid-token',
        'provider': 'digimoviez-app',
      }),
    );

    await tester.pumpWidget(buildProviders(tv: false));
    await pumpIo(tester);

    // Existing valid DigiMoviez token starts signed in with Sign out visible.
    expect(
      find.byKey(const ValueKey('provider-logout-digimoviez')),
      findsOneWidget,
    );

    // Other providers keep their own auth types untouched.
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('provider-card-thirtynama')),
        matching: find.text('Sign in with QR code'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('provider-card-moviejavan')),
        matching: find.text('Sign in'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('provider-card-film2media')),
        matching: find.text('Sign in'),
      ),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('provider-login-valamovie')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('provider-login-zarfilm')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('provider-domain-edit-valamovie')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('provider-domain-edit-zarfilm')),
      findsOneWidget,
    );
  });

  testWidgets('ValaMovie and ZarFilm expose working domain editors', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(buildProviders(tv: false));
    await pumpIo(tester);

    for (final (id, newDomain, expected) in [
      ('valamovie', 'new-vala.example', 'https://new-vala.example'),
      ('zarfilm', 'https://new-zar.example/', 'https://new-zar.example'),
    ]) {
      final editBtn = find.byKey(ValueKey('provider-domain-edit-$id'));
      await tester.ensureVisible(editBtn);
      await tester.tap(editBtn);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), newDomain);
      await tester.tap(find.text('Save'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      expect(domains.provider(id)?.toString(), expected, reason: id);
    }
  });

  testWidgets(
    'CCloud reports built-in key until overridden and resets on sign out',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final card = find.byKey(const ValueKey('provider-card-ccloud'));
      await tester.pumpWidget(buildProviders(tv: false));
      await pumpIo(tester);

      expect(
        find.descendant(of: card, matching: find.text('Using built-in key')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: card, matching: find.text('Not signed in')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('provider-logout-ccloud')), findsNothing);

      await tester.runAsync(
        () => subtitles.saveKey(SubtitleAccounts.ccloud, 'custom-override-key'),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(buildProviders(tv: false));
      await pumpIo(tester);

      expect(
        find.descendant(of: card, matching: find.text('Signed in')),
        findsOneWidget,
      );
      final logoutBtn = find.byKey(const ValueKey('provider-logout-ccloud'));
      expect(logoutBtn, findsOneWidget);
      await tester.ensureVisible(logoutBtn);
      await tester.tap(logoutBtn);
      await pumpIo(
        tester,
        find.descendant(of: card, matching: find.text('Using built-in key')),
      );

      expect(
        await tester.runAsync(() => subtitles.signedIn(SubtitleAccounts.ccloud)),
        isFalse,
      );
      expect(
        find.descendant(of: card, matching: find.text('Using built-in key')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'dlrooz card shows domain changer, rejects http, persists HTTPS origin, wipes session, and updates subtitle',
    (tester) async {
      await tester.runAsync(() async {
        await dlRooz.sessionFile.writeAsString(
          '{"origin":"https://danny.robert-altman.com","cookies":[]}',
        );
      });

      await tester.pumpWidget(buildProviders(tv: false));
      await pumpIo(tester, find.byKey(const ValueKey('provider-card-dlrooz')));

      final card = find.byKey(const ValueKey('provider-card-dlrooz'));
      expect(find.descendant(of: card, matching: find.text('DLRooz')), findsOneWidget);
      expect(
        find.descendant(
          of: card,
          matching: find.text('Robert Altman • danny.robert-altman.com'),
        ),
        findsOneWidget,
      );

      final editBtn = find.byKey(const ValueKey('provider-domain-edit-dlrooz'));
      expect(editBtn, findsOneWidget);
      await tester.ensureVisible(editBtn);
      await tester.pumpAndSettle();
      await tester.tap(editBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('domain-field')), findsOneWidget);

      // Rejects insecure http:// origin without changing stored domain.
      await tester.enterText(
        find.byKey(const ValueKey('domain-field')),
        'http://mirror.robert-altman.com',
      );
      await tester.tap(find.byKey(const ValueKey('domain-save')));
      await tester.pumpAndSettle();
      expect(domains.provider('dlrooz'), isNull);
      expect(dlRooz.origin.toString(), 'https://danny.robert-altman.com');

      // Accepts HTTPS origin (with surrounding whitespace), updates subtitle, and wipes old session.
      await tester.enterText(
        find.byKey(const ValueKey('domain-field')),
        '  https://mirror.robert-altman.com  ',
      );
      await tester.tap(find.byKey(const ValueKey('domain-save')));
      await pumpIo(
        tester,
        find.descendant(
          of: card,
          matching: find.text('Robert Altman • mirror.robert-altman.com'),
        ),
      );
      expect(
        domains.provider('dlrooz').toString(),
        'https://mirror.robert-altman.com',
      );
      expect(dlRooz.origin.toString(), 'https://mirror.robert-altman.com');
      expect(await tester.runAsync(() => dlRooz.sessionFile.exists()), isFalse);

      // Reset to default via "Use default".
      await tester.ensureVisible(editBtn);
      await tester.tap(editBtn);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('domain-default')));
      await pumpIo(
        tester,
        find.descendant(
          of: card,
          matching: find.text('Robert Altman • danny.robert-altman.com'),
        ),
      );
      expect(domains.provider('dlrooz'), isNull);
      expect(dlRooz.origin.toString(), 'https://danny.robert-altman.com');
    },
  );

  testWidgets(
    'providersPage renders immediately from local state without waiting on slow restored future',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final neverRestored = Completer<void>();
      await tester.runAsync(() async {
        await writeSession(digiMoviez.sessionFile, {
          'auth_token': 'local-token',
          'provider': 'digimoviez-app',
        });
        await dlRooz.sessionFile.writeAsString(
          '{"origin":"https://danny.robert-altman.com","cookies":[]}',
        );
      });

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: Scaffold(
            body: providersPage(
              thirtyNama: thirtyNama,
              digiMoviez: digiMoviez,
              movieJavan: movieJavan,
              film2media: film2media,
              valaMovie: valaMovie,
              zarFilm: zarFilm,
              dlRooz: dlRooz,
              subtitles: subtitles,
              cCloud: cCloud,
              cCloudTitles: cCloud,
              logger: MemoryLogger(),
              domains: domains,
              restored: neverRestored.future,
            ),
          ),
        ),
      );

      // Rendered immediately on frame 0 with no OrbLoader spinner.
      expect(find.byType(OrbLoader), findsNothing);
      expect(
        find.byKey(const ValueKey('provider-logout-digimoviez')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('provider-login-dlrooz')),
        findsOneWidget,
      );
    },
  );
}
