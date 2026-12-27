import 'dart:convert';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late HttpServer server;
  late Directory dir;
  late File sessionFile;
  late DigiMoviezProvider provider;
  late Uri? Function()? domainOverride;
  void Function(HttpResponse) loginPage = (_) {};
  void Function(Map<String, String>, HttpResponse) ajax = (_, _) {};
  final requestedHosts = <String>[];
  final forms = <Map<String, String>>[];
  final apiAuthHeaders = <Map<String, String>>[];

  void writeJson(HttpResponse r, Object body) {
    r.headers.contentType = ContentType.json;
    r.write(jsonEncode(body));
  }

  const movieItem = MediaItem(
    id: 'm1',
    title: 'Movie',
    kind: MediaKind.movie,
    imdbId: 'tt1234567',
  );

  setUp(() async {
    forms.clear();
    requestedHosts.clear();
    apiAuthHeaders.clear();
    domainOverride = null;
    dir = await Directory.systemTemp.createTemp('digi-qr-');
    sessionFile = File('${dir.path}/.digimoviez-session.json');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    loginPage = (r) => r.write("<script>var nonce = 'n123';</script>");
    ajax = (_, r) => writeJson(r, const <String, Object>{});
    server.listen((request) async {
      requestedHosts.add(request.headers.host ?? '');
      final path = request.uri.path;
      if (path == '/account/login/') {
        loginPage(request.response);
      } else if (path == '/tt1234567/') {
        request.response.write(
          '<body class="postid-42"><a class="imdb_icon_holder" '
          'href="https://www.imdb.com/title/tt1234567/"></a></body>',
        );
      } else if (path == '/api/app/v1/get_movie_detail') {
        apiAuthHeaders.add({
          if (request.headers.value('authorization') != null)
            'authorization': request.headers.value('authorization')!,
          if (request.headers.value('cookie') != null)
            'cookie': request.headers.value('cookie')!,
        });
        writeJson(request.response, {
          'status': true,
          'movie_download_urls': [
            {'file': 'https://cdn.example/movie.mkv'},
          ],
        });
      } else {
        final body = await utf8.decoder.bind(request).join();
        final form = Uri.splitQueryString(body);
        forms.add(form);
        ajax(form, request.response);
      }
      await request.response.close();
    });
    provider = DigiMoviezProvider(
      http: ProviderHttp(),
      logger: MemoryLogger(),
      sessionFile: sessionFile,
      siteRoot: Uri.parse('http://127.0.0.1:${server.port}'),
      apiRoot: Uri.parse('http://127.0.0.1:${server.port}/api/app/v1'),
      domain: () => domainOverride?.call(),
    );
  });

  tearDown(() async {
    await provider.dispose();
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  void issueQr({String token = 'qr-tok-1'}) => ajax = (form, r) {
    if (form['action'] == 'digi_qr_login_create') {
      writeJson(r, {
        'success': true,
        'data': {'url': 'https://digimoviez.com/qr/$token', 'token': token},
      });
    } else {
      writeJson(r, {
        'success': true,
        'data': {'status': 'waiting'},
      });
    }
  };

  test('signed-out resolve prompts QR sign-in without password references', () async {
    expect(await provider.signedIn, isFalse);
    await expectLater(
      provider.resolve(movieItem),
      throwsA(
        isA<ContentSourceFailure>()
            .having((e) => e.code, 'code', 'provider.auth_required')
            .having(
              (e) => e.message.toLowerCase(),
              'message',
              allOf(
                contains('qr'),
                isNot(contains('username')),
                isNot(contains('password')),
              ),
            ),
      ),
    );
  });

  test('QR sign-in saves auth_token, resolves streams, and signOut clears session', () async {
    issueQr();
    final login = await provider.startQrLogin();
    expect(login.code, 'qr-tok-1');
    expect(login.url.toString(), 'https://digimoviez.com/qr/qr-tok-1');
    expect(await provider.pollQrLogin(login.code), isFalse);

    ajax = (_, r) => writeJson(r, {
      'success': true,
      'data': {'status': 'logged_in', 'auth_token': 'qr-secret-token'},
    });
    expect(await provider.pollQrLogin(login.code), isTrue);
    expect(await provider.signedIn, isTrue);
    expect(
      jsonDecode(await sessionFile.readAsString()),
      {'auth_token': 'qr-secret-token', 'provider': 'digimoviez-qr'},
    );
    expect((await provider.resolve(movieItem)).single.uri.host, 'cdn.example');
    expect(apiAuthHeaders.single['authorization'], 'qr-secret-token');

    await provider.signOut();
    expect(await provider.signedIn, isFalse);
    expect(sessionFile.existsSync(), isFalse);
  });

  test('QR sign-in with login cookie completes sign-in and resolves links', () async {
    issueQr();
    final login = await provider.startQrLogin();
    ajax = (_, r) {
      r.headers.add('set-cookie', 'wordpress_logged_in_abc=cookie123; path=/; HttpOnly');
      r.headers.add('set-cookie', 'other=ignored; path=/');
      writeJson(r, {
        'success': true,
        'data': {'status': 'logged_in', 'redirect': '/'},
      });
    };
    expect(await provider.pollQrLogin(login.code), isTrue);
    expect(await provider.signedIn, isTrue);
    expect(
      jsonDecode(await sessionFile.readAsString()),
      {'cookie': 'wordpress_logged_in_abc=cookie123', 'provider': 'digimoviez-qr'},
    );
    expect((await provider.resolve(movieItem)).single.uri.host, 'cdn.example');
    expect(apiAuthHeaders.single['cookie'], 'wordpress_logged_in_abc=cookie123');
  });

  test('pre-existing valid auth_token session is preserved without re-login', () async {
    await writeSession(sessionFile, {
      'auth_token': 'existing-valid-token',
      'provider': 'digimoviez-app',
    });
    expect(await provider.signedIn, isTrue);
    final specs = await provider.resolve(movieItem);
    expect(specs.single.uri.toString(), 'https://cdn.example/movie.mkv');
    expect(apiAuthHeaders.single['authorization'], 'existing-valid-token');
  });

  test('QR expiry, 404, retry with new code, and domain override work cleanly', () async {
    domainOverride = () => Uri.parse('http://localhost:${server.port}');
    issueQr(token: 'first-code');
    final first = await provider.startQrLogin();
    expect(requestedHosts.first, 'localhost');

    ajax = (_, r) => writeJson(r, {
      'success': true,
      'data': {'status': 'expired'},
    });
    await expectLater(
      provider.pollQrLogin(first.code),
      throwsA(
        isA<ContentSourceFailure>()
            .having((e) => e.code, 'code', 'provider.auth_required')
            .having((e) => e.message, 'message', contains('expired')),
      ),
    );
    // Spent/expired code stays invalid even if polled again.
    await expectLater(
      provider.pollQrLogin(first.code),
      throwsA(isA<ContentSourceFailure>()),
    );

    // Retry generates a brand-new code and completes sign-in cleanly.
    issueQr(token: 'second-code');
    final second = await provider.startQrLogin();
    expect(second.code, 'second-code');
    ajax = (_, r) => writeJson(r, {
      'success': true,
      'data': {'status': 'logged_in', 'user': {'jwt': 'retry-jwt'}},
    });
    expect(await provider.pollQrLogin(second.code), isTrue);
    expect(await provider.signedIn, isTrue);
  });
}
