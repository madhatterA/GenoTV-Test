import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:html/parser.dart' as html;

import 'content_source_failure.dart';
import 'provider_http.dart';
import 'session_file.dart';

/// A fresh, human-solvable CAPTCHA image returned by ValaMovie's login page.
class ValaMovieCaptcha {
  const ValaMovieCaptcha(this.image);

  final Uint8List image;
}

/// Native, browserless account flow for ValaMovie (`sabznama.top` / `valafun.top`).
///
/// Mirrors [Film2MediaAccount]: no WebView, no Chromium, no Playwright, no
/// CAPTCHA solver, and no Anubis proof-of-work bypass. Credentials are posted
/// only to the same-origin HTTPS form action discovered on `/vorod/`.
class ValaMovieAccount {
  ValaMovieAccount({
    required this.http,
    File? sessionFile,
    this._domain,
    Uri? authOrigin,
    Set<String>? allowedAuthDomains,
  }) : sessionFile = sessionFile ?? defaultSessionFile('valamovie'),
       _configuredAuthOrigin = authOrigin == null
           ? null
           : _validatedOrigin(authOrigin),
       _extraAuthDomains = allowedAuthDomains == null
           ? const {}
           : {for (final host in allowedAuthDomains) host.toLowerCase()};

  final ProviderHttp http;
  final File sessionFile;
  final Uri? Function()? _domain;
  final Uri? _configuredAuthOrigin;
  final Set<String> _extraAuthDomains;

  Uri? _activeOrigin;
  Uri? _signedInOrigin;
  _ValaMovieChallengeState? _challenge;
  final List<_ValaCookie> _cookies = [];
  int _sessionRevision = 0;
  DateTime? _lastVerifiedAt;
  int _lastVerifiedRevision = -1;

  int get sessionRevision => _sessionRevision;

  static const _siteDomains = {'sabznama.top'};
  static const _authDomains = {'valafun.top', ..._siteDomains};
  static const _authPaths = {'/', '/vorod', '/vorod/', '/login', '/login/'};
  static const _defaultSiteOrigin = 'https://sabznama.top';
  static const _defaultAuthOrigin = 'https://valafun.top';
  static const _maxCaptchaBytes = 512 * 1024;
  static const _pngSignature = [137, 80, 78, 71, 13, 10, 26, 10];
  static const _verifyCacheTtl = Duration(seconds: 30);

  Uri get origin => _validatedOrigin(_domain?.call());
  Uri get authOrigin => _configuredAuthOrigin ?? Uri.parse(_defaultAuthOrigin);
  Uri get siteOrigin =>
      _activeOrigin == origin ? _signedInOrigin ?? origin : origin;

  static Uri validateOrigin(Uri? configured) => _validatedOrigin(configured);

  static Uri _validatedOrigin(Uri? configured) {
    final value = configured ?? Uri.parse(_defaultSiteOrigin);
    final normalized = value.hasScheme
        ? value
        : Uri.parse('https://${value.toString()}');
    if (normalized.scheme != 'https' ||
        normalized.host.isEmpty ||
        normalized.userInfo.isNotEmpty ||
        normalized.hasQuery ||
        normalized.hasFragment ||
        (normalized.path != '/' && normalized.path.isNotEmpty)) {
      throw const FormatException('ValaMovie requires a safe HTTPS origin.');
    }
    return normalized.replace(path: '', query: null, fragment: null);
  }

  /// Fast synchronous local check for whether a non-expired WordPress login
  /// cookie exists for the current origin (no network calls).
  bool get hasSessionSync {
    try {
      final current = origin;
      if (_activeOrigin == current && _hasLoginCookieOn(siteOrigin)) {
        return true;
      }
      if (!sessionFile.existsSync()) return false;
      final saved = jsonDecode(sessionFile.readAsStringSync());
      if (saved is! Map || saved['origin'] != current.origin) return false;
      final storedSite = saved['siteOrigin'];
      final parsedSite = storedSite is String ? Uri.tryParse(storedSite) : null;
      final target = parsedSite != null ? Uri.parse(parsedSite.origin) : current;
      final rawCookies = saved['cookies'];
      if (rawCookies is! String) return false;
      final decoded = jsonDecode(rawCookies);
      if (decoded is! List) return false;
      for (final item in decoded) {
        if (item is! Map) continue;
        final cookie = _ValaCookie.fromJson(item);
        if (cookie.name.startsWith('wordpress_logged_in') &&
            cookie.applies(target)) {
          return true;
        }
      }
      return false;
    } on Object {
      return false;
    }
  }

  /// True when a site-scoped WordPress login cookie exists and
  /// `action=vala_session_check` confirms `signed_in == true`.
  Future<bool> get signedIn async {
    try {
      await _prepareOrigin();
      if (!await sessionFile.exists()) return false;
      final saved = jsonDecode(await sessionFile.readAsString());
      if (saved is! Map || saved['origin'] != origin.origin) {
        await signOut();
        return false;
      }
      return _hasLoginCookieOn(siteOrigin) && await _verifySession();
    } on FormatException {
      await signOut();
      return false;
    } on Object {
      await signOut();
      return false;
    }
  }

  /// Loads `/vorod/`, validates the form and inline PNG CAPTCHA, and keeps
  /// volatile challenge state strictly in memory.
  Future<ValaMovieCaptcha> beginLogin() async {
    _sessionRevision++;
    _invalidateVerifyCache();
    await _prepareOrigin();
    _challenge = null;
    _signedInOrigin = null;
    _cookies.clear();

    final loginUri = authOrigin.resolve('/vorod/');
    final page = await _getFollowingRedirects(loginUri, allowAuthBridge: true);
    if (page.statusCode != 200 || page.contentType != 'text/html') {
      throw const ContentSourceFailure.invalidResponse();
    }
    final htmlBody = utf8.decode(page.body, allowMalformed: true);
    _assertNotAnubis(htmlBody);
    if (!_isAllowedAuthOrigin(page.uri)) {
      throw const ContentSourceFailure.authRequired();
    }

    final document = html.parse(htmlBody);
    final form = document.querySelector('#loginform') ??
        document.querySelectorAll('form').where((candidate) {
          return candidate.querySelector('input[name="cpdm_cap_answer"]') !=
              null;
        }).firstOrNull;
    if (form == null || form.attributes['method']?.toLowerCase() != 'post') {
      throw const ContentSourceFailure.invalidResponse();
    }
    final actionAttr = form.attributes['action'];
    final action = actionAttr == null || actionAttr.isEmpty
        ? page.uri
        : page.uri.resolve(actionAttr);
    if (action.scheme != 'https' ||
        action.userInfo.isNotEmpty ||
        action.origin != page.uri.origin) {
      throw const ContentSourceFailure.authRequired();
    }

    final capContainer = form.querySelector('.cpdm-cap');
    final imageEl = form.querySelector('img.cpdm-cap__img') ??
        form.querySelector('img[src*="captcha"]');
    if (form.querySelector('.cpdm-slider') != null && imageEl == null) {
      throw const ContentSourceFailure.accessBlocked(
        'ValaMovie presented an unsupported slider challenge.',
      );
    }

    final fields = <String, String>{};
    for (final input in form.querySelectorAll('input[name]')) {
      final name = input.attributes['name']!;
      final type = input.attributes['type']?.toLowerCase();
      if (type == 'checkbox' && !input.attributes.containsKey('checked')) {
        // Keep WordPress rememberme checked for durable 1-year session cookies.
        if (name == 'rememberme') {
          fields[name] = input.attributes['value'] ?? 'forever';
        }
        continue;
      }
      fields[name] = input.attributes['value'] ?? '';
    }
    final submit = form.querySelector('button[name][type="submit"]');
    if (submit != null) {
      fields[submit.attributes['name']!] = submit.attributes['value'] ?? '';
    }

    final usernameField = _findField(fields.keys, const [
      'log',
      'username',
      'user',
      'email',
    ]);
    final passwordField = _findField(fields.keys, const [
      'pwd',
      'password',
      'pass',
    ]);
    final captchaField = _findField(fields.keys, const [
      'cpdm_cap_answer',
      'challenge_captcha',
      'captcha',
    ]);
    final cidField = _findField(fields.keys, const ['cpdm_cap_cid']);
    final imageRaw = imageEl?.attributes['src']?.trim();
    if (usernameField == null ||
        passwordField == null ||
        captchaField == null ||
        imageRaw == null ||
        imageRaw.isEmpty) {
      throw const ContentSourceFailure.invalidResponse();
    }

    final imageBytes = await _loadCaptchaBytes(page.uri, imageRaw);

    Uri? refreshUrl;
    final refreshAttr = capContainer?.attributes['data-refresh']?.trim();
    if (refreshAttr != null && refreshAttr.isNotEmpty) {
      final candidate = page.uri.resolve(refreshAttr).removeFragment();
      if (candidate.scheme == 'https' &&
          candidate.userInfo.isEmpty &&
          candidate.origin == page.uri.origin) {
        refreshUrl = candidate;
      }
    }

    _challenge = _ValaMovieChallengeState(
      action: action,
      loginPage: page.uri,
      fields: Map.unmodifiable(fields),
      usernameField: usernameField,
      passwordField: passwordField,
      captchaField: captchaField,
      cidField: cidField,
      refreshUrl: refreshUrl,
    );
    return ValaMovieCaptcha(imageBytes);
  }

  /// Requests a fresh CAPTCHA image via ValaMovie's `cpdm_captcha=refresh`
  /// endpoint when a live challenge exists; otherwise restarts [beginLogin].
  Future<ValaMovieCaptcha> refreshCaptcha() async {
    final current = _challenge;
    final cidField = current?.cidField;
    final refreshUrl = current?.refreshUrl;
    final cid = cidField == null ? null : current?.fields[cidField];
    if (current == null ||
        cidField == null ||
        refreshUrl == null ||
        cid == null ||
        cid.isEmpty) {
      return beginLogin();
    }
    final response = await http.sendWithoutRedirects(
      'POST',
      refreshUrl,
      headers: {
        ..._cookieHeader(refreshUrl),
        'Content-Type': 'application/x-www-form-urlencoded',
        'Origin': refreshUrl.origin,
        'Referer': current.loginPage.toString(),
        'Cache-Control': 'no-store',
      },
      body: utf8.encode(
        _formEncode({'cpdm_captcha': 'refresh', 'cid': cid}),
      ),
      maxBodyBytes: _maxCaptchaBytes * 2,
    );
    _storeCookies(refreshUrl, response.setCookies);
    if (response.statusCode != 200) {
      return beginLogin();
    }
    final decoded = jsonDecode(
      utf8.decode(response.body, allowMalformed: true),
    );
    if (decoded is! Map ||
        decoded['ok'] != true ||
        decoded['cid'] is! String ||
        (decoded['cid'] as String).isEmpty ||
        decoded['img'] is! String) {
      throw const ContentSourceFailure.invalidResponse();
    }
    final imageBytes = _decodePngDataUri(decoded['img'] as String);
    final updatedFields = Map<String, String>.from(current.fields)
      ..[cidField] = decoded['cid'] as String;
    _challenge = current.withFields(Map.unmodifiable(updatedFields));
    return ValaMovieCaptcha(imageBytes);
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
      _assertNotAnubis(bodyText);
      if (response.statusCode == 200) {
        return 'ValaMovie rejected the sign-in form. Refresh the CAPTCHA and check your credentials.';
      }
      if ((response.statusCode != 302 && response.statusCode != 303) ||
          response.location == null) {
        return 'ValaMovie sign-in returned HTTP ${response.statusCode}.';
      }
      final afterPost = _resolveAllowed(
        current.action,
        response.location!,
        allowAuthBridge: true,
      );
      await _followAuthBridge(afterPost);
      if (!_hasLoginCookieOn(siteOrigin) || !await _verifySession()) {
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

  /// Authenticated first-party GET for search JSON, detail HTML, and watch pages.
  Future<ProviderHttpResponse> getAuthenticated(
    Uri uri, {
    int maxBytes = 4 * 1024 * 1024,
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
    _assertNotAnubis(bodyText);
    if (response.contentType == 'text/html' && _hasLoginForm(bodyText)) {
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

  /// Authenticated same-origin form POST (e.g., `action=v27_episodes`).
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
      },
      body: utf8.encode(_formEncode(fields)),
      maxBodyBytes: maxBytes,
    );
    _storeCookies(endpoint, response.setCookies);
    await _checkStatus(response.statusCode);
    final bodyText = utf8.decode(response.body, allowMalformed: true);
    _assertNotAnubis(bodyText);
    if ((response.statusCode >= 300 && response.statusCode < 400) ||
        (response.contentType == 'text/html' && _hasLoginForm(bodyText))) {
      await signOut();
      throw const ContentSourceFailure.authRequired();
    }
    return response;
  }

  /// Cookie-less HEAD probe against a media URL to verify direct access
  /// without ever sending provider cookies or `Origin`.
  Future<int> probeMediaStatus(Uri mediaUri) async {
    if (mediaUri.scheme != 'https' ||
        mediaUri.host.isEmpty ||
        mediaUri.userInfo.isNotEmpty) {
      return 0;
    }
    try {
      final response = await http.sendWithoutRedirects(
        'HEAD',
        mediaUri,
        headers: const {},
        maxBodyBytes: 0,
      );
      return response.statusCode;
    } on Object {
      return 0;
    }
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
    if (!_sameSiteOrigin(uri)) {
      throw const ContentSourceFailure.authRequired(
        'ValaMovie credentials are restricted to the configured site origin.',
      );
    }
    if (!_hasLoginCookieOn(siteOrigin)) {
      throw const ContentSourceFailure.authRequired();
    }
    final ok = await _verifySession();
    if (!ok) {
      if (_challenge == null) await signOut();
      throw const ContentSourceFailure.authRequired();
    }
    return siteOrigin;
  }

  Future<bool> _verifySession() async {
    final checkedAt = _lastVerifiedAt;
    if (_lastVerifiedRevision == _sessionRevision &&
        checkedAt != null &&
        DateTime.now().difference(checkedAt) < _verifyCacheTtl &&
        _hasLoginCookieOn(siteOrigin)) {
      return true;
    }
    try {
      final endpoint = siteOrigin.resolve('/wp-admin/admin-ajax.php');
      final response = await http.sendWithoutRedirects(
        'POST',
        endpoint,
        headers: {
          ..._cookieHeader(endpoint),
          'Content-Type': 'application/x-www-form-urlencoded',
          'Origin': siteOrigin.origin,
        },
        body: utf8.encode(_formEncode({'action': 'vala_session_check'})),
        maxBodyBytes: 64 * 1024,
      );
      _storeCookies(endpoint, response.setCookies);
      if (response.statusCode != 200) return false;
      final bodyText = utf8.decode(response.body, allowMalformed: true);
      if (hasAnubisChallenge(bodyText)) return false;
      final decoded = jsonDecode(bodyText);
      final data = decoded is Map ? decoded['data'] : null;
      final signedIn =
          decoded is Map &&
          decoded['success'] == true &&
          data is Map &&
          data['signed_in'] == true;
      if (signedIn) {
        _signedInOrigin = Uri.parse(siteOrigin.origin);
        _lastVerifiedRevision = _sessionRevision;
        _lastVerifiedAt = DateTime.now();
      }
      return signedIn;
    } on Object {
      return false;
    }
  }

  void _invalidateVerifyCache() {
    _lastVerifiedAt = null;
    _lastVerifiedRevision = -1;
  }

  Future<void> _followAuthBridge(Uri initial) async {
    var uri = initial;
    var method = 'GET';
    List<int>? body;
    Map<String, String> extraHeaders = const {};
    var bridgePosts = 0;
    const maxHops = 12;

    for (var hop = 0; hop <= maxHops; hop++) {
      final response = await http.sendWithoutRedirects(
        method,
        uri,
        headers: {
          ..._cookieHeader(uri),
          ...extraHeaders,
        },
        body: body,
      );
      _storeCookies(uri, response.setCookies);

      if (response.statusCode >= 300 && response.statusCode < 400) {
        if (response.location == null || hop == maxHops) {
          throw const ContentSourceFailure.invalidResponse();
        }
        uri = _resolveAllowed(
          uri,
          response.location!,
          allowAuthBridge: true,
        );
        method = 'GET';
        body = null;
        extraHeaders = const {};
        continue;
      }

      if (response.statusCode != 200) {
        throw ContentSourceFailure.unavailable(response.statusCode);
      }

      final htmlBody = utf8.decode(response.body, allowMalformed: true);
      _assertNotAnubis(htmlBody);

      // Replicate the 537-byte SSO handoff form (`proof`, `next`) without
      // a browser or JavaScript engine.
      if (bridgePosts < 2 && response.contentType == 'text/html') {
        final bridge = _parseBridgeForm(uri, htmlBody);
        if (bridge != null) {
          final target = _resolveAllowed(
            uri,
            bridge.action.toString(),
            allowAuthBridge: true,
          );
          bridgePosts++;
          method = 'POST';
          extraHeaders = {
            'Content-Type': 'application/x-www-form-urlencoded',
            'Origin': uri.origin,
          };
          body = utf8.encode(_formEncode(bridge.fields));
          uri = target;
          continue;
        }
      }

      if (_isSiteHost(uri)) {
        _signedInOrigin = Uri.parse(uri.origin);
      }
      return;
    }
    throw const ContentSourceFailure.invalidResponse();
  }

  _ValaBridgeForm? _parseBridgeForm(Uri current, String body) {
    final document = html.parse(body);
    final form = document.querySelectorAll('form').where((candidate) {
      return candidate.attributes['method']?.toLowerCase() == 'post' &&
          candidate.querySelector('input[name="proof"]') != null;
    }).firstOrNull;
    if (form == null) return null;
    final actionAttr = form.attributes['action'];
    if (actionAttr == null || actionAttr.isEmpty) return null;
    final action = current.resolve(actionAttr).removeFragment();
    final fields = <String, String>{};
    for (final input in form.querySelectorAll('input[name]')) {
      fields[input.attributes['name']!] = input.attributes['value'] ?? '';
    }
    return _ValaBridgeForm(action, fields);
  }

  Future<Uint8List> _loadCaptchaBytes(Uri pageUri, String rawSrc) async {
    if (rawSrc.startsWith('data:')) {
      return _decodePngDataUri(rawSrc);
    }
    final imageUri = pageUri.resolve(rawSrc).removeFragment();
    if (imageUri.scheme != 'https' ||
        imageUri.userInfo.isNotEmpty ||
        imageUri.origin != pageUri.origin) {
      throw const ContentSourceFailure.authRequired();
    }
    final response = await _getFollowingRedirects(
      imageUri,
      maxBytes: _maxCaptchaBytes,
      headers: {'Referer': pageUri.toString(), 'Cache-Control': 'no-cache'},
      allowAuthBridge: true,
    );
    if (response.statusCode != 200 ||
        response.contentType != 'image/png' ||
        !_isPng(response.body)) {
      throw const ContentSourceFailure.invalidResponse();
    }
    return response.body;
  }

  static Uint8List _decodePngDataUri(String dataUri) {
    const prefix = 'data:image/png;base64,';
    if (!dataUri.toLowerCase().startsWith(prefix)) {
      throw const ContentSourceFailure.invalidResponse();
    }
    final Uint8List bytes;
    try {
      bytes = base64Decode(dataUri.substring(prefix.length).trim());
    } on FormatException catch (error) {
      throw ContentSourceFailure.invalidResponse(error);
    }
    if (bytes.isEmpty || bytes.length > _maxCaptchaBytes || !_isPng(bytes)) {
      throw const ContentSourceFailure.invalidResponse();
    }
    return bytes;
  }

  static bool _isPng(Uint8List bytes) {
    if (bytes.length < _pngSignature.length) return false;
    for (var i = 0; i < _pngSignature.length; i++) {
      if (bytes[i] != _pngSignature[i]) return false;
    }
    return true;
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
          if (site != null && _isSiteHost(site)) {
            _signedInOrigin = Uri.parse(site.origin);
          }
          _loadCookies(saved['cookies']);
        }
      } catch (_) {
        await deleteSession(sessionFile);
      }
    }
  }

  Future<_ValaResponse> _getFollowingRedirects(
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
        return _ValaResponse(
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
    final target = (location.isEmpty ? base : base.resolve(location))
        .removeFragment();
    final sameSite = _sameSiteOrigin(target);
    final path = target.path.isEmpty ? '/' : target.path;
    final trustedBridge =
        allowAuthBridge &&
        target.userInfo.isEmpty &&
        target.scheme == 'https' &&
        _isAllowedAuthHost(target) &&
        _authPaths.contains(path);
    if (target.scheme != 'https' ||
        target.userInfo.isNotEmpty ||
        (!sameSite && !trustedBridge)) {
      throw ContentSourceFailure.accessBlocked(
        'ValaMovie blocked a redirect from ${base.host} to '
        '${target.host.isEmpty ? "an invalid host" : target.host} '
        '(${target.scheme.toUpperCase()}, port ${target.port}).',
      );
    }
    return target;
  }

  bool _sameSiteOrigin(Uri uri) => isSiteOrigin(origin, uri);

  bool _isSiteHost(Uri uri) =>
      _sameSiteOrigin(uri) ||
      (uri.scheme == 'https' &&
          uri.port == 443 &&
          uri.userInfo.isEmpty &&
          _siteDomains.contains(_bareHost(uri)));

  bool _isAllowedAuthHost(Uri uri) {
    final configured = _configuredAuthOrigin;
    if (configured != null && isSiteOrigin(configured, uri)) return true;
    final bare = _bareHost(uri);
    return uri.port == 443 &&
        (_authDomains.contains(bare) ||
            _extraAuthDomains.contains(uri.host.toLowerCase()) ||
            _extraAuthDomains.contains(bare));
  }

  bool _isAllowedAuthOrigin(Uri uri) =>
      uri.scheme == 'https' &&
      uri.userInfo.isEmpty &&
      (_sameSiteOrigin(uri) || _isAllowedAuthHost(uri));

  static String _bareHost(Uri uri) =>
      uri.host.toLowerCase().replaceFirst(RegExp(r'^www\.'), '');

  static bool isSiteOrigin(Uri configured, Uri uri) {
    return uri.scheme == 'https' &&
        uri.port == configured.port &&
        uri.userInfo.isEmpty &&
        (uri.host.toLowerCase() == configured.host.toLowerCase() ||
            uri.host.toLowerCase() == 'www.${configured.host.toLowerCase()}' ||
            'www.${uri.host.toLowerCase()}' == configured.host.toLowerCase());
  }

  /// Detects an Anubis proof-of-work gate in HTML responses so ValaMovie fails
  /// closed instead of looping or launching a browser.
  static bool hasAnubisChallenge(String body) =>
      body.contains('anubis_challenge') ||
      body.contains('.within.website/x/cmd/anubis');

  static void _assertNotAnubis(String body) {
    if (hasAnubisChallenge(body)) {
      throw const ContentSourceFailure.accessBlocked(
        'ValaMovie requires a browser challenge on this route.',
      );
    }
  }

  static bool _hasLoginForm(String body) =>
      html.parse(body).querySelector('#loginform input[name="pwd"]') != null ||
      html.parse(body).querySelector('form input[name="cpdm_cap_answer"]') !=
          null;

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
      // `__Host-` cookies must remain host-only, Secure, and Path=/.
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
          _ValaCookie(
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
        if (item is Map) _cookies.add(_ValaCookie.fromJson(item));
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

class _ValaMovieChallengeState {
  const _ValaMovieChallengeState({
    required this.action,
    required this.loginPage,
    required this.fields,
    required this.usernameField,
    required this.passwordField,
    required this.captchaField,
    this.cidField,
    this.refreshUrl,
  });

  final Uri action;
  final Uri loginPage;
  final Map<String, String> fields;
  final String usernameField;
  final String passwordField;
  final String captchaField;
  final String? cidField;
  final Uri? refreshUrl;

  _ValaMovieChallengeState withFields(Map<String, String> updated) =>
      _ValaMovieChallengeState(
        action: action,
        loginPage: loginPage,
        fields: updated,
        usernameField: usernameField,
        passwordField: passwordField,
        captchaField: captchaField,
        cidField: cidField,
        refreshUrl: refreshUrl,
      );
}

class _ValaBridgeForm {
  const _ValaBridgeForm(this.action, this.fields);

  final Uri action;
  final Map<String, String> fields;
}

class _ValaResponse {
  const _ValaResponse(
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

class _ValaCookie {
  const _ValaCookie(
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

  factory _ValaCookie.fromJson(Map item) => _ValaCookie(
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
