import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import 'content_source_failure.dart';
import 'provider_http.dart';
import 'session_file.dart';
import 'stream_values.dart';

class DigiMoviezProvider implements SourceProvider {
  DigiMoviezProvider({
    required this.http,
    required this.logger,
    File? sessionFile,
    Uri? siteRoot,
    Uri? apiRoot,
    this.domain,
  }) : sessionFile = sessionFile ?? defaultSessionFile('digimoviez'),
       _siteRoot = siteRoot ?? Uri.parse('https://digimoviez.com'),
       _apiRoot = apiRoot ?? Uri.parse('https://digimoviez.com/api/app/v1');

  final ProviderHttp http;
  final AppLogger logger;
  final File sessionFile;
  final Uri _siteRoot;
  final Uri _apiRoot;

  /// The user's Providers domain, read on every request (phase 14).
  final Uri? Function()? domain;

  Uri get siteRoot =>
      rebase(_siteRoot, Uri.parse(_siteRoot.origin), domain?.call());
  Uri get apiRoot =>
      rebase(_apiRoot, Uri.parse(_apiRoot.origin), domain?.call());

  /// Route check for the DigiMoviez site host (public home page; no user
  /// credentials sent).
  List<RouteCheck> routeChecks() => hostChecks(
    siteRoot.resolve('/'),
    (r) => r.text.trim().isNotEmpty,
  );
  @override
  String get id => 'digimoviez';
  @override
  String get displayName => 'DigiMoviez';
  @override
  Future<MediaPage> browse(BrowseQuery query) async =>
      MediaPage(items: [], total: 0, hasMore: false);
  @override
  Future<MediaPage> search(String query, {int limit = 50}) async =>
      MediaPage(items: [], total: 0, hasMore: false);

  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async {
    if (item.imdbId == null) {
      throw const ContentSourceFailure.notFound('This title has no IMDb id.');
    }
    if (item.kind == MediaKind.episode &&
        (item.seasonNumber == null || item.episodeNumber == null)) {
      throw const ContentSourceFailure.notFound('Choose an episode first.');
    }
    try {
      final auth = await _sessionHeaders();
      final postId = await _locate(item);
      if (postId == null) throw const ContentSourceFailure.notFound();
      final detail = _map(
        await _traced(
          'detail',
          () => http.getJson(
            apiRoot.replace(
              path: '${apiRoot.path}/get_movie_detail',
              queryParameters: {'movie_id': postId},
            ),
            headers: {'Accept': 'application/json', ...auth},
          ),
        ),
      );
      if (detail['status'] != true) {
        throw const ContentSourceFailure.unavailable();
      }
      final specs = orderStreams(_sources(item, detail));
      if (specs.isEmpty && detail['need_subscription'] == true) {
        throw const ContentSourceFailure.subscriptionRequired();
      }
      logger.info('Resolved $id ${item.id}: ${specs.length} streams');
      return specs;
    } on ContentSourceFailure catch (error) {
      logger.warn('Resolve $id ${item.id}: ${error.code}');
      rethrow;
    }
  }

  Future<String?> _locate(MediaItem item) async {
    if (item.kind == MediaKind.movie) {
      // The `/<imdbId>/` shortcut only exists for some titles (404 for others,
      // wrong film for some); the site search below is the reliable path.
      final direct = _postId(
        await _sitePage(
          'locate-direct',
          siteRoot.resolve('/${item.imdbId}/'),
          allowNotFound: true,
        ),
        item.imdbId!,
      );
      if (direct != null) return direct;
    }
    final html =
        await _sitePage(
          'locate-search',
          siteRoot.replace(path: '/', queryParameters: {'s': item.title}),
        ) ??
        '';
    final isMovie = item.kind == MediaKind.movie;
    final pattern = isMovie
        ? RegExp(r'href="(https?://[^" ]+/[a-z0-9-]+-\d{4}/)"')
        : RegExp(r'href="(https?://[^" ]+/serie/[a-z0-9-]+/)"');
    final wanted = _slug(item.title);
    // Title-matching links first: the result page also lists unrelated
    // sidebar titles, and every candidate costs one page fetch.
    final all = pattern.allMatches(html).map((m) => m[1]!).toSet();
    final year = item.year;
    bool yearMatches(String l) => year != null && l.endsWith('-$year/');
    // ponytail: every candidate costs a ~2s page fetch and the result page
    // mixes in unrelated sidebar titles, so try the same-year, then
    // title-matching, then a few other links, at most 6 in all.
    final links = [
      ...all.where((l) => _slugMatches(l, wanted) && yearMatches(l)),
      ...all.where((l) => _slugMatches(l, wanted) && !yearMatches(l)),
      ...all.where((l) => !_slugMatches(l, wanted)),
    ].take(6);
    for (final link in links) {
      final uri = Uri.parse(link);
      if (uri.host != siteRoot.host) continue;
      final id = _postId(
        await _sitePage('locate-page', uri, allowNotFound: true),
        item.imdbId!,
      );
      if (id != null) return id;
    }
    return null;
  }

  /// A public site page, with the saved login cookie when there is one. A 401/403 here is Cloudflare's
  /// challenge, never a bad login (see [_site]).
  Future<String?> _sitePage(
    String step,
    Uri uri, {
    bool allowNotFound = false,
  }) async {
    String? cookie;
    try {
      cookie = await readSessionToken(sessionFile, 'cookie');
    } on ContentSourceFailure {
      // No site cookie saved (API-token sign-in): the page is fetched anonymously.
    }
    return _site(
      () => _traced(
        step,
        () => http.getText(
          uri,
          allowNotFound: allowNotFound,
          headers: {'Cookie': ?cookie},
        ),
      ),
    );
  }

  /// Names the failing step and the failure code in the log (no tokens or cookies).
  Future<T> _traced<T>(String step, Future<T> Function() request) async {
    try {
      return await request();
    } on ContentSourceFailure catch (error) {
      logger.warn('DigiMoviez $step failed: ${error.code}');
      rethrow;
    }
  }

  static String _slug(String title) => title
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');

  static bool _slugMatches(String link, String wanted) =>
      wanted.isNotEmpty && Uri.parse(link).path.contains(wanted);

  String? _postId(String? html, String imdbId) {
    if (html == null) return null;
    final pageImdb = RegExp(
      r'class="imdb_icon_holder" href="https://www\.imdb\.com/title/(tt\d+)',
      caseSensitive: false,
    ).firstMatch(html)?[1];
    if (pageImdb?.toLowerCase() != imdbId.toLowerCase()) return null;
    return RegExp(r'postid-(\d+)').firstMatch(html)?[1];
  }

  List<SourceSpec> _sources(MediaItem item, Map<String, dynamic> detail) {
    final specs = <SourceSpec>[];
    final seen = <Uri>{};
    void add(Object? raw, Map<String, dynamic> entry, {bool episode = false}) {
      final uri = Uri.tryParse(raw?.toString() ?? '');
      if (uri?.scheme != 'https' || !seen.add(uri!)) return;
      final quality = parseQuality(entry['quality']?.toString());
      final size = entry['size']?.toString() ?? '';
      specs.add(
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: uri,
          headers: const {'User-Agent': 'Mozilla/5.0'},
          quality: quality,
          expectedBytes: episode ? null : parseSizeBytes(size),
          fileHint: (entry['filename'] ?? entry['file_name'])?.toString(),
          label: [
            quality,
            entry['encode'] ?? entry['encoder'],
            size,
            if (entry['dubbed'] == true) 'Dubbed',
          ].whereType<String>().where((x) => x.isNotEmpty).join(' · '),
        ),
      );
    }

    if (item.kind == MediaKind.episode) {
      final named = RegExp(r'S(\d+)E(\d+)', caseSensitive: false);
      for (final rawGroup in _list(detail['serie_download_urls'])) {
        final group = _map(rawGroup);
        final season = RegExp(r'\d+')
            .firstMatch(group['season_name']?.toString() ?? '')?[0];
        for (final rawLink in _list(group['links'])) {
          final link = _map(rawLink);
          final url = link['movie']?.toString() ?? '';
          final match = named.firstMatch(
            Uri.tryParse(url)?.pathSegments.lastOrNull ?? '',
          );
          final s = int.tryParse(match?[1] ?? season ?? '');
          final e = int.tryParse(
            match?[2] ?? link['part_id']?.toString() ?? '',
          );
          if (s == item.seasonNumber && e == item.episodeNumber) {
            add(url, group, episode: true);
          }
        }
      }
    } else {
      for (final key in ['movie_download_urls', 'movie_online_urls']) {
        for (final raw in _list(detail[key])) {
          final entry = _map(raw);
          add(entry['file'], entry);
        }
      }
    }
    return specs;
  }

  /// The request headers that authenticate: the saved app API token when
  /// present, else the site login cookie saved by QR sign-in.
  Future<Map<String, String>> _sessionHeaders() async {
    try {
      return {
        'authorization': await readSessionToken(sessionFile, 'auth_token'),
      };
    } on ContentSourceFailure {
      try {
        return {'Cookie': await readSessionToken(sessionFile, 'cookie')};
      } on ContentSourceFailure {
        throw const ContentSourceFailure.authRequired(
          'Sign in to DigiMoviez with QR code in Providers to access links.',
        );
      }
    }
  }

  /// True when a saved session exists (it may still have expired).
  Future<bool> get signedIn async {
    try {
      await _sessionHeaders();
      return true;
    } on ContentSourceFailure {
      return false;
    }
  }

  /// Fast synchronous local check for whether a saved auth token or cookie exists.
  bool get hasSessionSync =>
      hasSessionTokenSync(sessionFile, 'auth_token') ||
      hasSessionTokenSync(sessionFile, 'cookie');

  Uri get _ajax => siteRoot.replace(path: '/wp-admin/admin-ajax.php');
  String? _qrNonce;
  int _loginGeneration = 0;
  String? _loginCode;
  Future<bool>? _activePoll;

  void cancelQrLogin([String? code]) {
    if (code != null && code != _loginCode) return;
    _loginGeneration++;
    _qrNonce = null;
    _loginCode = null;
    _activePoll = null;
  }

  static const _blocked =
      'DigiMoviez blocked by Cloudflare on this network. Try another network or a VPN.';

  /// Runs a site request; a 401/403 on these public pages is Cloudflare's challenge, not a bad login.
  Future<T> _site<T>(Future<T> Function() request) async {
    try {
      return await request();
    } on ContentSourceFailure catch (error) {
      if (error.code == 'provider.auth_required') {
        throw const ContentSourceFailure.accessBlocked(_blocked);
      }
      rethrow;
    }
  }

  /// Starts the site's QR sign-in: [url] is what the QR encodes, [code] the token to poll with. A phone
  /// signed in to DigiMoviez opens the URL to approve.
  Future<({String code, Uri url})> startQrLogin() async {
    cancelQrLogin();
    final generation = _loginGeneration;
    final page = await _site(
      () => http.getText(siteRoot.resolve('/account/login/')),
    );
    final nonce = RegExp(r'''var nonce = ['"]([^'"]+)''')
        .firstMatch(page ?? '')
        ?.group(1);
    if (nonce == null) {
      if ((page ?? '').contains('Just a moment')) {
        throw const ContentSourceFailure.accessBlocked(_blocked);
      }
      throw const ContentSourceFailure.invalidResponse(
        'DigiMoviez login page has no QR nonce',
      );
    }
    final reply = _map(
      await _site(
        () => http.postForm(
          _ajax,
          {'action': 'digi_qr_login_create', 'security': nonce},
          headers: {'Accept': 'application/json'},
        ),
      ),
    );
    final data = _map(reply['data']);
    final token = data['token']?.toString() ?? '';
    final url = Uri.tryParse(data['url']?.toString() ?? '');
    if (reply['success'] != true ||
        token.isEmpty ||
        url == null ||
        !url.hasScheme) {
      throw ContentSourceFailure.authRequired(
        _serverMessage(reply) ?? 'DigiMoviez did not create a QR code.',
      );
    }
    if (generation != _loginGeneration) throw const RequestCancelledException();
    _qrNonce = nonce;
    _loginCode = token;
    return (code: token, url: url);
  }

  static const _tokenKeys = [
    'auth_token',
    'token',
    'jwt',
    'access_token',
    'api_token',
  ];

  /// The session token in an approved poll reply: any of the likely keys, at the top level or under `user`.
  static String _approvedToken(Map<String, dynamic> data) {
    for (final map in [data, _map(data['user'])]) {
      for (final key in _tokenKeys) {
        final value = map[key]?.toString() ?? '';
        if (value.isNotEmpty) return value;
      }
    }
    return '';
  }

  /// `name=value; name=value` for the WordPress login cookies in the reply's Set-Cookie headers.
  static String _loginCookies(List<String> setCookies) => [
    for (final raw in setCookies)
      if (raw.startsWith('wordpress_logged_in') ||
          raw.startsWith('wordpress_sec_'))
        raw.split(';').first,
  ].join('; ');

  /// True once the phone approved [code]; the session is then saved. False while still waiting. After
  /// `logged_in` the one-time code is spent, so every outcome from then on is final (success or a failure
  /// the dialog stops on); a spent or expired code is a sign-in failure, never "title not found".
  Future<bool> pollQrLogin(String code) {
    final nonce = _qrNonce;
    if (nonce == null || code != _loginCode) {
      return Future<bool>.error(
        const ContentSourceFailure.authRequired(
          'The QR code expired. Tap to get a new one.',
        ),
      );
    }
    final generation = _loginGeneration;
    return _activePoll ??= _pollQr(code, nonce, generation).whenComplete(() {
      if (generation == _loginGeneration) _activePoll = null;
    });
  }

  Future<bool> _pollQr(String code, String nonce, int generation) async {
    final cookies = <String>[];
    final Map<String, dynamic> reply;
    try {
      reply = _map(
        await _site(
          () => http.postForm(
            _ajax,
            {'action': 'digi_qr_login_poll', 'security': nonce, 'token': code},
            headers: {'Accept': 'application/json'},
            setCookies: cookies,
          ),
        ),
      );
    } on ContentSourceFailure catch (error) {
      if (error.code == 'provider.not_found') {
        cancelQrLogin(code);
        throw const ContentSourceFailure.authRequired(
          'DigiMoviez sign-in failed: the QR code expired or was already used. Tap to get a new one.',
        );
      }
      rethrow;
    }
    if (generation != _loginGeneration) return false;
    final data = _map(reply['data']);
    final status = data['status']?.toString();
    if (status == 'logged_in') {
      final token = _approvedToken(data);
      final cookie = _loginCookies(cookies);
      if (token.isEmpty && cookie.isEmpty) {
        cancelQrLogin(code);
        // Keys only, never values: the owner's next log shows where the session is.
        logger.info(
          'DigiMoviez QR approved without a token: reply keys ${reply.keys.toList()}, '
          'data keys ${data.keys.toList()}, cookie names '
          '${[for (final c in cookies) c.split('=').first]}',
        );
        throw const ContentSourceFailure.authRequired(
          'DigiMoviez sign-in failed: it approved the login but returned no session.',
        );
      }
      final pending = File('${sessionFile.path}.$generation.pending');
      try {
        await writeSession(pending, {
          if (token.isNotEmpty) 'auth_token': token else 'cookie': cookie,
          'provider': 'digimoviez-qr',
        });
        if (generation != _loginGeneration) return false;
        pending.renameSync(sessionFile.path);
        cancelQrLogin(code);
      } finally {
        if (await pending.exists()) await pending.delete();
      }
      logger.info(
        'DigiMoviez QR sign-in saved (${token.isNotEmpty ? 'token' : 'cookie'})',
      );
      return true;
    }
    if (status == 'expired') {
      cancelQrLogin(code);
      throw const ContentSourceFailure.authRequired(
        'The QR code expired. Tap to get a new one.',
      );
    }
    if (reply['success'] != true && status == null) {
      cancelQrLogin(code);
      throw ContentSourceFailure.authRequired(
        'DigiMoviez sign-in failed: ${_serverMessage(reply) ?? 'it rejected the QR login.'}',
      );
    }
    return false;
  }

  static String? _serverMessage(Map<String, dynamic> reply) {
    final data = reply['data'];
    final text = (data is Map ? data['message'] : data) ?? reply['message'];
    return text is String && text.trim().isNotEmpty ? text.trim() : null;
  }

  Future<void> signOut() {
    cancelQrLogin();
    return deleteSession(sessionFile);
  }

  @override
  Future<void> dispose() async {
    cancelQrLogin();
    http.close();
  }
}

Map<String, dynamic> _map(Object? value) =>
    value is Map ? value.map((key, item) => MapEntry('$key', item)) : {};
List<dynamic> _list(Object? value) => value is List ? value : [];
