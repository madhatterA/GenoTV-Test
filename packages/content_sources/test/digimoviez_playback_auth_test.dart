import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'signed-out session prompts QR sign-in and valid auth_token or QR cookie resolves links',
    () async {
      final directory = await Directory.systemTemp.createTemp('digi-auth-');
      addTearDown(() => directory.delete(recursive: true));
      final session = File('${directory.path}/session.json');
      final http = _DigiHttp();
      final provider = DigiMoviezProvider(
        http: http,
        logger: MemoryLogger(),
        sessionFile: session,
      );
      addTearDown(provider.dispose);
      const item = MediaItem(
        id: 'm',
        title: 'Movie',
        kind: MediaKind.movie,
        imdbId: 'tt1234567',
      );

      expect(await provider.signedIn, isFalse);
      await expectLater(
        provider.resolve(item),
        throwsA(
          isA<ContentSourceFailure>().having(
            (error) => error.message,
            'message',
            allOf(
              contains('QR'),
              isNot(contains('username')),
              isNot(contains('password')),
            ),
          ),
        ),
      );

      // Existing valid auth_token session is preserved and sent as authorization.
      await writeSession(session, {
        'auth_token': 'fixture-api-token',
        'provider': 'digimoviez-app',
      });
      expect(await provider.signedIn, isTrue);
      expect((await provider.resolve(item)).single.uri.host, 'media.example');
      expect(http.lastHeaders['authorization'], 'fixture-api-token');
      expect(http.lastHeaders.containsKey('Cookie'), isFalse);

      // QR-saved login cookie also signs in and authenticates detail requests.
      await writeSession(session, {
        'cookie': 'wordpress_logged_in_fixture=web',
        'provider': 'digimoviez-qr',
      });
      expect(await provider.signedIn, isTrue);
      expect((await provider.resolve(item)).single.uri.host, 'media.example');
      expect(http.lastHeaders['Cookie'], 'wordpress_logged_in_fixture=web');
    },
  );
}

class _DigiHttp extends ProviderHttp {
  Map<String, String> lastHeaders = const {};

  @override
  Future<String?> getText(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
  }) async {
    expect(uri.path, '/tt1234567/');
    return '<body class="postid-42"><a class="imdb_icon_holder" '
        'href="https://www.imdb.com/title/tt1234567/"></a></body>';
  }

  @override
  Future<Object?> getJson(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
  }) async {
    expect(uri.path, '/api/app/v1/get_movie_detail');
    expect(uri.queryParameters['movie_id'], '42');
    lastHeaders = headers;
    return {
      'status': true,
      'movie_download_urls': [
        {'file': 'https://media.example/movie.mkv'},
      ],
    };
  }
}
