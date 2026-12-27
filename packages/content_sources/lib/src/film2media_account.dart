import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:html/parser.dart' as html;

import 'content_source_failure.dart';
import 'provider_http.dart';
import 'session_file.dart';

/// A fresh, human-solvable CAPTCHA image and its volatile form state.
class Film2MediaCaptcha {
  const Film2MediaCaptcha(this.image);

  final Uint8List image;
}

/// Native account flow for Film2Media. Credentials are only posted to the
/// same-origin HTTPS action found in the current profile form.
class Film2MediaAccount {
  Film2MediaAccount({
    required this.http,
    File? sessionFile,
    Uri? Function()? domain,
  }) : sessionFile = sessionFile ?? defaultSessionFile('film2media'),
       _domain = domain;

  final ProviderHttp http;
  final File sessionFile;
  final Uri? Function()? _domain;
  Uri? _activeOrigin;
  Uri? _signedInOrigin;
  _Film2MediaChallengeState? _challenge;
  final List<_ScopedCookie> _cookies = [];
  int _sessionRevision = 0;
  DateTime? _lastVerifiedAt;
  int _lastVerifiedRevision = -1;

  int get sessionRevision => _sessionRevision;

  static const _verifyCacheTtl = Duration(seconds: 30);

  static const _siteDomains = {'f2mn.top', 'honaryab.top', 'tejaratban.top'};
  static const _authDomains = {'ravinaz.top', 'myf2ms.top', ..._siteDomains};
  static const _authPaths = {
    '/',
    '/profile',
    '/profile/',
    '/sso-login',
    '/sso-login/',
  };
  static const _defaultOrigin = 'https://www.honaryab.top';

  Uri get origin => _validatedOrigin(_domain?.call());
  Uri get siteOrigin =>
      _activeOrigin == origin ? _signedInOrigin ?? origin : origin;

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
      throw const FormatException('Film2Media requires a safe HTTPS origin.');
    }
    return normalized.replace(path: '', query: null, fragment: null);
  }

  /// Fast synchronous local check for whether a non-expired WordPress login
  /// cookie exists for the current origin (no network calls).
  bool get hasSessionSync {
    try {
      final current = origin;
      if (_activeOrigin == current && _hasLoginCookie) return true;
      if (!sessionFile.existsSync()) return false;
      final saved = jsonDecode(sessionFile.readAsStringSync());
      if (saved is! Map || saved['origin'] != current.origin) return false;
      final rawCookies = saved['cookies'];
      if (rawCookies is! String) return false;
      final decoded = jsonDecode(rawCookies);
      if (decoded is! List) return false;
      final now = DateTime.now();
      for (final item in decoded) {
        if (item is! Map) continue;
        final name = item['name'];
        final value = item['value'];
        if (name is String &&
            name.startsWith('wordpress_logged_in') &&
            value is String &&
            value.isNotEmpty) {
          final expires = item['expires'] is String
              ? DateTime.tryParse(item['expires'] as String)
              : null;
          if (expires == null || expires.isAfter(now)) return true;
        }
      }
      return false;
    } on Object {
      return false;
    }
  }

  Future<bool> get signedIn async {
    try {
      await _prepareOrigin();
      if (!await sessionFile.exists()) return false;
      final saved = jsonDecode(await sessionFile.readAsString());
      if (saved is! Map || saved['origin'] != origin.origin) {
        await signOut();
        return false;
      }
      if (!_hasLoginCookie) return false;
      final checkedAt = _lastVerifiedAt;
      if (_lastVerifiedRevision == _sessionRevision &&
          checkedAt != null &&
          DateTime.now().difference(checkedAt) < _verifyCacheTtl) {
        return true;
      }
      final verified = await _verifiedProfile() != null;
      if (verified) {
        _lastVerifiedRevision = _sessionRevision;
        _lastVerifiedAt = DateTime.now();
      }
      return verified;
    } on FormatException {
      await signOut();
      return false;
    } on Object {
      await signOut();
      return false;
    }
  }

  Future<Film2MediaCaptcha> beginLogin() async {
    _sessionRevision++;
    _invalidateVerifyCache();
    await _prepareOrigin();
    _challenge = null;
    final profile = await _getFollowingRedirects(origin.resolve('/profile/'));
    if (profile.statusCode != 200 || profile.contentType != 'text/html') {
      throw const ContentSourceFailure.invalidResponse();
    }
    if (!_sameOrigin(profile.uri)) {
      throw const ContentSourceFailure.authRequired();
    }
    final document = html.parse(
      utf8.decode(profile.body, allowMalformed: true),
    );
    final form = document.querySelectorAll('form').where((form) {
      return form.querySelector(
            'input[name="challenge_captcha"], input[name="captcha"]',
          ) !=
          null;
    }).firstOrNull;
    if (form == null || form.attributes['method']?.toLowerCase() != 'post') {
      throw const ContentSourceFailure.invalidResponse();
    }
    final action = profile.uri.resolve(form.attributes['action'] ?? '');
    if (!_sameOrigin(action) || action.origin != profile.uri.origin) {
      throw const ContentSourceFailure.authRequired();
    }
    final fields = <String, String>{};
    for (final input in form.querySelectorAll('input[name]')) {
      final name = input.attributes['name']!;
      fields[name] = input.attributes['value'] ?? '';
    }
    // A clicked submit button is a successful form control. Film2Media puts
    // a per-form value here, outside the input elements.
    final submit = form.querySelector('button[name][type="submit"]');
    if (submit != null) {
      fields[submit.attributes['name']!] = submit.attributes['value'] ?? '';
    }
    final usernameField = _findField(fields.keys, const [
      'username',
      'user',
      'email',
    ]);
    final passwordField = _findField(fields.keys, const ['password', 'pass']);
    final captchaField = _findField(fields.keys, const [
      'challenge_captcha',
      'captcha',
    ]);
    final imageRaw = form
        .querySelector('img[src*="captcha"]')
        ?.attributes['src'];
    if (usernameField == null ||
        passwordField == null ||
        captchaField == null ||
        imageRaw == null) {
      throw const ContentSourceFailure.invalidResponse();
    }
    final imageUri = profile.uri.resolve(imageRaw);
    if (!_sameOrigin(imageUri) || imageUri.origin != profile.uri.origin) {
      throw const ContentSourceFailure.authRequired();
    }
    final image = await _getFollowingRedirects(
      imageUri,
      maxBytes: 512 * 1024,
      headers: {'Referer': profile.uri.toString(), 'Cache-Control': 'no-cache'},
    );
    if (image.statusCode != 200 ||
        !_sameOrigin(image.uri) ||
        image.contentType != 'image/png') {
      throw const ContentSourceFailure.invalidResponse();
    }
    _challenge = _Film2MediaChallengeState(
      action: action,
      profile: profile.uri,
      fields: Map.unmodifiable(fields),
      usernameField: usernameField,
      passwordField: passwordField,
      captchaField: captchaField,
    );
    return Film2MediaCaptcha(image.body);
  }

  /// Returns null on verified sign-in; otherwise returns a safe UI message.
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
          'Referer': current.profile.toString(),
        },
        body: utf8.encode(_formEncode(fields)),
      );
      _storeCookies(current.action, response.setCookies);
      if (response.statusCode == 200) {
        return 'Film2Media rejected the sign-in form. Refresh the CAPTCHA and check your credentials.';
      }
      if ((response.statusCode != 302 && response.statusCode != 303) ||
          response.location == null) {
        return 'Film2Media sign-in returned HTTP ${response.statusCode}.';
      }
      final afterPost = _resolveAllowed(
        current.action,
        response.location!,
        allowAuthBridge: true,
      );
      final landing = await _getFollowingRedirects(
        afterPost,
        allowAuthBridge: true,
      );
      if (!_hasLoginCookie ||
          await _verifiedProfile(startingAt: landing.uri) == null) {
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
      // The form POST can set login cookies even if its SSO round trip fails.
      // A fresh CAPTCHA must start without those partial-session cookies.
      if (!verified) {
        _signedInOrigin = null;
        _cookies.clear();
        _invalidateVerifyCache();
      }
    }
  }

  Future<void> signOut() async {
    _sessionRevision++;
    _challenge = null;
    _signedInOrigin = null;
    _cookies.clear();
    _invalidateVerifyCache();
    await deleteSession(sessionFile);
  }

  /// Authenticated first-party GET used by catalogue and detail parsing.
  Future<ProviderHttpResponse> getAuthenticated(Uri uri) async {
    final profile = await _requireVerifiedSession(uri);
    final response = await _getFollowingRedirects(
      uri.replace(host: profile.host, port: profile.port),
    );
    final body = utf8.decode(response.body, allowMalformed: true);
    if (response.statusCode == 401) {
      await signOut();
      throw const ContentSourceFailure.authRequired();
    }
    if (response.statusCode == 403) {
      throw const ContentSourceFailure.unavailable(403);
    }
    if (response.statusCode == 404) {
      throw const ContentSourceFailure.notFound();
    }
    if (response.statusCode == 429) {
      throw const ContentSourceFailure.quotaReached(429);
    }
    if (response.statusCode >= 400) {
      throw ContentSourceFailure.unavailable(response.statusCode);
    }
    if (_hasLoginForm(body) ||
        (response.uri.path.startsWith('/profile') &&
            !hasSignedInProfileMarker(body))) {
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

  /// Authenticated same-origin form POST. Redirects are returned to the caller
  /// for rejection or explicit handling; the body is never replayed.
  Future<ProviderHttpResponse> postAuthenticatedForm(
    Uri uri,
    Map<String, String> fields,
  ) async {
    final profile = await _requireVerifiedSession(uri);
    final endpoint = uri.replace(host: profile.host, port: profile.port);
    final response = await http.sendWithoutRedirects(
      'POST',
      endpoint,
      headers: {
        ..._cookieHeader(endpoint),
        'Content-Type': 'application/x-www-form-urlencoded',
        'Referer': profile.origin,
        'X-Requested-With': 'XMLHttpRequest',
      },
      body: utf8.encode(_formEncode(fields)),
    );
    _storeCookies(endpoint, response.setCookies);
    if (response.statusCode == 401) {
      await signOut();
      throw const ContentSourceFailure.authRequired();
    }
    if (response.statusCode == 403) {
      throw const ContentSourceFailure.unavailable(403);
    }
    if (response.statusCode == 404) {
      throw const ContentSourceFailure.notFound();
    }
    if (response.statusCode == 429) {
      throw const ContentSourceFailure.quotaReached(429);
    }
    if ((response.statusCode >= 300 && response.statusCode < 400) ||
        _hasLoginForm(utf8.decode(response.body, allowMalformed: true))) {
      await signOut();
      throw const ContentSourceFailure.authRequired();
    }
    return response;
  }

  Future<Uri> _requireVerifiedSession(Uri uri) async {
    await _prepareOrigin();
    if (!_sameOrigin(uri) && !isSiteOrigin(siteOrigin, uri)) {
      throw const ContentSourceFailure.authRequired(
        'Film2Media credentials are restricted to the configured site origin.',
      );
    }
    if (!_hasLoginCookie) {
      // Playback discovery can run while the login dialog is open. It must
      // leave the live CAPTCHA and its pre-login session cookie intact.
      throw const ContentSourceFailure.authRequired();
    }
    final profile = await _verifiedProfile();
    if (profile == null) {
      if (_challenge == null) await signOut();
      throw const ContentSourceFailure.authRequired();
    }
    return profile;
  }

  Future<void> _prepareOrigin() async {
    final next = origin;
    if (_activeOrigin != null && _activeOrigin != next) {
      _sessionRevision++;
      _challenge = null;
      _signedInOrigin = null;
      _cookies.clear();
      _invalidateVerifyCache();
      await deleteSession(sessionFile);
    }
    _activeOrigin = next;
    if (_cookies.isEmpty && await sessionFile.exists()) {
      try {
        final saved = jsonDecode(await sessionFile.readAsString());
        if (saved is Map && saved['origin'] == next.origin) {
          final storedSite = saved['siteOrigin'];
          final site = storedSite is String ? Uri.tryParse(storedSite) : null;
          if (site != null && _canHostProfile(site)) {
            _signedInOrigin = Uri.parse(site.origin);
          }
          _loadCookies(saved['cookies']);
        }
      } catch (_) {
        await deleteSession(sessionFile);
      }
    }
  }

  Future<_Film2MediaResponse> _getFollowingRedirects(
    Uri initial, {
    int maxBytes = 4 * 1024 * 1024,
    Map<String, String> headers = const {},
    bool allowAuthBridge = false,
  }) async {
    var uri = _resolveAllowed(initial, '', allowAuthBridge: allowAuthBridge);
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
        return _Film2MediaResponse(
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
      uri = _resolveAllowed(
        uri,
        response.location!,
        allowAuthBridge: allowAuthBridge,
      );
    }
    throw const ContentSourceFailure.invalidResponse();
  }

  Uri _resolveAllowed(
    Uri base,
    String location, {
    required bool allowAuthBridge,
  }) {
    // Fragments are browser-local and never belong in an HTTP request.
    final target = (location.isEmpty ? base : base.resolve(location))
        .removeFragment();
    final trustedBridge =
        allowAuthBridge &&
        target.port == 443 &&
        _authDomains.contains(_bareHost(target)) &&
        _authPaths.contains(target.path.isEmpty ? '/' : target.path);
    final signedInOrigin = _signedInOrigin;
    final signedInSite =
        signedInOrigin != null && isSiteOrigin(signedInOrigin, target);
    if (target.scheme != 'https' ||
        target.userInfo.isNotEmpty ||
        (!_sameOrigin(target) && !trustedBridge && !signedInSite)) {
      throw ContentSourceFailure.accessBlocked(
        'Film2Media blocked a redirect from ${base.host} to '
        '${target.host.isEmpty ? "an invalid host" : target.host} '
        '(${target.scheme.toUpperCase()}, port ${target.port}).',
      );
    }
    return target;
  }

  bool _sameOrigin(Uri uri) => isSiteOrigin(origin, uri);

  bool _canHostProfile(Uri uri) =>
      _sameOrigin(uri) ||
      (uri.scheme == 'https' &&
          uri.port == 443 &&
          uri.userInfo.isEmpty &&
          _siteDomains.contains(_bareHost(uri)));

  static String _bareHost(Uri uri) =>
      uri.host.replaceFirst(RegExp(r'^www\.'), '');

  /// Validates a provider alias in metadata only. Credential routing remains
  /// restricted by [_sameOrigin] and [_canHostProfile].
  static bool isKnownProviderOrigin(Uri uri) =>
      uri.scheme == 'https' &&
      uri.port == 443 &&
      uri.userInfo.isEmpty &&
      _authDomains.contains(_bareHost(uri));

  static bool isSiteOrigin(Uri configured, Uri uri) {
    return uri.scheme == 'https' &&
        uri.port == configured.port &&
        uri.userInfo.isEmpty &&
        (uri.host == configured.host ||
            uri.host == 'www.${configured.host}' ||
            'www.${uri.host}' == configured.host);
  }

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
        // The cookie date grammar accepts the hyphenated WordPress dates
        // returned by Film2Media. HttpDate.parse uses a different grammar.
        cookie = Cookie.fromSetCookieValue(raw);
      } on HttpException {
        continue;
      }
      final domain = uri.host.toLowerCase();
      final declaredDomain = cookie.domain
          ?.replaceFirst(RegExp(r'^\.'), '')
          .toLowerCase();
      if (declaredDomain != null &&
          declaredDomain.isNotEmpty &&
          domain != declaredDomain &&
          !domain.endsWith('.$declaredDomain')) {
        continue;
      }
      final path = cookie.path?.startsWith('/') == true
          ? cookie.path!
          : _defaultCookiePath(uri.path);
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
        // Keep site and SSO cookies scoped to the exact host that set them.
        _cookies.add(
          _ScopedCookie(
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

  Future<Uri?> _verifiedProfile({Uri? startingAt}) async {
    try {
      final start = startingAt != null && _canHostProfile(startingAt)
          ? startingAt
          : siteOrigin;
      final response = await _getFollowingRedirects(
        start.resolve('/profile/'),
        allowAuthBridge: true,
      );
      final verified =
          response.statusCode == 200 &&
          _canHostProfile(response.uri) &&
          _cookies.any(
            (cookie) =>
                cookie.name.startsWith('wordpress_logged_in') &&
                cookie.applies(response.uri),
          ) &&
          response.contentType == 'text/html' &&
          hasSignedInProfileMarker(
            utf8.decode(response.body, allowMalformed: true),
          );
      if (!verified) return null;
      _signedInOrigin = Uri.parse(response.uri.origin);
      return response.uri;
    } on Object {
      return null;
    }
  }

  /// Conservative profile marker: a visible logout control and no password
  /// login form. It is intentionally paired with a live WordPress auth cookie.
  static bool _hasLoginForm(String body) =>
      html.parse(body).querySelector('form input[name*="password"]') != null;

  static bool hasSignedInProfileMarker(String body) {
    final document = html.parse(body);
    final loginForm = _hasLoginForm(body);
    final hasLogout = document.querySelectorAll('a[href]').any((anchor) {
      final href = (anchor.attributes['href'] ?? '').toLowerCase();
      final label = anchor.text.toLowerCase();
      return href.contains('logout') ||
          href.contains('log-out') ||
          label.contains('خروج');
    });
    return !loginForm && hasLogout;
  }

  void _invalidateVerifyCache() {
    _lastVerifiedAt = null;
    _lastVerifiedRevision = -1;
  }

  bool get _hasLoginCookie =>
      _cookies.any((cookie) => cookie.name.startsWith('wordpress_logged_in'));

  Future<void> _saveSession() async {
    await writeSession(sessionFile, {
      'origin': origin.origin,
      'siteOrigin': siteOrigin.origin,
      'cookies': jsonEncode(
        _cookies
            .where(
              (cookie) => isSiteOrigin(
                siteOrigin,
                siteOrigin.replace(host: cookie.domain),
              ),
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
        if (item is Map) _cookies.add(_ScopedCookie.fromJson(item));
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

class _Film2MediaChallengeState {
  const _Film2MediaChallengeState({
    required this.action,
    required this.profile,
    required this.fields,
    required this.usernameField,
    required this.passwordField,
    required this.captchaField,
  });
  final Uri action;
  final Uri profile;
  final Map<String, String> fields;
  final String usernameField;
  final String passwordField;
  final String captchaField;
}

class _Film2MediaResponse {
  const _Film2MediaResponse(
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

class _ScopedCookie {
  const _ScopedCookie(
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
    final domainMatches = hostOnly
        ? host == domain
        : host == domain || host.endsWith('.$domain');
    final pathMatches =
        uri.path == path ||
        uri.path.startsWith(path.endsWith('/') ? path : '$path/');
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

  factory _ScopedCookie.fromJson(Map item) => _ScopedCookie(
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
