import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:content_sources/content_sources.dart';
import 'package:flutter_test/flutter_test.dart';

final _validPng = Uint8List.fromList(
  base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
  ),
);
final _validPng2 = Uint8List.fromList(
  base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC',
  ),
);

String _dataUri(Uint8List bytes) =>
    'data:image/png;base64,${base64Encode(bytes)}';

void main() {
  late ProviderHttp http;

  setUp(() {
    http = ProviderHttp();
  });

  tearDown(() => http.close());

  test('uses the researched HTTPS site and auth origins by default', () {
    final account = ValaMovieAccount(http: http);
    expect(account.origin, Uri.parse('https://sabznama.top'));
    expect(account.authOrigin, Uri.parse('https://valafun.top'));
  });

  test('rejects unsafe credential origins', () {
    for (final unsafe in [
      Uri.parse('http://sabznama.top'),
      Uri.parse('https://user@sabznama.top'),
      Uri.parse('https://sabznama.top/movies'),
      Uri.parse('https://sabznama.top/?q=1'),
    ]) {
      final account = ValaMovieAccount(http: http, domain: () => unsafe);
      expect(() => account.origin, throwsFormatException);
    }
  });

  test(
    'extracts inline PNG CAPTCHA, refreshes CID/image, and completes cross-domain SSO bridge',
    () async {
      final dir = await Directory.systemTemp.createTemp('valamovie-acct-');
      addTearDown(() => dir.delete(recursive: true));
      final fake = _ValaSsoHttp();
      addTearDown(fake.close);

      final account = ValaMovieAccount(
        http: fake,
        sessionFile: File('${dir.path}/session.json'),
        domain: () => Uri.parse('https://site.example'),
        authOrigin: Uri.parse('https://auth.example'),
      );

      final initial = await account.beginLogin();
      expect(initial.image, _validPng);

      final refreshed = await account.refreshCaptcha();
      expect(refreshed.image, _validPng2);
      expect(fake.refreshCid, 'cid-1');

      expect(
        await account.signIn(
          username: 'viewer',
          password: 'secret',
          captcha: '4321',
        ),
        isNull,
      );
      expect(fake.submittedCid, 'cid-2');
      expect(fake.bridgePosted, isTrue);
      expect(fake.authCookieLeakedToSite, isFalse);
      expect(fake.siteCookieLeakedToAuth, isFalse);
      expect(await account.signedIn, isTrue);

      // Restores persisted session for matching origin.
      final restored = ValaMovieAccount(
        http: fake,
        sessionFile: File('${dir.path}/session.json'),
        domain: () => Uri.parse('https://site.example'),
        authOrigin: Uri.parse('https://auth.example'),
      );
      expect(await restored.signedIn, isTrue);
    },
  );

  test('fails closed on Anubis challenge and unsupported slider widget', () async {
    final dir = await Directory.systemTemp.createTemp('valamovie-block-');
    addTearDown(() => dir.delete(recursive: true));

    final anubisHttp = _StaticHtmlHttp(
      '<title>Checking your browser</title><script>var anubis_challenge={};</script>',
    );
    addTearDown(anubisHttp.close);
    final anubisAccount = ValaMovieAccount(
      http: anubisHttp,
      sessionFile: File('${dir.path}/a.json'),
      domain: () => Uri.parse('https://site.example'),
      authOrigin: Uri.parse('https://auth.example'),
    );
    await expectLater(
      anubisAccount.beginLogin(),
      throwsA(
        isA<ContentSourceFailure>().having(
          (e) => e.code,
          'code',
          'provider.access_blocked',
        ),
      ),
    );

    final sliderHttp = _StaticHtmlHttp(
      '<form id="loginform" method="post" action="/vorod/">'
      '<input name="log"><input name="pwd">'
      '<div class="cpdm-slider"></div></form>',
    );
    addTearDown(sliderHttp.close);
    final sliderAccount = ValaMovieAccount(
      http: sliderHttp,
      sessionFile: File('${dir.path}/b.json'),
      domain: () => Uri.parse('https://site.example'),
      authOrigin: Uri.parse('https://auth.example'),
    );
    await expectLater(
      sliderAccount.beginLogin(),
      throwsA(
        isA<ContentSourceFailure>().having(
          (e) => e.code,
          'code',
          'provider.access_blocked',
        ),
      ),
    );
  });

  test('blocks unexpected redirect host and clears session on origin change', () async {
    final dir = await Directory.systemTemp.createTemp('valamovie-redir-');
    addTearDown(() => dir.delete(recursive: true));
    final fake = _ValaSsoHttp(blockRedirect: true);
    addTearDown(fake.close);

    var currentDomain = Uri.parse('https://site.example');
    final account = ValaMovieAccount(
      http: fake,
      sessionFile: File('${dir.path}/session.json'),
      domain: () => currentDomain,
      authOrigin: Uri.parse('https://auth.example'),
    );

    await account.beginLogin();
    final err = await account.signIn(
      username: 'viewer',
      password: 'secret',
      captcha: '1234',
    );
    expect(err, contains('evil.example'));
    expect(err, isNot(contains('secret-token')));
    expect(await account.signedIn, isFalse);

    // Changing origin bumps sessionRevision and clears session file.
    final before = account.sessionRevision;
    currentDomain = Uri.parse('https://other-site.example');
    expect(await account.signedIn, isFalse);
    expect(account.sessionRevision, greaterThan(before));
  });

  test('cookie-less media HEAD probe sends no cookies or Origin', () async {
    final fake = _ValaSsoHttp();
    addTearDown(fake.close);
    final account = ValaMovieAccount(
      http: fake,
      domain: () => Uri.parse('https://site.example'),
      authOrigin: Uri.parse('https://auth.example'),
    );
    final status = await account.probeMediaStatus(
      Uri.parse('https://dl1.media.example/movie.mkv?userid=999'),
    );
    expect(status, 206);
    expect(fake.mediaHadCookie, isFalse);
    expect(fake.mediaHadOrigin, isFalse);
  });
}

class _StaticHtmlHttp extends ProviderHttp {
  _StaticHtmlHttp(this.htmlBody);
  final String htmlBody;

  @override
  Future<ProviderHttpResponse> sendWithoutRedirects(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
    int maxBodyBytes = 4 * 1024 * 1024,
  }) async => ProviderHttpResponse(
    statusCode: 200,
    contentType: 'text/html',
    body: Uint8List.fromList(utf8.encode(htmlBody)),
  );
}

class _ValaSsoHttp extends ProviderHttp {
  _ValaSsoHttp({this.blockRedirect = false});

  final bool blockRedirect;
  String? refreshCid;
  String? submittedCid;
  bool bridgePosted = false;
  bool authCookieLeakedToSite = false;
  bool siteCookieLeakedToAuth = false;
  bool mediaHadCookie = false;
  bool mediaHadOrigin = false;

  @override
  Future<ProviderHttpResponse> sendWithoutRedirects(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
    int maxBodyBytes = 4 * 1024 * 1024,
  }) async {
    final cookie = headers['Cookie'] ?? '';
    if (uri.host == 'dl1.media.example') {
      mediaHadCookie = cookie.isNotEmpty;
      mediaHadOrigin = headers.containsKey('Origin');
      return ProviderHttpResponse(statusCode: 206, body: Uint8List(0));
    }

    if (uri.host == 'auth.example') {
      if (cookie.contains('site-session')) siteCookieLeakedToAuth = true;
      if (method == 'GET' && uri.path == '/vorod/') {
        return ProviderHttpResponse(
          statusCode: 200,
          contentType: 'text/html',
          setCookies: const ['wordpress_test_cookie=WP; Path=/; Secure'],
          body: Uint8List.fromList(
            utf8.encode(
              '<form id="loginform" method="post" action="https://auth.example/vorod/">'
              '<input type="text" name="log">'
              '<input type="password" name="pwd">'
              '<div class="cpdm-cap cpdm-cap--image" data-refresh="https://auth.example/">'
              '<input type="hidden" name="cpdm_cap_cid" value="cid-1">'
              '<input type="text" name="cpdm_cap_answer">'
              '<img class="cpdm-cap__img" src="${_dataUri(_validPng)}">'
              '</div>'
              '<input type="checkbox" name="rememberme" value="forever">'
              '<input type="hidden" name="redirect_to" value="https://auth.example/wp-admin/">'
              '<input type="hidden" name="testcookie" value="1">'
              '</form>',
            ),
          ),
        );
      }
      if (method == 'POST' && uri.path == '/') {
        final q = uri.queryParameters;
        if (q['cp'] == 'login' && q['step'] == 'bind') {
          final form = Uri.splitQueryString(utf8.decode(body!));
          expect(form['proof'], 'proof-value');
          expect(form['next'], '/');
          bridgePosted = true;
          return ProviderHttpResponse(
            statusCode: 303,
            location: 'https://auth.example/?cp=login&step=go&t=1',
            setCookies: const [
              '__Host-vala-xfer-1-source=src; Path=/; Secure; HttpOnly; SameSite=Lax',
            ],
            body: Uint8List(0),
          );
        }
        final form = Uri.splitQueryString(utf8.decode(body!));
        if (form['cpdm_captcha'] == 'refresh') {
          refreshCid = form['cid'];
          return ProviderHttpResponse(
            statusCode: 200,
            contentType: 'application/json',
            body: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'ok': true,
                  'cid': 'cid-2',
                  'img': _dataUri(_validPng2),
                }),
              ),
            ),
          );
        }
      }
      if (method == 'POST' && uri.path == '/vorod/') {
        final form = Uri.splitQueryString(utf8.decode(body!));
        submittedCid = form['cpdm_cap_cid'];
        if (blockRedirect) {
          return ProviderHttpResponse(
            statusCode: 302,
            location: 'https://evil.example/?token=secret-token',
            body: Uint8List(0),
          );
        }
        return ProviderHttpResponse(
          statusCode: 302,
          location: 'https://site.example/?cp=login&t=1&u=2',
          setCookies: const [
            'wordpress_logged_in_auth=auth-session; Path=/; Secure; HttpOnly',
          ],
          body: Uint8List(0),
        );
      }
      if (method == 'GET' && uri.path == '/' && uri.queryParameters['step'] == 'go') {
        return ProviderHttpResponse(
          statusCode: 303,
          location: 'https://site.example/?cp=login&step=finish&t=1',
          body: Uint8List(0),
        );
      }
    }

    if (uri.host == 'site.example') {
      if (cookie.contains('auth-session')) authCookieLeakedToSite = true;
      if (method == 'GET' && uri.queryParameters['u'] == '2') {
        return ProviderHttpResponse(
          statusCode: 200,
          contentType: 'text/html',
          setCookies: const [
            '__Host-vala-xfer-1=tok; Path=/; Secure; HttpOnly; SameSite=Lax',
          ],
          body: Uint8List.fromList(
            utf8.encode(
              '<form method="post" action="https://auth.example/?cp=login&t=1&step=bind">'
              '<input type="hidden" name="proof" value="proof-value">'
              '<input type="hidden" name="next" value="/">'
              '</form><script>document.forms[0].submit()</script>',
            ),
          ),
        );
      }
      if (method == 'GET' && uri.queryParameters['step'] == 'finish') {
        return ProviderHttpResponse(
          statusCode: 303,
          location: 'https://site.example/',
          setCookies: const [
            'wordpress_logged_in_site=site-session; Path=/; Secure; HttpOnly',
          ],
          body: Uint8List(0),
        );
      }
      if (method == 'GET' && uri.path == '/') {
        return ProviderHttpResponse(
          statusCode: 200,
          contentType: 'text/html',
          body: Uint8List.fromList(utf8.encode('<html>home</html>')),
        );
      }
      if (method == 'POST' && uri.path == '/wp-admin/admin-ajax.php') {
        final form = Uri.splitQueryString(utf8.decode(body!));
        if (form['action'] == 'vala_session_check') {
          final ok = cookie.contains('wordpress_logged_in_site=site-session');
          return ProviderHttpResponse(
            statusCode: 200,
            contentType: 'application/json',
            body: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'success': true,
                  'data': {'signed_in': ok},
                }),
              ),
            ),
          );
        }
      }
    }

    throw StateError('Unexpected request: $method $uri');
  }
}
