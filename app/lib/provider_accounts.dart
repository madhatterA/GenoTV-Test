import 'dart:io' show Platform;

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:ui/ui.dart';
import 'package:url_launcher/url_launcher.dart';

/// Settings → Providers: the free providers, then the paid ones with their
/// sign-in and Buy pages (owner 2026-10-10). Sessions are the files the
/// providers already read, so a sign-in applies to the next lookup.
Future<void> restoreProviderAccounts({
  required ThirtyNamaProvider thirtyNama,
  required DigiMoviezProvider digiMoviez,
  required MovieJavanAccount movieJavan,
}) async {
  await Future.wait([
    thirtyNama.signedIn,
    digiMoviez.signedIn,
    movieJavan.signedIn,
  ]);
}

String _domainOf(DomainSettings domains, String id, String builtIn) =>
    (domains.provider(id) ?? Uri.parse(builtIn)).toString();

/// Runs a domain save; a rejected input becomes the code the editor shows as
/// its en/fa message; the old value stays.
Future<String?> saveDomain(Future<void> Function() save) async {
  try {
    await save();
    return null;
  } on FormatException {
    return 'domain.invalid';
  }
}

/// Settings > Title API (phase 14). RC4: our database is the only built-in
/// TMDB route, and no key entry — the server holds it.
Widget titleApiPage(DomainSettings domains) => TitleApiScreen(
  load: () => [
    for (final e in domains.titleApi())
      UiTitleApiEntry(
        id: e.id,
        name: switch (e.id) {
          'meta' => 'Our database',
          'ccloud' => 'CCloud',
          'moviejavan' => 'MovieJavan',
          _ => e.id,
        },
        domain: e.current.toString(),
      ),
  ],
  onReorder: domains.reorderTitle,
  onDomain: (id, raw) => saveDomain(() => domains.setTitleDomain(id, raw)),
  onReset: domains.resetTitle,
);

/// Providers that support interactive sign-in from the title source picker.
const Set<String> loginCapableProviders = <String>{
  'thirtynama',
  'digimoviez',
  'moviejavan',
  'film2media',
  'valamovie',
  'zarfilm',
  'dlrooz',
};

/// Where each provider sells accounts (owner 2026-10-31); shown as Buy while signed out.
final Map<String, Uri> providerBuyUrls = <String, Uri>{
  'thirtynama': Uri.parse('https://30nama.com/pricing'),
  'digimoviez': Uri.parse('https://digimoviez.com/account/register/'),
  'moviejavan': Uri.parse('https://moviejavan.com'),
};

/// Outside the app, in the default browser (owner 2026-10-10).
Future<void> openBuyUrl(Uri url, AppLogger logger) async {
  if (!await launchUrl(url, mode: LaunchMode.externalApplication)) {
    logger.warn('Could not open $url in the browser');
  }
}

Widget providersPage({
  required ThirtyNamaProvider thirtyNama,
  required DigiMoviezProvider digiMoviez,
  required MovieJavanAccount movieJavan,
  required Film2MediaAccount film2media,
  required ValaMovieAccount valaMovie,
  required ZarFilmAccount zarFilm,
  required DlRoozAccount dlRooz,
  required SubtitleAccounts subtitles,
  required CCloudProvider cCloud,
  required CCloudProvider cCloudTitles,
  required AppLogger logger,
  required DomainSettings domains,
  Future<void>? restored,
  String? initialProviderId,
}) => ProvidersScreen(
  initialProviderId: initialProviderId,
  buyAsQr: Platform.operatingSystem == 'tvos',
  onDomain: (id, raw) => saveDomain(() async {
    if (id == 'film2media') {
      final origin = raw == null || raw.trim().isEmpty
          ? null
          : Film2MediaAccount.validateOrigin(Uri.parse(raw)).toString();
      await domains.setProvider(id, origin);
    } else if (id == 'valamovie') {
      final origin = raw == null || raw.trim().isEmpty
          ? null
          : ValaMovieAccount.validateOrigin(Uri.parse(raw)).toString();
      await domains.setProvider(id, origin);
    } else if (id == 'zarfilm') {
      final origin = raw == null || raw.trim().isEmpty
          ? null
          : ZarFilmAccount.validateOrigin(Uri.parse(raw)).toString();
      await domains.setProvider(id, origin);
    } else if (id == 'dlrooz') {
      final previousOrigin = dlRooz.origin;
      final trimmed = raw?.trim();
      final origin = trimmed == null || trimmed.isEmpty
          ? null
          : DlRoozAccount.validateOrigin(Uri.parse(trimmed)).toString();
      await domains.setProvider(id, origin);
      if (dlRooz.origin != previousOrigin) {
        await dlRooz.signOut();
      }
    } else {
      await domains.setProvider(id, raw);
    }
  }),
  loadInitial: () => <UiProviderAccount>[
    UiProviderAccount(
      id: 'ccloud',
      name: 'CCloud',
      login: UiProviderLogin.apiKey,
      hasBuiltInKey: true,
      loggedIn: subtitles.hasValidSessionSync(SubtitleAccounts.ccloud),
      domain: _domainOf(
        domains,
        'ccloud',
        'https://server-hi-speed-iran.info',
      ),
    ),
    const UiProviderAccount(
      id: 'playtorrio_direct',
      name: 'Playtorrio Direct',
    ),
    const UiProviderAccount(id: 'torrents', name: 'Torrents'),
    UiProviderAccount(
      id: 'thirtynama',
      name: '30nama',
      login: UiProviderLogin.qr,
      buyUrl: providerBuyUrls['thirtynama'],
      loggedIn: thirtyNama.hasSessionSync,
      domain: _domainOf(
        domains,
        'thirtynama',
        'https://interface.30nama.com',
      ),
    ),
    UiProviderAccount(
      id: 'digimoviez',
      name: 'DigiMoviez',
      login: UiProviderLogin.qr,
      buyUrl: providerBuyUrls['digimoviez'],
      loggedIn: digiMoviez.hasSessionSync,
      domain: _domainOf(domains, 'digimoviez', 'https://digimoviez.com'),
    ),
    UiProviderAccount(
      id: 'film2media',
      name: 'Film2Media',
      login: UiProviderLogin.captcha,
      loggedIn: film2media.hasSessionSync,
      domain: _domainOf(domains, 'film2media', 'https://www.honaryab.top'),
    ),
    UiProviderAccount(
      id: 'valamovie',
      name: 'ValaMovie',
      login: UiProviderLogin.captcha,
      loggedIn: valaMovie.hasSessionSync,
      domain: _domainOf(domains, 'valamovie', 'https://sabznama.top'),
    ),
    UiProviderAccount(
      id: 'zarfilm',
      name: 'ZarFilm',
      login: UiProviderLogin.captcha,
      loggedIn: zarFilm.hasSessionSync,
      domain: _domainOf(domains, 'zarfilm', 'https://zarfilm.com'),
    ),
    UiProviderAccount(
      id: 'dlrooz',
      name: 'DLRooz',
      subtitle:
          'Robert Altman • ${Uri.parse(_domainOf(domains, 'dlrooz', DlRoozAccount.defaultOriginUrl)).host}',
      login: UiProviderLogin.twoStepMobile,
      loggedIn: dlRooz.hasSessionSync,
      domain: _domainOf(domains, 'dlrooz', DlRoozAccount.defaultOriginUrl),
      domainCustom: domains.provider('dlrooz') != null,
    ),
    UiProviderAccount(
      id: 'moviejavan',
      name: 'MovieJavan',
      login: UiProviderLogin.credentials,
      buyUrl: providerBuyUrls['moviejavan'],
      loggedIn: movieJavan.hasSessionSync,
      domain: _domainOf(
        domains,
        'moviejavan',
        'http://cdntmp.dnstmp10.q5eapp.ir',
      ),
    ),
    for (final (id, name, login, url) in [
      (
        SubtitleAccounts.subdl,
        'SubDL',
        UiProviderLogin.apiKey,
        'https://subdl.com/panel/api',
      ),
      (
        SubtitleAccounts.subsource,
        'SubSource',
        UiProviderLogin.apiKey,
        'https://subsource.net',
      ),
      (
        SubtitleAccounts.openSubtitles,
        'OpenSubtitles',
        UiProviderLogin.credentials,
        'https://www.opensubtitles.com',
      ),
    ])
      UiProviderAccount(
        id: id,
        name: '$name (subtitles)',
        login: login,
        buyUrl: Uri.parse(url),
        signUp: true,
        loggedIn: subtitles.hasValidSessionSync(id),
      ),
  ],
  verifySessions: <String, Future<bool> Function()>{
    'film2media': () => film2media.signedIn,
    'valamovie': () => valaMovie.signedIn,
    'zarfilm': () => zarFilm.signedIn,
    'dlrooz': () => dlRooz.signedIn,
  },
  load: () async {
    await restored;
    final states = await Future.wait<bool>(<Future<bool>>[
      subtitles.signedIn(SubtitleAccounts.ccloud),
      thirtyNama.signedIn,
      digiMoviez.signedIn,
      film2media.signedIn,
      valaMovie.signedIn,
      zarFilm.signedIn,
      dlRooz.signedIn,
      movieJavan.signedIn,
      subtitles.signedIn(SubtitleAccounts.subdl),
      subtitles.signedIn(SubtitleAccounts.subsource),
      subtitles.signedIn(SubtitleAccounts.openSubtitles),
    ]);
    return <UiProviderAccount>[
      UiProviderAccount(
        id: 'ccloud',
        name: 'CCloud',
        login: UiProviderLogin.apiKey,
        hasBuiltInKey: true,
        loggedIn: states[0],
        domain: _domainOf(
          domains,
          'ccloud',
          'https://server-hi-speed-iran.info',
        ),
      ),
      const UiProviderAccount(
        id: 'playtorrio_direct',
        name: 'Playtorrio Direct',
      ),
      const UiProviderAccount(id: 'torrents', name: 'Torrents'),
      UiProviderAccount(
        id: 'thirtynama',
        name: '30nama',
        login: UiProviderLogin.qr,
        buyUrl: providerBuyUrls['thirtynama'],
        loggedIn: states[1],
        domain: _domainOf(
          domains,
          'thirtynama',
          'https://interface.30nama.com',
        ),
      ),
      UiProviderAccount(
        id: 'digimoviez',
        name: 'DigiMoviez',
        login: UiProviderLogin.qr,
        buyUrl: providerBuyUrls['digimoviez'],
        loggedIn: states[2],
        domain: _domainOf(domains, 'digimoviez', 'https://digimoviez.com'),
      ),
      UiProviderAccount(
        id: 'film2media',
        name: 'Film2Media',
        login: UiProviderLogin.captcha,
        loggedIn: states[3],
        domain: _domainOf(domains, 'film2media', 'https://www.honaryab.top'),
      ),
      UiProviderAccount(
        id: 'valamovie',
        name: 'ValaMovie',
        login: UiProviderLogin.captcha,
        loggedIn: states[4],
        domain: _domainOf(domains, 'valamovie', 'https://sabznama.top'),
      ),
      UiProviderAccount(
        id: 'zarfilm',
        name: 'ZarFilm',
        login: UiProviderLogin.captcha,
        loggedIn: states[5],
        domain: _domainOf(domains, 'zarfilm', 'https://zarfilm.com'),
      ),
      UiProviderAccount(
        id: 'dlrooz',
        name: 'DLRooz',
        subtitle:
            'Robert Altman • ${Uri.parse(_domainOf(domains, 'dlrooz', DlRoozAccount.defaultOriginUrl)).host}',
        login: UiProviderLogin.twoStepMobile,
        loggedIn: states[6],
        domain: _domainOf(domains, 'dlrooz', DlRoozAccount.defaultOriginUrl),
        domainCustom: domains.provider('dlrooz') != null,
      ),
      UiProviderAccount(
        id: 'moviejavan',
        name: 'MovieJavan',
        login: UiProviderLogin.credentials,
        buyUrl: providerBuyUrls['moviejavan'],
        loggedIn: states[7],
        domain: _domainOf(
          domains,
          'moviejavan',
          'http://cdntmp.dnstmp10.q5eapp.ir',
        ),
      ),
      for (final (id, name, login, url, loggedIn) in [
        (
          SubtitleAccounts.subdl,
          'SubDL',
          UiProviderLogin.apiKey,
          'https://subdl.com/panel/api',
          states[8],
        ),
        (
          SubtitleAccounts.subsource,
          'SubSource',
          UiProviderLogin.apiKey,
          'https://subsource.net',
          states[9],
        ),
        (
          SubtitleAccounts.openSubtitles,
          'OpenSubtitles',
          UiProviderLogin.credentials,
          'https://www.opensubtitles.com',
          states[10],
        ),
      ])
        UiProviderAccount(
          id: id,
          name: '$name (subtitles)',
          login: login,
          buyUrl: Uri.parse(url),
          signUp: true,
          loggedIn: loggedIn,
        ),
    ];
  },
  onStartCaptcha: (id) async {
    try {
      return switch (id) {
        'film2media' => (await film2media.beginLogin()).image,
        'valamovie' => (await valaMovie.beginLogin()).image,
        'zarfilm' => (await zarFilm.beginLogin()).image,
        _ => throw UnsupportedError('Provider $id does not use CAPTCHA.'),
      };
    } on ContentSourceFailure catch (error) {
      logger.warn('$id CAPTCHA setup failed: ${error.code}: ${error.message}');
      rethrow;
    } on Object catch (error) {
      logger.warn('$id CAPTCHA setup failed: ${error.runtimeType}');
      rethrow;
    }
  },
  onSubmitCaptcha: (id, user, password, captcha) async {
    final error = switch (id) {
      'film2media' => await film2media.signIn(
        username: user,
        password: password,
        captcha: captcha,
      ),
      'valamovie' => await valaMovie.signIn(
        username: user,
        password: password,
        captcha: captcha,
      ),
      'zarfilm' => await zarFilm.signIn(
        username: user,
        password: password,
        captcha: captcha,
      ),
      _ => throw UnsupportedError('Provider $id does not use CAPTCHA.'),
    };
    if (error != null) logger.warn('$id sign-in rejected: $error');
    return error;
  },
  onStartTwoStepMobile: (id, user, password) async {
    try {
      return await switch (id) {
        'dlrooz' => () async {
          final challenge = await dlRooz.beginLogin(
            username: user,
            password: password,
          );
          return UiMobileChallenge(
            maskedHint: challenge.maskedHint,
            placeholder: challenge.placeholder,
          );
        }(),
        _ => throw UnsupportedError(
          'Provider $id does not use two-step mobile verification.',
        ),
      };
    } on ContentSourceFailure catch (error) {
      logger.warn('$id step-1 login failed: ${error.code}');
      rethrow;
    } on Object catch (error) {
      logger.warn('$id step-1 login failed: ${error.runtimeType}');
      rethrow;
    }
  },
  onSubmitTwoStepMobile: (id, mobile) async {
    final error = switch (id) {
      'dlrooz' => await dlRooz.completeLogin(mobile: mobile),
      _ => throw UnsupportedError(
        'Provider $id does not use two-step mobile verification.',
      ),
    };
    if (error != null) logger.warn('$id step-2 verification rejected');
    return error;
  },
  onCancelTwoStepMobile: (id) {
    if (id == 'dlrooz') dlRooz.cancelLogin();
  },
  onCredentials: (id, user, password) async {
    try {
      if (id == SubtitleAccounts.openSubtitles) {
        await subtitles.signInOpenSubtitles(user, password);
      } else if (id == SubtitleAccounts.ccloud) {
        await subtitles.saveKey(id, user);
        cCloud.updateApiKey(user);
        cCloudTitles.updateApiKey(user);
      } else if (id == SubtitleAccounts.subdl ||
          id == SubtitleAccounts.subsource) {
        await subtitles.saveKey(id, user);
      } else if (id == 'moviejavan') {
        await movieJavan.signIn(user, password);
      }
      return null;
    } on ContentSourceFailure catch (error) {
      logger.warn('$id sign-in failed: ${error.code}');
      return error.message;
    }
  },
  onStartQr: (id) async {
    switch (id) {
      case 'digimoviez':
        final login = await digiMoviez.startQrLogin();
        return UiQrLogin(
          code: login.code,
          url: login.url,
          expiresIn: const Duration(minutes: 2),
          pollEvery: const Duration(seconds: 2),
          onCancel: () => digiMoviez.cancelQrLogin(login.code),
        );
      case 'thirtynama':
        final login = await thirtyNama.startQrLogin();
        return UiQrLogin(
          code: login.code,
          url: login.url,
          onCancel: () => thirtyNama.cancelQrLogin(login.code),
        );
      default:
        throw UnsupportedError('Provider $id does not support QR sign-in.');
    }
  },
  onPollQr: (id, login) async {
    try {
      final done = switch (id) {
        'digimoviez' => await digiMoviez.pollQrLogin(login.code),
        'thirtynama' => await thirtyNama.pollQrLogin(login.code),
        _ => throw UnsupportedError(
          'Provider $id does not support QR sign-in.',
        ),
      };
      // Never the code or the token: only whether the sign-in went through.
      logger.debug('$id QR poll: success=$done');
      return done;
    } on Object catch (error) {
      logger.warn(
        '$id QR poll failed',
        error: error is ContentSourceFailure
            ? error.code
            : error.runtimeType.toString(),
      );
      rethrow;
    }
  },
  onLogout: (id) => switch (id) {
    'film2media' => film2media.signOut(),
    'valamovie' => valaMovie.signOut(),
    'zarfilm' => zarFilm.signOut(),
    'dlrooz' => dlRooz.signOut(),
    'thirtynama' => thirtyNama.signOut(),
    'moviejavan' => movieJavan.signOut(),
    'digimoviez' => digiMoviez.signOut(),
    SubtitleAccounts.ccloud => () async {
      await subtitles.signOut(id);
      cCloud.updateApiKey(null);
      cCloudTitles.updateApiKey(null);
    }(),
    SubtitleAccounts.subdl ||
    SubtitleAccounts.subsource ||
    SubtitleAccounts.openSubtitles => subtitles.signOut(id),
    _ => Future<void>.value(),
  },
  onBuy: (url) => openBuyUrl(url, logger),
);
