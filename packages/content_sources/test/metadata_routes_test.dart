import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'metadata and scores fall back to direct and remember the working door',
    () async {
      final first = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final second = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var firstCalls = 0;
      final paths = <String>[];
      first.listen((r) {
        firstCalls++;
        r.response.statusCode = 503;
        r.response.close();
      });
      second.listen((r) {
        paths.add(r.uri.toString());
        r.response.headers.contentType = ContentType.json;
        r.response.write('{"ok":true}');
        r.response.close();
      });
      final table = RouteTable()
        ..define(metaTarget, [
          'http://127.0.0.1:${first.port}$cataloguePath',
          'http://127.0.0.1:${second.port}$cataloguePath',
        ]);
      final http = ProviderHttp(null, BackupRouter(proxyUriOf: (_) => null));
      final routes = MetadataRoutes(table, http);
      try {
        expect(
          await routes.getJson(
            Uri.parse('$builtInMetaRoute/movie/1?language=en-US'),
          ),
          {'ok': true},
        );
        expect(
          await routes.getJson(Uri.parse('$builtInMetaRoute/omdb/?i=tt1')),
          {'ok': true},
        );
        expect(
          await routes.getJson(
            Uri.parse('https://meta.genotv.net/api/search?q=one'),
          ),
          {'ok': true},
        );
        expect(firstCalls, 1);
        expect(paths, [
          '$cataloguePath/movie/1?language=en-US',
          '$cataloguePath/omdb/?i=tt1',
          '/api/search?q=one',
        ]);
      } finally {
        http.close();
        await first.close(force: true);
        await second.close(force: true);
      }
    },
  );
  test('Playtorrio title resolution uses the shared metadata route', () async {
    final seen = <Uri>[];
    TmdbHelper.metadataGet = (uri) async {
      seen.add(uri);
      return {
        'media': [
          {'tmdb_id': 42, 'imdb_id': 'tt999999999'},
        ],
      };
    };
    try {
      expect(
        await TmdbHelper.resolveTmdbId(
          imdbId: 'tt999999999',
          title: 'synthetic',
          type: 'movie',
        ),
        42,
      );
      expect(seen.single.host, 'meta.genotv.net');
      expect(seen.single.path, '/api/search');
      expect(seen.single.queryParameters, {
        'q': 'tt999999999',
        'mode': 'full',
        'type': 'movie',
      });
    } finally {
      TmdbHelper.metadataGet = null;
    }
  });
}
