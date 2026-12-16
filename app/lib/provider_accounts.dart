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
  required SubtitleAccounts subtitles,
  required CCloudProvider cCloud,
  required CCloudProvider cCloudTitles,
  required AppLogger logger,
  required DomainSettings domains,
  Future<void>? restored,
}) => ProvidersScreen(
  buyAsQr: Platform.operatingSystem == 'tvos',
  onDomain: (id, raw) => saveDomain(() async {
    if (id == 'film2media') {
      final origin = raw == null || raw.trim().isEmpty
          ? null
          : Film2MediaAccount.validateOrigin(Uri.parse(raw)).toString();
      await domains.setProvider(id, origin);
    } else {
      await domains.setProvider(id, raw);
    }
  }),
  load: () async {
    await restored;
    return <UiProviderAccount>[
      UiProviderAccount(
        id: 'ccloud',
        name: 'CCloud',
        login: UiProviderLogin.apiKey,
        loggedIn: await subtitles.signedIn(SubtitleAccounts.ccloud),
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
        loggedIn: await thirtyNama.signedIn,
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
        loggedIn: await digiMoviez.signedIn,
        domain: _domainOf(domains, 'digimoviez', 'https://digimoviez.com'),
      ),
      UiProviderAccount(
        id: 'film2media',
        name: 'Film2Media',
        login: UiProviderLogin.captcha,
        loggedIn: await film2media.signedIn,
        domain: _domainOf(domains, 'film2media', 'https://www.honaryab.top'),
      ),
      UiProviderAccount(
        id: 'moviejavan',
        name: 'MovieJavan',
        login: UiProviderLogin.credentials,
        buyUrl: providerBuyUrls['moviejavan'],
        loggedIn: await movieJavan.signedIn,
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
          loggedIn: await subtitles.signedIn(id),
        ),
    ];
  },
  onStartCaptcha: (id) async {
    try {
      return (await film2media.beginLogin()).image;
    } on ContentSourceFailure catch (error) {
      logger.warn('$id CAPTCHA setup failed: ${error.code}: ${error.message}');
      rethrow;
    } on Object catch (error) {
      logger.warn('$id CAPTCHA setup failed: ${error.runtimeType}');
      rethrow;
    }
  },
  onSubmitCaptcha: (id, user, password, captcha) async {
    final error = await film2media.signIn(
      username: user,
      password: password,
      captcha: captcha,
    );
    if (error != null) logger.warn('$id sign-in rejected: $error');
    return error;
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
