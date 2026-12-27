import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:content_sources/content_sources.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late ProviderHttp http;

  setUp(() {
    http = ProviderHttp();
  });

  tearDown(() => http.close());

  test('uses the researched HTTPS origin by default', () {
    final account = Film2MediaAccount(http: http);
    expect(account.origin, Uri.parse('https://www.honaryab.top'));
  });

  test('normalizes a configured HTTPS host and root path', () {
    final account = Film2MediaAccount(
      http: http,
      domain: () => Uri.parse('https://provider.example/'),
    );
    expect(account.origin, Uri.parse('https://provider.example'));
  });

  test('rejects unsafe credential origins', () {
    for (final unsafe in [
      Uri.parse('http://provider.example'),
      Uri.parse('https://user@provider.example'),
      Uri.parse('https://provider.example/path'),
      Uri.parse('https://provider.example/?continue=https://evil.example'),
    ]) {
      final account = Film2MediaAccount(http: http, domain: () => unsafe);
      expect(() => account.origin, throwsFormatException);
    }
  });

  test('submits the CAPTCHA session and completes both SSO hosts without sharing cookies', () async {
    final directory = await Directory.systemTemp.createTemp('film2media-test');
    addTearDown(() => directory.delete(recursive: true));
    final loginHttp = _LoginHttp();
    addTearDown(loginHttp.close);
    final account = Film2MediaAccount(
      http: loginHttp,
      sessionFile: File('${directory.path}/session.json'),
      domain: () => Uri.parse('https://provider.example'),
    );

    await account.beginLogin();
    await expectLater(
      account.getAuthenticated(account.origin.resolve('/quick-search')),
      throwsA(isA<ContentSourceFailure>()),
    );
    expect(
      await account.signIn(
        username: 'viewer',
        password: 'password',
        captcha: '1234',
      ),
      isNull,
    );
    expect(await account.signedIn, isTrue);
    expect(loginHttp.ssoHosts, [
      'ravinaz.top',
      'www.ravinaz.top',
      'www.myf2ms.top',
    ]);
  });

  test(
    'a blocked redirect is redacted and the next CAPTCHA starts fresh',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'film2media-test',
      );
      addTearDown(() => directory.delete(recursive: true));
      final loginHttp = _LoginHttp(blockFirstRedirect: true);
      addTearDown(loginHttp.close);
      final account = Film2MediaAccount(
        http: loginHttp,
        sessionFile: File('${directory.path}/session.json'),
        domain: () => Uri.parse('https://provider.example'),
      );
      await account.beginLogin();
      final error = await account.signIn(
        username: 'viewer',
        password: 'password',
        captcha: '1234',
      );
      expect(error, contains('unexpected.example'));
      expect(error, isNot(contains('private-query-value')));
      await account.beginLogin();
      expect(loginHttp.challengeCookies, [null, null]);
      expect(
        await account.signIn(
          username: 'viewer',
          password: 'password',
          captcha: '1234',
        ),
        isNull,
      );
    },
  );

  test('signed-in marker requires logout affordance and no password form', () {
    expect(
      Film2MediaAccount.hasSignedInProfileMarker(
        '<form><input name="password" type="password"></form>'
        '<a href="/logout/">خروج</a>',
      ),
      isFalse,
    );
    expect(
      Film2MediaAccount.hasSignedInProfileMarker(
        '<a href="/logout/">خروج</a><main>Welcome</main>',
      ),
      isTrue,
    );
    expect(
      Film2MediaAccount.hasSignedInProfileMarker('<main>Welcome</main>'),
      isFalse,
    );
  });

  test(
    'f2mn can complete sign-in on Honaryab and restore the mirror session',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'film2media-mirror-test',
      );
      addTearDown(() => directory.delete(recursive: true));
      final session = File('${directory.path}/session.json');
      final http = _MirrorHttp();
      addTearDown(http.close);
      Film2MediaAccount newAccount() => Film2MediaAccount(
        http: http,
        sessionFile: session,
        domain: () => Uri.https('www.f2mn.top'),
      );
      final account = newAccount();
      await account.beginLogin();
      expect(
        await account.signIn(
          username: 'viewer',
          password: 'pass',
          captcha: '1234',
        ),
        isNull,
      );
      expect(account.siteOrigin.host, 'www.honaryab.top');
      expect(await account.signedIn, isTrue);

      final restored = newAccount();
      expect(await restored.signedIn, isTrue);
      expect(restored.origin.host, 'www.f2mn.top');
      expect(restored.siteOrigin.host, 'www.honaryab.top');
      await restored.postAuthenticatedForm(
        restored.origin.resolve('/quick-search'),
        {'q': 'Movie'},
      );
      expect(http.searchedHonaryab, isTrue);
    },
  );
}

class _MirrorHttp extends ProviderHttp {
  bool searchedHonaryab = false;

  @override
  Future<ProviderHttpResponse> sendWithoutRedirects(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
    int maxBodyBytes = 4 * 1024 * 1024,
  }) async {
    ProviderHttpResponse redirect(String location) => ProviderHttpResponse(
      statusCode: 302,
      location: location,
      body: Uint8List(0),
    );
    if (uri.host == 'www.f2mn.top') {
      if (method == 'POST') {
        expect(headers['Cookie'], 'PHPSESSID=f2mn-challenge');
        return redirect('https://honaryab.top/?token=mirror-handoff');
      }
      if (uri.path == '/captcha.php') {
        return ProviderHttpResponse(
          statusCode: 200,
          contentType: 'image/png',
          setCookies: const ['PHPSESSID=f2mn-challenge; Path=/; Secure'],
          body: Uint8List.fromList([1]),
        );
      }
      return ProviderHttpResponse(
        statusCode: 200,
        contentType: 'text/html',
        body: Uint8List.fromList(
          utf8.encode(
            '<form action="/profile/" method="post"><input name="username">'
            '<input name="password"><input name="challenge_captcha">'
            '<img src="/captcha.php"></form>',
          ),
        ),
      );
    }
    if (uri.host == 'honaryab.top') {
      expect(method, 'GET');
      expect(headers['Cookie'], isNull);
      expect(body, isNull);
      return redirect('https://www.honaryab.top/?token=mirror-handoff');
    }
    expect(uri.host, 'www.honaryab.top');
    if (uri.path == '/') {
      expect(method, 'GET');
      expect(headers['Cookie'], isNull);
      return ProviderHttpResponse(
        statusCode: 302,
        location: '/profile/',
        setCookies: const [
          'wordpress_logged_in_fixture=honaryab-account; Path=/; Secure',
        ],
        body: Uint8List(0),
      );
    }
    expect(headers['Cookie'], 'wordpress_logged_in_fixture=honaryab-account');
    if (uri.path == '/quick-search') {
      expect(method, 'POST');
      searchedHonaryab = true;
      return ProviderHttpResponse(
        statusCode: 200,
        contentType: 'application/json',
        body: Uint8List.fromList('[]'.codeUnits),
      );
    }
    return ProviderHttpResponse(
      statusCode: 200,
      contentType: 'text/html',
      body: Uint8List.fromList('<a href="/logout/">Log out</a>'.codeUnits),
    );
  }
}

class _LoginHttp extends ProviderHttp {
  _LoginHttp({this.blockFirstRedirect = false});

  bool blockFirstRedirect;
  final ssoHosts = <String>[];
  final challengeCookies = <String?>[];

  @override
  Future<ProviderHttpResponse> sendWithoutRedirects(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
    int maxBodyBytes = 4 * 1024 * 1024,
  }) async {
    if (const {
      'ravinaz.top',
      'www.ravinaz.top',
      'www.myf2ms.top',
    }.contains(uri.host)) {
      ssoHosts.add(uri.host);
      expect(method, 'GET');
      expect(headers.containsKey('Cookie'), isFalse);
      expect(body, isNull);
      return ProviderHttpResponse(
        statusCode: 302,
        location: switch (uri.host) {
          'ravinaz.top' => 'https://www.ravinaz.top/sso-login',
          'www.ravinaz.top' => 'https://www.myf2ms.top/profile/#browser-only',
          _ => 'https://provider.example/profile/',
        },
        body: Uint8List(0),
      );
    }
    if (uri.host == 'provider.example') {
      expect(method, 'GET');
      return ProviderHttpResponse(
        statusCode: 302,
        location: 'https://www.provider.example/profile/',
        body: Uint8List(0),
      );
    }
    expect(uri.host, 'www.provider.example');
    if (uri.path == '/complete-login') {
      expect(method, 'GET');
      if (blockFirstRedirect) {
        blockFirstRedirect = false;
        return ProviderHttpResponse(
          statusCode: 302,
          location:
              'https://unexpected.example/profile/?token=private-query-value',
          body: Uint8List(0),
        );
      }
      return ProviderHttpResponse(
        statusCode: 302,
        location: 'https://ravinaz.top/sso-login',
        body: Uint8List(0),
      );
    }
    if (uri.path == '/captcha.php') {
      expect(headers['Referer'], 'https://www.provider.example/profile/');
      challengeCookies.add(headers['Cookie']);
      return ProviderHttpResponse(
        statusCode: 200,
        contentType: 'image/png',
        setCookies: const [
          'unused=bad; Expires=invalid',
          'PHPSESSID=challenge; Path=/; Secure; Expires=Sat, 04-Dec-2099 17:02:50 GMT',
        ],
        body: Uint8List.fromList([1]),
      );
    }
    if (method == 'POST') {
      expect(uri.path, '/profile/');
      expect(headers['Cookie'], 'PHPSESSID=challenge');
      expect(headers['Origin'], 'https://www.provider.example');
      expect(Uri.splitQueryString(utf8.decode(body!)), {
        'username': 'viewer',
        'password': 'password',
        'challenge_captcha': '1234',
        'native': '',
        'submit': 'current-form-value',
      });
      return ProviderHttpResponse(
        statusCode: 302,
        location: '/complete-login',
        setCookies: const [
          'wordpress_logged_in_fixture=active; Path=/; Secure',
        ],
        body: Uint8List(0),
      );
    }
    final signedIn =
        headers['Cookie']?.contains('wordpress_logged_in_fixture=active') ??
        false;
    return ProviderHttpResponse(
      statusCode: 200,
      contentType: 'text/html',
      body: Uint8List.fromList(
        utf8.encode(
          signedIn
              ? '<a href="/logout/">Log out</a>'
              : '<form><input name="search"></form>'
                    '<form method="post"><input name="username">'
                    '<input name="password"><input name="challenge_captcha">'
                    '<input type="hidden" name="native" value="">'
                    '<img src="/captcha.php"><button type="submit" name="submit" '
                    'value="current-form-value">Login</button></form>',
        ),
      ),
    );
  }
}
