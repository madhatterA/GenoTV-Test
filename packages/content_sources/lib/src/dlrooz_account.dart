import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:contracts/contracts.dart' show ProviderSubtitleSpec;
import 'package:html/parser.dart' as html;

import 'content_source_failure.dart';
import 'provider_http.dart';
import 'session_file.dart';

/// Step-2 mobile-number verification challenge returned by DLRooz
/// (DLRooz / Robert Altman) after submitting valid username and password.
class DlRoozMobileChallenge {
  const DlRoozMobileChallenge({
    required this.maskedHint,
    required this.placeholder,
  });

  /// Tooltip guidance from the site (e.g. masked number + "no SMS is sent").
  final String maskedHint;

  /// Masked mobile placeholder (e.g. `0912***3203`).
  final String placeholder;
}

/// Native, browserless two-step account flow for DLRooz (Robert Altman)
/// (`danny.robert-altman.com` / `robert-altman.com`).
///
/// Mirrors [ZarFilmAccount] with a scoped host-only cookie jar persisted to
/// [sessionFile]. Credentials, mobile numbers, `recaptchaPass`, and cookies
/// are never logged.
class DlRoozAccount {
  DlRoozAccount({
    required this.http,
    File? sessionFile,
    this._domain,
  }) : sessionFile = sessionFile ?? defaultSessionFile('dlrooz');

  static const providerId = 'dlrooz';
  static const defaultOriginUrl = 'https://danny.robert-altman.com';
  static const _maxSubtitleBytes = 5 * 1024 * 1024;
  static const _verifyCacheTtl = Duration(seconds: 30);

  final ProviderHttp http;
  final File sessionFile;
  final Uri? Function()? _domain;

  Uri? _activeOrigin;
  _DlRoozChallengeState? _challenge;
  final List<_DlCookie> _cookies = [];
  int _sessionRevision = 0;
  DateTime? _lastVerifiedAt;
  int _lastVerifiedRevision = -1;
  bool _loadedFromDisk = false;

  int get sessionRevision => _sessionRevision;

  Uri get origin => _validatedOrigin(_domain?.call());

  /// Fast local check indicating whether a `cf` session cookie file exists on
  /// disk or in memory (does not perform network requests).
  bool get hasSessionCookie =>
      _hasLoginCookieOn(origin) || sessionFile.existsSync();

  /// Fast synchronous local check for whether a non-expired `cf` session cookie
  /// matching the current origin exists in memory or on disk (no network calls).
  bool get hasSessionSync {
    try {
      final current = origin;
      if (_activeOrigin == current && _hasLoginCookieOn(current)) return true;
      if (!sessionFile.existsSync()) return false;
      final raw = jsonDecode(sessionFile.readAsStringSync());
      if (raw is! Map || raw['origin'] != current.origin) return false;
      final list = raw['cookies'];
      if (list is! List) return false;
      for (final item in list) {
        if (item is! Map) continue;
        final cookie = _DlCookie.fromJson(item);
        if (cookie != null &&
            cookie.name == 'cf' &&
            !cookie.isExpired &&
            cookie.applies(current)) {
          return true;
        }
      }
      return false;
    } on Object {
      return false;
    }
  }

  static Uri validateOrigin(Uri? configured) => _validatedOrigin(configured);

  static Uri _validatedOrigin(Uri? configured) {
    final value = configured ?? Uri.parse(defaultOriginUrl);
    final normalized = value.hasScheme
        ? value
        : Uri.parse('https://${value.toString()}');
    if (normalized.scheme != 'https' ||
        normalized.host.isEmpty ||
        normalized.userInfo.isNotEmpty ||
        normalized.hasQuery ||
        normalized.hasFragment ||
        (normalized.path != '/' && normalized.path.isNotEmpty)) {
      throw const FormatException(
        'DLRooz requires a safe HTTPS origin.',
      );
    }
    return normalized.replace(path: '', query: null, fragment: null);
  }

  static bool isSiteOrigin(Uri siteOrigin, Uri candidate) =>
      candidate.scheme == 'https' &&
      candidate.origin == siteOrigin.origin &&
      candidate.userInfo.isEmpty;

  /// True when a saved session matches the current origin, has a live `cf`
  /// cookie, and `GET /?refresh` confirms the signed-in logout marker.
  Future<bool> get signedIn async {
    try {
      await _prepareOrigin();
      if (!_hasLoginCookieOn(origin)) return false;
      return await _verifySession();
    } on FormatException {
      await signOut();
      return false;
    } on Object {
      return false;
    }
  }

  /// Step 1 of the two-step login: pre-warms `/user/login/?scr=1`, posts
  /// `username` + `password` as `multipart/form-data`, and parses the hidden
  /// `recaptchaPass` + masked mobile-number hint for step 2.
  Future<DlRoozMobileChallenge> beginLogin({
    required String username,
    required String password,
  }) async {
    _sessionRevision++;
    _invalidateVerifyCache();
    await _prepareOrigin();
    _challenge = null;
    _cookies.clear();

    final trimmedUser = username.trim();
    if (trimmedUser.isEmpty || password.isEmpty) {
      throw const ContentSourceFailure.authRequired(
        'Enter your username/email and password.',
      );
    }

    final loginPageUri = origin.replace(
      path: '/user/login/',
      queryParameters: const {'scr': '1'},
    );
    final warm = await _getFollowingRedirects(loginPageUri);
    if (warm.statusCode == 403) {
      throw const ContentSourceFailure.accessBlocked(
        'DLRooz blocked the login page.',
      );
    }
    if (warm.statusCode == 429) {
      throw const ContentSourceFailure.quotaReached(429);
    }
    if (warm.statusCode != 200) {
      throw const ContentSourceFailure.invalidResponse(
        'Could not load the DLRooz login page.',
      );
    }
    final warmText = utf8.decode(warm.body, allowMalformed: true);
    _assertNotBlocked(warmText);

    final ajaxUri = origin.replace(
      path: '/user/login/',
      queryParameters: {
        'ajax': DateTime.now().millisecondsSinceEpoch.toString(),
        'scr': '1',
      },
    );
    final boundary = _newBoundary();
    final step1 = await http.sendWithoutRedirects(
      'POST',
      ajaxUri,
      headers: {
        ..._cookieHeader(ajaxUri),
        'Content-Type': 'multipart/form-data; boundary=$boundary',
        'Origin': origin.origin,
        'Referer': loginPageUri.toString(),
        'X-Requested-With': 'XMLHttpRequest',
      },
      body: buildMultipartFormData({
        'username': trimmedUser,
        'password': password,
      }, boundary),
    );
    _storeCookies(ajaxUri, step1.setCookies);
    if (step1.statusCode == 403) {
      throw const ContentSourceFailure.accessBlocked(
        'DLRooz blocked the login request.',
      );
    }
    if (step1.statusCode == 429) {
      throw const ContentSourceFailure.quotaReached(429);
    }
    if (step1.statusCode != 200) {
      throw ContentSourceFailure.unavailable(step1.statusCode);
    }

    final bodyText = utf8.decode(step1.body, allowMalformed: true);
    _assertNotBlocked(bodyText);

    final parsed = parseStep1Response(bodyText);
    if (parsed == null) {
      final err = _extractAlertError(bodyText);
      throw ContentSourceFailure.authRequired(
        err ?? 'Invalid username or password. Please check your credentials.',
      );
    }

    _challenge = _DlRoozChallengeState(
      actionOrigin: origin,
      loginPageUri: loginPageUri,
      username: parsed.username.isNotEmpty ? parsed.username : trimmedUser,
      password: parsed.password.isNotEmpty ? parsed.password : password,
      recaptchaPass: parsed.recaptchaPass,
    );
    return DlRoozMobileChallenge(
      maskedHint: parsed.maskedHint,
      placeholder: parsed.placeholder,
    );
  }

  /// Step 2 of the two-step login: submits `username`, `password`,
  /// `recaptchaPass`, and user-entered full `mobile` number. Never auto-retries.
  ///
  /// Returns `null` on verified sign-in, or a safe user-facing error message.
  Future<String?> completeLogin({required String mobile}) async {
    await _prepareOrigin();
    final current = _challenge;
    if (current == null || current.actionOrigin != origin) {
      _challenge = null;
      return 'Login session expired. Enter your username and password again.';
    }
    final cleanedMobile = mobile.trim();
    if (cleanedMobile.isEmpty) {
      return 'Enter your full mobile number.';
    }

    // Consume the volatile challenge state immediately so it is never replayed.
    _challenge = null;

    final ajaxUri = origin.replace(
      path: '/user/login/',
      queryParameters: {
        'ajax': DateTime.now().millisecondsSinceEpoch.toString(),
        'scr': '1',
      },
    );
    var verified = false;
    try {
      final boundary = _newBoundary();
      final response = await http.sendWithoutRedirects(
        'POST',
        ajaxUri,
        headers: {
          ..._cookieHeader(ajaxUri),
          'Content-Type': 'multipart/form-data; boundary=$boundary',
          'Origin': origin.origin,
          'Referer': current.loginPageUri.toString(),
          'X-Requested-With': 'XMLHttpRequest',
        },
        body: buildMultipartFormData({
          'username': current.username,
          'password': current.password,
          'recaptchaPass': current.recaptchaPass,
          'mobile': cleanedMobile,
        }, boundary),
      );
      _storeCookies(ajaxUri, response.setCookies);
      final bodyText = utf8.decode(response.body, allowMalformed: true);
      _assertNotBlocked(bodyText);

      if (response.statusCode == 403) {
        return 'DLRooz blocked this login attempt. Try again later.';
      }
      if (response.statusCode == 429) {
        return 'Too many login attempts. Please wait and try again.';
      }
      if (response.statusCode != 200 &&
          response.statusCode != 302 &&
          response.statusCode != 303) {
        return 'Sign-in returned HTTP ${response.statusCode}.';
      }

      if (!_hasLoginCookieOn(origin)) {
        final err = _extractAlertError(bodyText);
        return err ??
            'Mobile verification failed. Check the full number and try again.';
      }

      if (!await _verifySession(force: true)) {
        return 'Sign-in could not be verified. Please try again.';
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

  /// Clears any pending in-memory step-2 challenge state.
  void cancelLogin() {
    _challenge = null;
  }

  Future<void> signOut() async {
    _sessionRevision++;
    _challenge = null;
    _cookies.clear();
    _loadedFromDisk = true;
    _invalidateVerifyCache();
    await deleteSession(sessionFile);
  }

  /// Authenticated same-origin GET for search and detail HTML pages.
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
        (response.uri.path.startsWith('/user/login') ||
            _hasLoginForm(bodyText))) {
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

  /// Resolves a `/dln/<token>/...` URL via a single authenticated `GET` with
  /// redirects disabled, returning the cookie-less HTTPS CDN URL (e.g.
  /// `https://*.content-amazon.com/dl/...`).
  Future<Uri> resolveDownloadRedirect(Uri dlnUri) async {
    final targetOrigin = await _requireVerifiedSession(dlnUri);
    if (!dlnUri.path.startsWith('/dln/')) {
      throw const ContentSourceFailure.invalidResponse(
        'Invalid DLRooz media redirect URL.',
      );
    }
    final endpoint = dlnUri.replace(
      host: targetOrigin.host,
      port: targetOrigin.port,
    );
    final response = await http.sendWithoutRedirects(
      'GET',
      endpoint,
      headers: {
        ..._cookieHeader(endpoint),
        'Referer': '${targetOrigin.origin}/',
      },
      maxBodyBytes: 64 * 1024,
    );
    _storeCookies(endpoint, response.setCookies);
    if (response.statusCode == 401) {
      await signOut();
      throw const ContentSourceFailure.authRequired();
    }
    if (response.statusCode == 403) {
      throw const ContentSourceFailure.accessBlocked(
        'DLRooz blocked the media redirect.',
      );
    }
    if (response.statusCode == 429) {
      throw const ContentSourceFailure.quotaReached(429);
    }
    if (response.statusCode == 404) {
      throw const ContentSourceFailure.notFound('This server link was not found.');
    }
    if ((response.statusCode == 301 ||
            response.statusCode == 302 ||
            response.statusCode == 303 ||
            response.statusCode == 307 ||
            response.statusCode == 308) &&
        response.location != null) {
      final resolved = endpoint.resolve(response.location!);
      if (resolved.scheme != 'https' ||
          resolved.host.isEmpty ||
          resolved.userInfo.isNotEmpty) {
        throw const ContentSourceFailure.invalidResponse(
          'DLRooz redirected to an unsafe media URL.',
        );
      }
      if (isSiteOrigin(targetOrigin, resolved) &&
          resolved.path.startsWith('/user/login')) {
        await signOut();
        throw const ContentSourceFailure.authRequired();
      }
      return resolved;
    }
    throw ContentSourceFailure.unavailable(response.statusCode);
  }

  /// Login-gated download for a synced direct `.srt` subtitle from
  /// `/json/subtitle/...`. Refuses subtitles belonging to other providers or
  /// unauthenticated callers.
  Future<Uint8List> fetchDirectSubtitle(ProviderSubtitleSpec subtitle) async {
    if (subtitle.providerId != providerId) {
      throw const ContentSourceFailure.authRequired(
        'Direct subtitle does not belong to DLRooz.',
      );
    }
    final targetOrigin = await _requireVerifiedSession(subtitle.uri);
    if (!subtitle.uri.path.startsWith('/json/subtitle/')) {
      throw const ContentSourceFailure.invalidResponse(
        'Unexpected DLRooz subtitle path.',
      );
    }
    final endpoint = subtitle.uri.replace(
      host: targetOrigin.host,
      port: targetOrigin.port,
    );
    final response = await _getFollowingRedirects(
      endpoint,
      maxBytes: _maxSubtitleBytes,
      headers: {'Referer': '${targetOrigin.origin}/'},
    );
    await _checkStatus(response.statusCode);
    if (response.statusCode != 200 || response.body.isEmpty) {
      throw const ContentSourceFailure.invalidResponse(
        'DLRooz returned an empty subtitle.',
      );
    }
    if (response.contentType == 'text/html') {
      final preview = utf8.decode(response.body, allowMalformed: true);
      if (_hasLoginForm(preview) ||
          response.uri.path.startsWith('/user/login')) {
        await signOut();
        throw const ContentSourceFailure.authRequired();
      }
      throw const ContentSourceFailure.invalidResponse(
        'DLRooz returned HTML instead of a subtitle file.',
      );
    }
    return response.body;
  }

  /// Parses the step-1 HTML response for `recaptchaPass` and the mobile hint.
  static DlRoozStep1Form? parseStep1Response(String body) {
    final document = html.parse(body);
    final form = document.querySelector('form');
    if (form == null) return null;
    final recaptchaPass = form
        .querySelector('input[name="recaptchaPass"]')
        ?.attributes['value']
        ?.trim();
    final mobileInput = form.querySelector('input[name="mobile"]');
    if (recaptchaPass == null || recaptchaPass.isEmpty || mobileInput == null) {
      return null;
    }
    final username =
        form.querySelector('input[name="username"]')?.attributes['value'] ?? '';
    final password =
        form.querySelector('input[name="password"]')?.attributes['value'] ?? '';
    final titleHint = mobileInput.attributes['title']?.trim() ?? '';
    final placeholder = mobileInput.attributes['placeholder']?.trim() ?? '';
    final hint = titleHint.isNotEmpty
        ? titleHint
        : (placeholder.isNotEmpty
              ? 'Enter the full mobile number ($placeholder). No SMS is sent.'
              : 'Enter the full registered mobile number. No SMS is sent.');
    return DlRoozStep1Form(
      username: username,
      password: password,
      recaptchaPass: recaptchaPass,
      maskedHint: hint,
      placeholder: placeholder,
    );
  }

  /// Signed-in full-page HTML includes `/user/logout/` and omits `/user/login`.
  static bool hasSignedInHomeMarker(String body) =>
      (body.contains('/user/logout/') || body.contains('خروج')) &&
      !body.contains('/user/login');

  /// Checks for unexpected anti-bot / WAF challenge markup.
  static bool hasChallenge(String body) {
    final lower = body.toLowerCase();
    return lower.contains('anubis_challenge') ||
        lower.contains('.within.website/x/cmd/anubis') ||
        lower.contains('cf-challenge') ||
        lower.contains('cf-turnstile') ||
        lower.contains('challenges.cloudflare.com/turnstile');
  }

  /// Builds a UTF-8 `multipart/form-data` request body for [fields].
  static Uint8List buildMultipartFormData(
    Map<String, String> fields,
    String boundary,
  ) {
    final buffer = StringBuffer();
    fields.forEach((key, value) {
      buffer
        ..write('--$boundary\r\n')
        ..write('Content-Disposition: form-data; name="$key"\r\n\r\n')
        ..write('$value\r\n');
    });
    buffer.write('--$boundary--\r\n');
    return Uint8List.fromList(utf8.encode(buffer.toString()));
  }

  static String _newBoundary() {
    final rng = Random.secure();
    final bytes = List<int>.generate(12, (_) => rng.nextInt(256));
    return '----GenoTvForm${bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
  }

  static bool _hasLoginForm(String body) {
    final doc = html.parse(body);
    return doc.querySelector('input[name="password"]') != null &&
        doc.querySelector('input[name="username"]') != null;
  }

  static String? _extractAlertError(String body) {
    final doc = html.parse(body);
    final alert =
        doc.querySelector('.alert-danger') ??
        doc.querySelector('.alert-warning');
    final text = alert?.text.trim();
    if (text == null || text.isEmpty) return null;
    // Strip any accidental email or long hex strings from server messages.
    final sanitized = text
        .replaceAll(RegExp(r'\S+@\S+\.\S+'), '')
        .replaceAll(RegExp(r'[a-fA-F0-9]{24,}'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return sanitized.isEmpty ? null : sanitized;
  }

  Future<void> _checkStatus(int status) async {
    if (status == 401) {
      await signOut();
      throw const ContentSourceFailure.authRequired();
    }
    if (status == 403) {
      throw const ContentSourceFailure.accessBlocked(
        'DLRooz blocked the request (HTTP 403).',
      );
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
    if (!isSiteOrigin(origin, uri)) {
      throw const ContentSourceFailure.authRequired(
        'DLRooz credentials are restricted to the configured site origin.',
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

  Future<bool> _verifySession({bool force = false}) async {
    final checkedAt = _lastVerifiedAt;
    if (!force &&
        _lastVerifiedRevision == _sessionRevision &&
        checkedAt != null &&
        DateTime.now().difference(checkedAt) < _verifyCacheTtl &&
        _hasLoginCookieOn(origin)) {
      return true;
    }
    try {
      final home = await _getFollowingRedirects(
        origin.replace(path: '/', queryParameters: const {'refresh': ''}),
      );
      if (home.statusCode != 200 ||
          !isSiteOrigin(origin, home.uri) ||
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

  void _assertNotBlocked(String body) {
    if (hasChallenge(body)) {
      throw const ContentSourceFailure.accessBlocked(
        'DLRooz requires a browser challenge on this route.',
      );
    }
  }

  Future<void> _prepareOrigin() async {
    final current = origin;
    if (_activeOrigin != null && _activeOrigin != current) {
      _sessionRevision++;
      _challenge = null;
      _cookies.clear();
      _invalidateVerifyCache();
      _loadedFromDisk = true;
      await deleteSession(sessionFile);
    }
    _activeOrigin = current;
    if (!_loadedFromDisk) {
      _loadedFromDisk = true;
      await _loadSession(current);
    }
  }

  void _invalidateVerifyCache() {
    _lastVerifiedAt = null;
    _lastVerifiedRevision = -1;
  }

  Future<void> _loadSession(Uri currentOrigin) async {
    if (!await sessionFile.exists()) return;
    try {
      final raw = jsonDecode(await sessionFile.readAsString());
      if (raw is! Map || raw['origin'] != currentOrigin.origin) {
        await deleteSession(sessionFile);
        return;
      }
      final list = raw['cookies'];
      if (list is! List) return;
      _cookies.clear();
      for (final item in list) {
        if (item is Map) {
          final cookie = _DlCookie.fromJson(item);
          if (cookie != null && !cookie.isExpired) _cookies.add(cookie);
        }
      }
    } on Object {
      _cookies.clear();
    }
  }

  Future<void> _saveSession() async {
    final payload = {
      'origin': origin.origin,
      'cookies': [
        for (final c in _cookies)
          if (!c.isExpired) c.toJson(),
      ],
    };
    await sessionFile.parent.create(recursive: true);
    await sessionFile.writeAsString(jsonEncode(payload), flush: true);
  }

  bool _hasLoginCookieOn(Uri uri) =>
      _cookies.any((c) => c.name == 'cf' && c.applies(uri) && !c.isExpired);

  Map<String, String> _cookieHeader(Uri uri) {
    final matching = _cookies.where((c) => c.applies(uri) && !c.isExpired);
    if (matching.isEmpty) return const {};
    return {
      'Cookie': matching.map((c) => '${c.name}=${c.value}').join('; '),
    };
  }

  void _storeCookies(Uri requestUri, List<String> setCookies) {
    for (final header in setCookies) {
      final parsed = _DlCookie.parse(header, requestUri);
      if (parsed == null) continue;
      _cookies.removeWhere(
        (c) =>
            c.name == parsed.name &&
            c.domain == parsed.domain &&
            c.path == parsed.path,
      );
      if (!parsed.isExpired && parsed.value.isNotEmpty) {
        _cookies.add(parsed);
      }
    }
  }

  Future<_RedirectResult> _getFollowingRedirects(
    Uri start, {
    int maxBytes = 6 * 1024 * 1024,
    Map<String, String> headers = const {},
  }) async {
    var current = start;
    for (var hops = 0; hops < 8; hops++) {
      if (!isSiteOrigin(origin, current)) {
        throw const ContentSourceFailure.authRequired(
          'Blocked redirect outside the configured DLRooz origin.',
        );
      }
      final response = await http.sendWithoutRedirects(
        'GET',
        current,
        headers: {...headers, ..._cookieHeader(current)},
        maxBodyBytes: maxBytes,
      );
      _storeCookies(current, response.setCookies);
      if ((response.statusCode == 301 ||
              response.statusCode == 302 ||
              response.statusCode == 303 ||
              response.statusCode == 307 ||
              response.statusCode == 308) &&
          response.location != null) {
        current = current.resolve(response.location!).removeFragment();
        continue;
      }
      return _RedirectResult(
        uri: current,
        statusCode: response.statusCode,
        location: response.location,
        contentType: response.contentType,
        body: response.body,
      );
    }
    throw const ContentSourceFailure.invalidResponse(
      'Too many redirects from DLRooz.',
    );
  }
}

class DlRoozStep1Form {
  const DlRoozStep1Form({
    required this.username,
    required this.password,
    required this.recaptchaPass,
    required this.maskedHint,
    required this.placeholder,
  });

  final String username;
  final String password;
  final String recaptchaPass;
  final String maskedHint;
  final String placeholder;
}

class _DlRoozChallengeState {
  const _DlRoozChallengeState({
    required this.actionOrigin,
    required this.loginPageUri,
    required this.username,
    required this.password,
    required this.recaptchaPass,
  });

  final Uri actionOrigin;
  final Uri loginPageUri;
  final String username;
  final String password;
  final String recaptchaPass;
}

class _RedirectResult {
  const _RedirectResult({
    required this.uri,
    required this.statusCode,
    required this.location,
    required this.contentType,
    required this.body,
  });

  final Uri uri;
  final int statusCode;
  final String? location;
  final String? contentType;
  final Uint8List body;
}

class _DlCookie {
  const _DlCookie({
    required this.name,
    required this.value,
    required this.domain,
    required this.path,
    required this.secure,
    this.expires,
  });

  final String name;
  final String value;
  final String domain;
  final String path;
  final bool secure;
  final DateTime? expires;

  bool get isExpired =>
      expires != null && DateTime.now().isAfter(expires!);

  bool applies(Uri uri) {
    if (secure && uri.scheme != 'https') return false;
    if (uri.host.toLowerCase() != domain.toLowerCase()) return false;
    final reqPath = uri.path.isEmpty ? '/' : uri.path;
    return reqPath.startsWith(path);
  }

  Map<String, Object?> toJson() => {
    'name': name,
    'value': value,
    'domain': domain,
    'path': path,
    'secure': secure,
    if (expires != null) 'expires': expires!.toUtc().toIso8601String(),
  };

  static _DlCookie? fromJson(Map<dynamic, dynamic> json) {
    final name = json['name'];
    final value = json['value'];
    final domain = json['domain'];
    final path = json['path'];
    final secure = json['secure'];
    if (name is! String ||
        value is! String ||
        domain is! String ||
        path is! String) {
      return null;
    }
    final exp = json['expires'];
    return _DlCookie(
      name: name,
      value: value,
      domain: domain,
      path: path,
      secure: secure == true,
      expires: exp is String ? DateTime.tryParse(exp) : null,
    );
  }

  static _DlCookie? parse(String header, Uri requestUri) {
    final parts = header.split(';');
    if (parts.isEmpty) return null;
    final eq = parts.first.indexOf('=');
    if (eq <= 0) return null;
    final name = parts.first.substring(0, eq).trim();
    final value = parts.first.substring(eq + 1).trim();
    var path = '/';
    var secure = false;
    DateTime? expires;
    var domain = requestUri.host.toLowerCase();

    for (final rawAttr in parts.skip(1)) {
      final attr = rawAttr.trim();
      final idx = attr.indexOf('=');
      final k = (idx < 0 ? attr : attr.substring(0, idx)).trim().toLowerCase();
      final v = idx < 0 ? '' : attr.substring(idx + 1).trim();
      if (k == 'path' && v.isNotEmpty) {
        path = v;
      } else if (k == 'secure') {
        secure = true;
      } else if (k == 'max-age') {
        final secs = int.tryParse(v);
        if (secs != null) {
          expires = secs <= 0
              ? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true)
              : DateTime.now().toUtc().add(Duration(seconds: secs));
        }
      } else if (k == 'expires' && expires == null) {
        try {
          expires = HttpDate.parse(v).toUtc();
        } on Object {
          // Ignore malformed Expires attributes.
        }
      } else if (k == 'domain' && v.isNotEmpty) {
        final cleaned = v.startsWith('.') ? v.substring(1).toLowerCase() : v.toLowerCase();
        // Enforce host-only matching: accept only exact host.
        if (cleaned == requestUri.host.toLowerCase()) {
          domain = cleaned;
        }
      }
    }
    return _DlCookie(
      name: name,
      value: value,
      domain: domain,
      path: path,
      secure: secure,
      expires: expires,
    );
  }
}
