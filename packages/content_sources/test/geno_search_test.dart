import 'dart:async';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('title search uses GenoMeta search and its stable title IDs', () async {
    final client = TmdbClient(
      http: ProviderHttp(null, BackupRouter()),
      fetchJson: (uri) async {
        expect(uri.path, '/api/search');
        expect(uri.queryParameters, containsPair('q', 'inception 2010'));
        expect(uri.queryParameters, containsPair('mode', 'full'));
        return {
          'media': [
            {
              'tmdb_id': 27205,
              'media_type': 'movie',
              'title': 'Inception',
              'release_year': 2010,
            },
            {'tmdb_id': 1396, 'media_type': 'tv', 'title': 'Breaking Bad'},
            {
              'imdb_id': 'tt0000001',
              'media_type': 'movie',
              'title': 'No TMDB ID',
            },
          ],
        };
      },
    );

    final titles = await client.searchMulti('Inception 2010');
    expect(titles.map((title) => title.id), [27205, 1396]);
    expect(titles.first.year, 2010);
    expect(titles.last.isTv, isTrue);
  });

  test('title search retains imdbId and deduplicates by typed owner', () async {
    final client = TmdbClient(
      http: ProviderHttp(null, BackupRouter()),
      fetchJson: (uri) async {
        expect(uri.path, '/api/search');
        return {
          'media': [
            {
              'tmdb_id': 980431,
              'imdb_id': 'tt18259538',
              'media_type': 'movie',
              'title': 'Avatar Aang: The Last Airbender',
              'release_year': 2026,
            },
            {
              'tmdb_id': 980431,
              'imdb_id': 'tt18259538',
              'media_type': 'movie',
              'title': 'Avatar Aang: The Last Airbender',
              'release_year': 2026,
            },
            {
              'tmdb_id': 980431,
              'imdb_id': 'tt9999999',
              'media_type': 'tv',
              'title': 'Unrelated Show With Same Numeric TMDB ID',
              'release_year': 2021,
            },
          ],
        };
      },
    );

    final titles = await client.searchMulti('avatar aang');
    expect(titles, hasLength(2));
    expect(titles.first.id, 980431);
    expect(titles.first.isTv, isFalse);
    expect(titles.first.imdbId, 'tt18259538');
    expect(titles.first.title, 'Avatar Aang: The Last Airbender');
    expect(titles.first.year, 2026);
    expect(titles.last.id, 980431);
    expect(titles.last.isTv, isTrue);
    expect(titles.last.imdbId, 'tt9999999');
  });

  test('titlePage separates instant typeahead and full submit search budgets', () async {
    final seen = <Uri>[];
    final client = TmdbClient(
      http: ProviderHttp(null, BackupRouter()),
      fetchJson: (uri) async {
        seen.add(uri);
        return {
          'media': [
            {
              'tmdb_id': 27205,
              'media_type': 'movie',
              'title': 'Inception',
              'release_year': 2010,
            },
          ],
        };
      },
    );

    final instantPage = await client.titlePage(
      isTv: false,
      searchText: 'Inception',
      instant: true,
    );
    expect(instantPage.items, hasLength(1));
    expect(seen.last.queryParameters, containsPair('mode', 'instant'));
    expect(seen.last.queryParameters, containsPair('type', 'movie'));
    expect(seen.last.queryParameters, containsPair('limit', '12'));

    final fullPage = await client.titlePage(
      isTv: true,
      searchText: 'Inception',
      instant: false,
    );
    expect(fullPage.items, hasLength(1));
    expect(seen.last.queryParameters, containsPair('mode', 'full'));
    expect(seen.last.queryParameters, containsPair('type', 'tv'));
    expect(seen.last.queryParameters, containsPair('limit', '50'));
  });

  test(
    'P15: outgoing search queries are normalized and clamped to <= 100 chars',
    () async {
      final seenQueries = <String>[];
      final client = TmdbClient(
        http: ProviderHttp(null, BackupRouter()),
        fetchJson: (uri) async {
          seenQueries.add(uri.queryParameters['q'] ?? '');
          return {'media': const []};
        },
      );

      final long200 = '  ${List.filled(200, 'A').join()}  ';
      final page = await client.titlePage(
        isTv: false,
        searchText: long200,
      );
      expect(page.items, isEmpty);
      expect(seenQueries, hasLength(1));
      expect(
        seenQueries.single.length,
        lessThanOrEqualTo(TmdbClient.maxSearchQueryLength),
      );
      expect(seenQueries.single, List.filled(100, 'a').join());

      // Whitespace-only query returns empty without hitting the network.
      expect(await client.searchMulti('    \t\n  '), isEmpty);
      expect(seenQueries, hasLength(1));

      // Surrogate pair right on the 100-char boundary is not split.
      final withEmoji = '${'x' * 99}🎬trailing';
      final clamped = TmdbClient.normalizeSearchQuery(withEmoji);
      expect(clamped.length, lessThanOrEqualTo(100));
      expect(clamped, 'x' * 99);
    },
  );

  test('search retries transient 503 with bounded cap of 3 total attempts', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var calls = 0;
    server.listen((req) async {
      calls++;
      req.response.statusCode = 503;
      await req.response.close();
    });
    final http = ProviderHttp(null, BackupRouter());
    addTearDown(http.close);
    final client = TmdbClient(
      http: http,
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}/api/catalogue'),
      scheduler: ResilientHttpScheduler.metadata(sleep: (_) async {}),
    );

    await expectLater(
      client.searchMulti('zzzzqqqqxxxx9999'),
      throwsA(
        isA<ContentSourceFailure>().having(
          (f) => f.code,
          'code',
          'provider.unavailable',
        ),
      ),
    );
    expect(calls, 3);
  });

  test('cancelled search request throws RequestCancelledException promptly', () async {
    final gate = Completer<void>();
    final client = TmdbClient(
      http: ProviderHttp(null, BackupRouter()),
      fetchJson: (_) async {
        await gate.future;
        return {'media': const []};
      },
    );
    final cancel = RequestCancelToken();
    final future = client.searchInstant('dune', cancel: cancel);
    await Future<void>.delayed(Duration.zero);
    cancel.cancel();

    await expectLater(future, throwsA(isA<RequestCancelledException>()));
    gate.complete();
  });
}
