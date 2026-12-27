import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:html/parser.dart' as html;

import 'content_source_failure.dart';
import 'provider_http.dart';
import 'session_file.dart';

/// A fresh, human-solvable PNG CAPTCHA image returned by ZarFilm's login page.
class ZarFilmCaptcha {
  const ZarFilmCaptcha(this.image);

  final Uint8List image;
}

/// Native, browserless single-domain account flow for ZarFilm (`zarfilm.com`).
///
/// Mirrors [Film2MediaAccount] and [ValaMovieAccount]: zero WebView, zero
/// Chromium, zero Playwright, and zero CAPTCHA solver. Credentials are posted
/// only to the same-origin HTTPS form action on `/account/?tab=login`.
class ZarFilmAccount {
  ZarFilmAccount({
    required this.http,
    File? sessionFile,
    this._domain,
  }) : sessionFile = sessionFile ?? defaultSessionFile('zarfilm');

  final ProviderHttp http;
  final File sessionFile;
  final Uri? Function()? _domain;

  Uri? _activeOrigin;
  _ZarFilmChallengeState? _challenge;
  final List<_ZarCookie> _cookies = [];
  int _sessionRevision = 0;
  DateTime? _lastVerifiedAt;
  int _lastVerifiedRevision = -1;

  int get sessionRevision => _sessionRevision;

  static const _defaultOrigin = 'https://zarfilm.com';
  static const _maxCaptchaBytes = 512 * 1024;
  static const _pngSignature = [137, 80, 78, 71, 13, 10, 26, 10];
  static const _verifyCacheTtl = Duration(seconds: 30);

  Uri get origin => _validatedOrigin(_domain?.call());

  static Uri validateOrigin(Uri? configured) => _validatedOrigin(configured);

  static Uri _validatedOrigin(Uri? configured) {
    final value = configured ?? Uri.parse(_defaultOrigin);
    final normalized = value.hasScheme
        ? value
        : Uri.parse('https://${value.toString()}');
    if (normalized.scheme != 'https' ||
        normalized.host.isEmpty ||
        normalized.userInfo.isNotEmpty ||
        normalized.hasQuery ||
        normalized.hasFragment ||
        (normalized.path != '/' && normalized.path.isNotEmpty)) {
      throw const FormatException('ZarFilm requires a safe HTTPS origin.');
    }
    return normalized.replace(path: '', query: null, fragment: null);
  }

  /// Fast synchronous local check for whether a non-expired WordPress login
  /// cookie exists for the current origin (no network calls).
  bool get hasSessionSync {
    try {
      final current = origin;
      if (_activeOrigin == current && _hasLoginCookieOn(current)) {
        return true;
      }
      if (!sessionFile.existsSync()) return false;
      final saved = jsonDecode(sessionFile.readAsStringSync());
      if (saved is! Map || saved['origin'] != current.origin) return false;
      final rawCookies = saved['cookies'];
      if (rawCookies is! String) return false;
      final decoded = jsonDecode(rawCookies);
      if (decoded is! List) return false;
      for (final item in decoded) {
        if (item is! Map) continue;
        final cookie = _ZarCookie.fromJson(item);
        if (cookie.name.startsWith('wordpress_logged_in') &&
            cookie.applies(current)) {
          return true;
        }
      }
      return false;
    } on Object {
      return false;
    }
  }

  /// True when a site-scoped WordPress login cookie exists and `/` confirms
  /// the signed-in logout marker with no `/account/?tab=login` prompt.
  Future<bool> get signedIn async {
    try {
      await _prepareOrigin();
      if (!await sessionFile.exists()) return false;
      final saved = jsonDecode(await sessionFile.readAsString());
      if (saved is! Map || saved['origin'] != origin.origin) {
        await signOut();
        return false;
      }
      return _hasLoginCookieOn(origin) && await _verifySession();
    } on FormatException {
      await signOut();
      return false;
    } on Object {
      await signOut();
      return false;
    }
  }

  /// Loads `/account/?tab=login`, selects `#login_login_form_zarfilm`, fetches
  /// the PNG CAPTCHA image, and keeps volatile form state strictly in memory.
  Future<ZarFilmCaptcha> beginLogin() async {
    _sessionRevision++;
    _invalidateVerifyCache();
    await _prepareOrigin();
    _challenge = null;
    _cookies.clear();

    final loginUri = origin.replace(
      path: '/account/',
      queryParameters: const {'tab': 'login'},
    );
    final page = await _getFollowingRedirects(loginUri);
    if (page.statusCode != 200 || page.contentType != 'text/html') {
      throw const ContentSourceFailure.invalidResponse();
    }
    final htmlBody = utf8.decode(page.body, allowMalformed: true);
    _assertNotBlocked(htmlBody);
    if (!_sameOrigin(page.uri)) {
      throw const ContentSourceFailure.authRequired();
    }

    final document = html.parse(htmlBody);
    final form = document.querySelector('#login_login_form_zarfilm') ??
        document.querySelectorAll('form').where((candidate) {
          return candidate.querySelector('input[name="security_login"]') !=
              null;
        }).firstOrNull;
    if (form == null || form.attributes['method']?.toLowerCase() != 'post') {
      throw const ContentSourceFailure.invalidResponse();
    }
    final actionAttr = form.attributes['action'];
    final action = actionAttr == null || actionAttr.isEmpty
        ? page.uri
        : page.uri.resolve(actionAttr).removeFragment();
    if (!_sameOrigin(action) || action.origin != page.uri.origin) {
      throw const ContentSourceFailure.authRequired();
    }

    final fields = <String, String>{};
    for (final input in form.querySelectorAll('input[name]')) {
      final name = input.attributes['name']!;
      fields[name] = input.attributes['value'] ?? '';
    }
    final submit = form.querySelector('button[name][type="submit"]');
    if (submit != null) {
      fields[submit.attributes['name']!] = submit.attributes['value'] ?? '';
    }

    final usernameField = _findField(fields.keys, const [
      'username',
      'user',
      'log',
      'email',
    ]);
    final passwordField = _findField(fields.keys, const [
      'password',
      'pass',
      'pwd',
    ]);
    final captchaField = _findField(fields.keys, const [
      'captcha',
      'challenge_captcha',
    ]);
    final imageRaw = form
        .querySelector('img[src*="auth_captcha"]')
        ?.attributes['src']
        ?.trim();
    if (usernameField == null ||
        passwordField == null ||
        captchaField == null ||
        imageRaw == null ||
        imageRaw.isEmpty) {
      throw const ContentSourceFailure.invalidResponse();
    }

    final imageUri = page.uri.resolve(imageRaw).removeFragment();
    if (!_sameOrigin(imageUri) || imageUri.origin != page.uri.origin) {
      throw const ContentSourceFailure.authRequired();
    }
    final imageBytes = await _fetchCaptchaImage(imageUri, page.uri);

    _challenge = _ZarFilmChallengeState(
      action: action,
      loginPage: page.uri,
      captchaUri: imageUri,
      fields: Map.unmodifiable(fields),
      usernameField: usernameField,
      passwordField: passwordField,
      captchaField: captchaField,
    );
    return ZarFilmCaptcha(imageBytes);
  }

  /// Refreshes the PNG CAPTCHA by appending `rnd=<unix-ms>` (matching
  /// ZarFilm's `templates/auth/tabs.js`), or restarts [beginLogin].
  Future<ZarFilmCaptcha> refreshCaptcha() async {
    final current = _challenge;
    if (current == null) return beginLogin();
    final refreshed = current.captchaUri.replace(
      queryParameters: {
        ...current.captchaUri.queryParameters,
        'rnd': DateTime.now().millisecondsSinceEpoch.toString(),
      },
    );
    final imageBytes = await _fetchCaptchaImage(refreshed, current.loginPage);
    return ZarFilmCaptcha(imageBytes);
  }

  /// Returns `null` on verified sign-in; otherwise returns a safe UI error.
  Future<String?> signIn({
    required String username,
    required String password,
    required String captcha,
  }) async {
    await _prepareOrigin();
    final current = _challenge;
    if (current == null) return 'Refresh the CAPTCHA and try again.';
    if (username.trim().isEmpty || password.isEmpty || captcha.trim().isEmpty) {
      return 'Enter your username, password, and CAPTCHA.';
    }
    final fields = <String, String>{
      ...current.fields,
      current.usernameField: username.trim(),
      current.passwordField: password,
      current.captchaField: captcha.trim(),
    };
    _challenge = null;
    var verified = false;
    try {
      final response = await http.sendWithoutRedirects(
        'POST',
        current.action,
        headers: {
          ..._cookieHeader(current.action),
          'Content-Type': 'application/x-www-form-urlencoded',
          'Origin': current.action.origin,
          'Referer': current.loginPage.toString(),
        },
        body: utf8.encode(_formEncode(fields)),
      );
      _storeCookies(current.action, response.setCookies);
      final bodyText = utf8.decode(response.body, allowMalformed: true);
      _assertNotBlocked(bodyText);
      if (response.statusCode == 200) {
        return 'ZarFilm rejected the sign-in form. Refresh the CAPTCHA and check your credentials.';
      }
      if ((response.statusCode != 302 && response.statusCode != 303) ||
          response.location == null) {
        return 'ZarFilm sign-in returned HTTP ${response.statusCode}.';
      }
      final next = _resolveAllowed(current.action, response.location!);
      await _getFollowingRedirects(next);
      if (!_hasLoginCookieOn(origin) || !await _verifySession()) {
        return 'Sign-in could not be verified. Refresh the CAPTCHA and try again.';
      }
      _sessionRevision++;
      _lastVerifiedRevision = _sessionRevision;
      _lastVerifiedAt = DateTime.now();
      await _saveSession();
      verified = true;
      return null;
    } on ContentSourceFailure catch (error) {
      return error.message;
    } finally {
      if (!verified) {
        _cookies.clear();
        _invalidateVerifyCache();
      }
    }
  }

  Future<void> signOut() async {
    _sessionRevision++;
    _challenge = null;
    _cookies.clear();
    _invalidateVerifyCache();
    await deleteSession(sessionFile);
  }

  /// Authenticated first-party GET for search HTML and detail pages.
  Future<ProviderHttpResponse> getAuthenticated(
    Uri uri, {
    int maxBytes = 6 * 1024 * 1024,
  }) async {
    final targetOrigin = await _requireVerifiedSession(uri);
    final endpoint = uri.replace(
      host: targetOrigin.host,
      port: targetOrigin.port,
    );
    final response = await _getFollowingRedirects(
      endpoint,
      maxBytes: maxBytes,
      headers: {'Referer': '${targetOrigin.origin}/'},
    );
    await _checkStatus(response.statusCode);
    final bodyText = utf8.decode(response.body, allowMalformed: true);
    _assertNotBlocked(bodyText);
    if (response.contentType == 'text/html' &&
        response.uri.path.startsWith('/account') &&
        _hasLoginForm(bodyText)) {
      await signOut();
      throw const ContentSourceFailure.authRequired();
    }
    return ProviderHttpResponse(
      statusCode: response.statusCode,
      location: response.location,
      contentType: response.contentType,
      body: response.body,
    );
  }

  /// Authenticated same-origin form POST (e.g., `action=searchajaxstr`).
  Future<ProviderHttpResponse> postAuthenticatedForm(
    Uri uri,
    Map<String, String> fields, {
    int maxBytes = 4 * 1024 * 1024,
  }) async {
    final targetOrigin = await _requireVerifiedSession(uri);
    final endpoint = uri.replace(
      host: targetOrigin.host,
      port: targetOrigin.port,
    );
    final response = await http.sendWithoutRedirects(
      'POST',
      endpoint,
      headers: {
        ..._cookieHeader(endpoint),
        'Content-Type': 'application/x-www-form-urlencoded',
        'Origin': targetOrigin.origin,
        'Referer': '${targetOrigin.origin}/',
        'X-Requested-With': 'XMLHttpRequest',
      },
      body: utf8.encode(_formEncode(fields)),
      maxBodyBytes: maxBytes,
    );
    _storeCookies(endpoint, response.setCookies);
    await _checkStatus(response.statusCode);
    final bodyText = utf8.decode(response.body, allowMalformed: true);
    _assertNotBlocked(bodyText);
    if ((response.statusCode >= 300 && response.statusCode < 400) ||
        (response.contentType == 'text/html' && _hasLoginForm(bodyText))) {
      await signOut();
      throw const ContentSourceFailure.authRequired();
    }
    return response;
  }

  Future<Uint8List> _fetchCaptchaImage(Uri imageUri, Uri referer) async {
    final response = await _getFollowingRedirects(
      imageUri,
      maxBytes: _maxCaptchaBytes,
      headers: {'Referer': referer.toString(), 'Cache-Control': 'no-cache'},
    );
    if (response.statusCode != 200 ||
        !_sameOrigin(response.uri) ||
        response.contentType != 'image/png' ||
        !_isPng(response.body)) {
      throw const ContentSourceFailure.invalidResponse();
    }
    return response.body;
  }

  Future<void> _checkStatus(int status) async {
    if (status == 401) {
      await signOut();
      throw const ContentSourceFailure.authRequired();
    }
    if (status == 403) {
      throw const ContentSourceFailure.unavailable(403);
    }
    if (status == 404) {
      throw const ContentSourceFailure.notFound();
    }
    if (status == 429) {
      throw const ContentSourceFailure.quotaReached(429);
    }
    if (status >= 400) {
      throw ContentSourceFailure.unavailable(status);
    }
  }

  Future<Uri> _requireVerifiedSession(Uri uri) async {
    await _prepareOrigin();
    if (!_sameOrigin(uri)) {
      throw const ContentSourceFailure.authRequired(
        'ZarFilm credentials are restricted to the configured site origin.',
      );
    }
    if (!_hasLoginCookieOn(origin)) {
      throw const ContentSourceFailure.authRequired();
    }
    if (!await _verifySession()) {
      if (_challenge == null) await signOut();
      throw const ContentSourceFailure.authRequired();
    }
    return origin;
  }

  Future<bool> _verifySession() async {
    final checkedAt = _lastVerifiedAt;
    if (_lastVerifiedRevision == _sessionRevision &&
        checkedAt != null &&
        DateTime.now().difference(checkedAt) < _verifyCacheTtl &&
        _hasLoginCookieOn(origin)) {
      return true;
    }
    try {
      final home = await _getFollowingRedirects(origin.resolve('/'));
      if (home.statusCode != 200 ||
          !_sameOrigin(home.uri) ||
          home.contentType != 'text/html') {
        return false;
      }
      final body = utf8.decode(home.body, allowMalformed: true);
      if (hasChallenge(body)) return false;
      final ok = hasSignedInHomeMarker(body) && _hasLoginCookieOn(home.uri);
      if (ok) {
        _lastVerifiedRevision = _sessionRevision;
        _lastVerifiedAt = DateTime.now();
      }
      return ok;
    } on Object {
      return false;
    }
  }

  /// Signed-in `/` carries a WordPress logout URL / `خروج` and omits the
  /// `/account/?tab=login` link.
  static bool hasSignedInHomeMarker(String body) =>
      (body.contains('wp-login.php?action=logout') || body.contains('خروج')) &&
      !body.contains('/account/?tab=login');

  static bool _hasLoginForm(String body) =>
      html.parse(body).querySelector('#login_login_form_zarfilm') != null;

  /// Defensive fail-closed detector for unexpected anti-bot gates.
  static bool hasChallenge(String body) =>
      body.contains('anubis_challenge') ||
      body.contains('.within.website/x/cmd/anubis') ||
      body.contains('cf-challenge') ||
      body.contains('challenges.cloudflare.com/turnstile');

  static void _assertNotBlocked(String body) {
    if (hasChallenge(body)) {
      throw const ContentSourceFailure.accessBlocked(
        'ZarFilm requires a browser challenge on this route.',
      );
    }
  }

  void _invalidateVerifyCache() {
    _lastVerifiedAt = null;
    _lastVerifiedRevision = -1;
  }

  Future<void> _prepareOrigin() async {
    final next = origin;
    if (_activeOrigin != null && _activeOrigin != next) {
      _sessionRevision++;
      _challenge = null;
      _cookies.clear();
      _invalidateVerifyCache();
      await deleteSession(sessionFile);
    }
    _activeOrigin = next;
    if (_cookies.isEmpty && await sessionFile.exists()) {
      try {
        final saved = jsonDecode(await sessionFile.readAsString());
        if (saved is Map && saved['origin'] == next.origin) {
          _loadCookies(saved['cookies']);
        }
      } catch (_) {
        await deleteSession(sessionFile);
      }
    }
  }

  Future<_ZarResponse> _getFollowingRedirects(
    Uri initial, {
    int maxBytes = 6 * 1024 * 1024,
    Map<String, String> headers = const {},
  }) async {
    var uri = _resolveAllowed(initial, '');
    const maxRedirects = 10;
    for (var hop = 0; hop <= maxRedirects; hop++) {
      final response = await http.sendWithoutRedirects(
        'GET',
        uri,
        headers: {
          ..._cookieHeader(uri),
          if (uri.origin == initial.origin) ...headers,
        },
        maxBodyBytes: maxBytes,
      );
      _storeCookies(uri, response.setCookies);
      if (response.statusCode < 300 || response.statusCode >= 400) {
        return _ZarResponse(
          uri,
          response.statusCode,
          response.location,
          response.contentType,
          response.body,
        );
      }
      if (response.location == null || hop == maxRedirects) {
        throw const ContentSourceFailure.invalidResponse();
      }
      uri = _resolveAllowed(uri, response.location!);
    }
    throw const ContentSourceFailure.invalidResponse();
  }

  Uri _resolveAllowed(Uri base, String location) {
    final target = (location.isEmpty ? base : base.resolve(location))
        .removeFragment();
    if (!_sameOrigin(target)) {
      throw ContentSourceFailure.accessBlocked(
        'ZarFilm blocked a redirect from ${base.host} to '
        '${target.host.isEmpty ? "an invalid host" : target.host} '
        '(${target.scheme.toUpperCase()}, port ${target.port}).',
      );
    }
    return target;
  }

  bool _sameOrigin(Uri uri) => isSiteOrigin(origin, uri);

  static bool isSiteOrigin(Uri configured, Uri uri) {
    return uri.scheme == 'https' &&
        uri.port == configured.port &&
        uri.userInfo.isEmpty &&
        (uri.host.toLowerCase() == configured.host.toLowerCase() ||
            uri.host.toLowerCase() == 'www.${configured.host.toLowerCase()}' ||
            'www.${uri.host.toLowerCase()}' == configured.host.toLowerCase());
  }

  static bool _isPng(Uint8List bytes) {
    if (bytes.length < _pngSignature.length) return false;
    for (var i = 0; i < _pngSignature.length; i++) {
      if (bytes[i] != _pngSignature[i]) return false;
    }
    return true;
  }

  bool _hasLoginCookieOn(Uri target) => _cookies.any(
    (cookie) =>
        cookie.name.startsWith('wordpress_logged_in') && cookie.applies(target),
  );

  Map<String, String> _cookieHeader(Uri uri) {
    final applicable = _cookies.where((cookie) => cookie.applies(uri)).toList();
    if (applicable.isEmpty) return const {};
    return {
      'Cookie': applicable
          .map((cookie) => '${cookie.name}=${cookie.value}')
          .join('; '),
    };
  }

  void _storeCookies(Uri uri, List<String> values) {
    final now = DateTime.now();
    for (final raw in values) {
      final Cookie cookie;
      try {
        cookie = Cookie.fromSetCookieValue(raw);
      } on HttpException {
        continue;
      }
      final domain = uri.host.toLowerCase();
      final isHostPrefix = cookie.name.startsWith('__Host-');
      final declaredDomain = cookie.domain
          ?.replaceFirst(RegExp(r'^\.'), '')
          .toLowerCase();
      if (declaredDomain != null && declaredDomain.isNotEmpty) {
        if (isHostPrefix ||
            (domain != declaredDomain && !domain.endsWith('.$declaredDomain'))) {
          continue;
        }
      }
      final path = cookie.path?.startsWith('/') == true
          ? cookie.path!
          : _defaultCookiePath(uri.path);
      if (isHostPrefix && (path != '/' || !cookie.secure)) continue;
      final maxAge = cookie.maxAge;
      final expires = maxAge == null
          ? cookie.expires
          : now.add(Duration(seconds: maxAge));
      _cookies.removeWhere(
        (saved) =>
            saved.name == cookie.name &&
            saved.domain == domain &&
            saved.path == path,
      );
      if (expires == null || expires.isAfter(now)) {
        _cookies.add(
          _ZarCookie(
            cookie.name,
            cookie.value,
            domain,
            path,
            cookie.secure,
            true,
            expires,
          ),
        );
      }
    }
  }

  Future<void> _saveSession() async {
    await writeSession(sessionFile, {
      'origin': origin.origin,
      'cookies': jsonEncode(
        _cookies
            .where(
              (cookie) =>
                  isSiteOrigin(origin, origin.replace(host: cookie.domain)),
            )
            .map((cookie) => cookie.toJson())
            .toList(),
      ),
    });
  }

  void _loadCookies(Object? raw) {
    if (raw is! String) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      for (final item in decoded) {
        if (item is Map) _cookies.add(_ZarCookie.fromJson(item));
      }
    } catch (_) {}
  }
}

String? _findField(Iterable<String> names, List<String> candidates) {
  for (final candidate in candidates) {
    for (final name in names) {
      if (name.toLowerCase() == candidate) return name;
    }
  }
  return null;
}

String _formEncode(Map<String, String> fields) => fields.entries
    .map(
      (entry) =>
          '${Uri.encodeQueryComponent(entry.key)}=${Uri.encodeQueryComponent(entry.value)}',
    )
    .join('&');

String _defaultCookiePath(String path) {
  final slash = path.lastIndexOf('/');
  return slash <= 0 ? '/' : path.substring(0, slash);
}

class _ZarFilmChallengeState {
  const _ZarFilmChallengeState({
    required this.action,
    required this.loginPage,
    required this.captchaUri,
    required this.fields,
    required this.usernameField,
    required this.passwordField,
    required this.captchaField,
  });

  final Uri action;
  final Uri loginPage;
  final Uri captchaUri;
  final Map<String, String> fields;
  final String usernameField;
  final String passwordField;
  final String captchaField;
}

class _ZarResponse {
  const _ZarResponse(
    this.uri,
    this.statusCode,
    this.location,
    this.contentType,
    this.body,
  );

  final Uri uri;
  final int statusCode;
  final String? location;
  final String? contentType;
  final Uint8List body;
}

class _ZarCookie {
  const _ZarCookie(
    this.name,
    this.value,
    this.domain,
    this.path,
    this.secure,
    this.hostOnly,
    this.expires,
  );

  final String name;
  final String value;
  final String domain;
  final String path;
  final bool secure;
  final bool hostOnly;
  final DateTime? expires;

  bool applies(Uri uri) {
    final host = uri.host.toLowerCase();
    final effectivePath = uri.path.isEmpty ? '/' : uri.path;
    final domainMatches = hostOnly
        ? host == domain
        : host == domain || host.endsWith('.$domain');
    final pathMatches =
        effectivePath == path ||
        effectivePath.startsWith(path.endsWith('/') ? path : '$path/');
    return domainMatches &&
        pathMatches &&
        (!secure || uri.scheme == 'https') &&
        (expires == null || expires!.isAfter(DateTime.now()));
  }

  Map<String, Object?> toJson() => {
    'name': name,
    'value': value,
    'domain': domain,
    'path': path,
    'secure': secure,
    'hostOnly': hostOnly,
    'expires': expires?.toIso8601String(),
  };

  factory _ZarCookie.fromJson(Map item) => _ZarCookie(
    item['name'] as String,
    item['value'] as String,
    item['domain'] as String,
    item['path'] as String,
    item['secure'] as bool,
    item['hostOnly'] as bool,
    item['expires'] is String
        ? DateTime.tryParse(item['expires'] as String)
        : null,
  );
}
