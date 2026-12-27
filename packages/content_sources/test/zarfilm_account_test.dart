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

void main() {
  late ProviderHttp http;

  setUp(() {
    http = ProviderHttp();
  });

  tearDown(() => http.close());

  test('uses https://zarfilm.com by default and normalizes bare host', () {
    expect(ZarFilmAccount(http: http).origin, Uri.parse('https://zarfilm.com'));
    expect(
      ZarFilmAccount.validateOrigin(Uri.parse('zarfilm.mirror')),
      Uri.parse('https://zarfilm.mirror'),
    );
  });

  test('rejects unsafe credential origins', () {
    for (final unsafe in [
      Uri.parse('http://zarfilm.com'),
      Uri.parse('https://user@zarfilm.com'),
      Uri.parse('https://zarfilm.com/movies'),
      Uri.parse('https://zarfilm.com/?q=1'),
    ]) {
      final account = ZarFilmAccount(http: http, domain: () => unsafe);
      expect(() => account.origin, throwsFormatException);
    }
  });

  test(
    'selects login form, fetches & refreshes PNG CAPTCHA, signs in, and restores session',
    () async {
      final dir = await Directory.systemTemp.createTemp('zarfilm-acct-');
      addTearDown(() => dir.delete(recursive: true));
      final fake = _ZarFakeHttp();
      addTearDown(fake.close);

      final account = ZarFilmAccount(
        http: fake,
        sessionFile: File('${dir.path}/session.json'),
      );

      final cap1 = await account.beginLogin();
      expect(cap1.image, _validPng);

      final cap2 = await account.refreshCaptcha();
      expect(cap2.image, _validPng2);
      expect(fake.sawRndRefresh, isTrue);

      expect(
        await account.signIn(
          username: 'viewer',
          password: 'secret',
          captcha: '12345',
        ),
        isNull,
      );
      expect(fake.postedSecurityLogin, 'sec-login-1');
      expect(fake.postedCaptchaKey, 'key-login-1');
      expect(await account.signedIn, isTrue);

      final restored = ZarFilmAccount(
        http: fake,
        sessionFile: File('${dir.path}/session.json'),
      );
      expect(await restored.signedIn, isTrue);
    },
  );

  test('blocks unexpected redirect host and clears session on origin change', () async {
    final dir = await Directory.systemTemp.createTemp('zarfilm-redir-');
    addTearDown(() => dir.delete(recursive: true));
    final fake = _ZarFakeHttp(blockRedirect: true);
    addTearDown(fake.close);

    var currentDomain = Uri.parse('https://zarfilm.com');
    final account = ZarFilmAccount(
      http: fake,
      sessionFile: File('${dir.path}/session.json'),
      domain: () => currentDomain,
    );

    await account.beginLogin();
    final err = await account.signIn(
      username: 'viewer',
      password: 'secret',
      captcha: '12345',
    );
    expect(err, contains('evil.example'));
    expect(err, isNot(contains('secret-tok')));

    final rev = account.sessionRevision;
    currentDomain = Uri.parse('https://zarfilm-mirror.example');
    expect(await account.signedIn, isFalse);
    expect(account.sessionRevision, greaterThan(rev));
  });

  test('fails closed on challenge markers', () async {
    final dir = await Directory.systemTemp.createTemp('zarfilm-chal-');
    addTearDown(() => dir.delete(recursive: true));
    final fake = _ZarFakeHttp(challengeBody: '<div class="cf-challenge"></div>');
    addTearDown(fake.close);

    final account = ZarFilmAccount(
      http: fake,
      sessionFile: File('${dir.path}/session.json'),
    );
    await expectLater(
      account.beginLogin(),
      throwsA(
        isA<ContentSourceFailure>().having(
          (e) => e.code,
          'code',
          'provider.access_blocked',
        ),
      ),
    );
  });

  test('signed-in marker checks logout link and absent login link', () {
    expect(
      ZarFilmAccount.hasSignedInHomeMarker(
        '<a href="/wp-login.php?action=logout">خروج</a>',
      ),
      isTrue,
    );
    expect(
      ZarFilmAccount.hasSignedInHomeMarker(
        '<a href="/account/?tab=login">ورود</a>',
      ),
      isFalse,
    );
  });
}

class _ZarFakeHttp extends ProviderHttp {
  _ZarFakeHttp({this.blockRedirect = false, this.challengeBody});

  final bool blockRedirect;
  final String? challengeBody;
  bool sawRndRefresh = false;
  String? postedSecurityLogin;
  String? postedCaptchaKey;

  @override
  Future<ProviderHttpResponse> sendWithoutRedirects(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
    int maxBodyBytes = 4 * 1024 * 1024,
  }) async {
    final cookie = headers['Cookie'] ?? '';
    if (challengeBody != null) {
      return ProviderHttpResponse(
        statusCode: 200,
        contentType: 'text/html',
        body: Uint8List.fromList(utf8.encode(challengeBody!)),
      );
    }
    if (method == 'GET' && uri.path == '/account/' && uri.queryParameters.containsKey('auth_captcha')) {
      final isRefresh = uri.queryParameters.containsKey('rnd');
      if (isRefresh) sawRndRefresh = true;
      return ProviderHttpResponse(
        statusCode: 200,
        contentType: 'image/png',
        body: isRefresh ? _validPng2 : _validPng,
      );
    }
    if (method == 'GET' && uri.path == '/account/' && uri.queryParameters['tab'] == 'login') {
      return ProviderHttpResponse(
        statusCode: 200,
        contentType: 'text/html',
        body: Uint8List.fromList(
          utf8.encode(
            '<form method="post" action="https://zarfilm.com/account/?tab=register">'
            '<input type="hidden" name="security_register" value="sec-reg">'
            '<input type="hidden" name="captcha_key" value="key-reg">'
            '</form>'
            '<form id="login_login_form_zarfilm" method="post" action="https://zarfilm.com/account/?tab=login">'
            '<input type="hidden" name="backto" value="">'
            '<input type="hidden" name="security_login" value="sec-login-1">'
            '<input type="text" name="username">'
            '<input type="password" name="password">'
            '<input type="hidden" name="captcha_key" value="key-login-1">'
            '<input type="text" name="captcha">'
            '<img src="/account/?auth_captcha=tok1&amp;scope=login">'
            '<input type="hidden" name="logintosite" value="true">'
            '<input type="hidden" name="activatecode" value="">'
            '</form>',
          ),
        ),
      );
    }
    if (method == 'POST' && uri.path == '/account/') {
      final form = Uri.splitQueryString(utf8.decode(body!));
      postedSecurityLogin = form['security_login'];
      postedCaptchaKey = form['captcha_key'];
      if (blockRedirect) {
        return ProviderHttpResponse(
          statusCode: 302,
          location: 'https://evil.example/?token=secret-tok',
          body: Uint8List(0),
        );
      }
      return ProviderHttpResponse(
        statusCode: 302,
        location: 'https://zarfilm.com/',
        setCookies: const [
          'wordpress_logged_in_zar=active; Path=/; Secure; HttpOnly',
        ],
        body: Uint8List(0),
      );
    }
    if (method == 'GET' && uri.path == '/') {
      final ok = cookie.contains('wordpress_logged_in_zar=active');
      return ProviderHttpResponse(
        statusCode: 200,
        contentType: 'text/html',
        body: Uint8List.fromList(
          utf8.encode(
            ok
                ? '<a href="/wp-login.php?action=logout">خروج</a>'
                : '<a href="/account/?tab=login">ورود</a>',
          ),
        ),
      );
    }
    throw StateError('Unexpected request: $method $uri');
  }
}
