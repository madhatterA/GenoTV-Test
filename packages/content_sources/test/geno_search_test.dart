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
    'P15/S21: outgoing search queries are normalized and clamped to <= 120 runes',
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
        seenQueries.single.runes.length,
        lessThanOrEqualTo(TmdbClient.maxSearchQueryLength),
      );
      expect(
        seenQueries.single,
        List.filled(TmdbClient.maxSearchQueryLength, 'a').join(),
      );

      // Whitespace-only query returns empty without hitting the network.
      expect(await client.searchMulti('    \t\n  '), isEmpty);
      expect(seenQueries, hasLength(1));

      // Surrogate pair right on the 120-rune boundary is preserved cleanly without splitting.
      final withEmoji = '${'x' * 119}🎬trailing';
      final clamped = TmdbClient.normalizeSearchQuery(withEmoji);
      expect(clamped.runes.length, TmdbClient.maxSearchQueryLength);
      expect(clamped, '${'x' * 119}🎬');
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

  test(
    'T01 & S10 & S13: search keeps all content_class entries, hydrates backdrop_path directly, and parses people nm.../profile_path',
    () async {
      final client = TmdbClient(
        http: ProviderHttp(null, BackupRouter()),
        fetchJson: (uri) async {
          expect(uri.path, '/api/search');
          return {
            'media': [
              {
                'tmdb_id': 101,
                'imdb_id': 'tt1000101',
                'media_type': 'movie',
                'title': 'Short Piece',
                'release_year': 2023,
                'backdrop_path': '/short_bg.jpg',
                'content_class': 'short_film',
              },
              {
                'tmdb_id': 102,
                'imdb_id': 'tt1000102',
                'media_type': 'movie',
                'title': 'Best Of Compilation',
                'release_year': 2022,
                'backdrop_path': '/comp_bg.jpg',
                'content_class': 'compilation_video',
              },
              {
                'tmdb_id': 103,
                'imdb_id': 'tt1000103',
                'media_type': 'tv',
                'title': 'Holiday Special',
                'release_year': 2024,
                'backdrop_path': '/spec_bg.jpg',
                'content_class': 'tv_special_or_episode',
              },
              {
                'tmdb_id': 104,
                'imdb_id': 'tt1000104',
                'media_type': 'tv',
                'title': 'Late Night Talk',
                'release_year': 2024,
                'content_class': 'reality_talk_news',
              },
            ],
            'people': [
              {
                'person_id': 'nm0000206',
                'tmdb_person_id': 6384,
                'name': 'Keanu Reeves',
                'known_for_department': 'Acting',
                'profile_path': '/keanu.jpg',
              },
            ],
          };
        },
      );

      final result = await client.searchAll('special');
      expect(result.media.map((m) => m.contentClass), [
        'short_film',
        'compilation_video',
        'tv_special_or_episode',
        'reality_talk_news',
      ]);
      expect(result.media.first.backdropPath, '/short_bg.jpg');
      expect(result.people.single.imdbId, 'nm0000206');
      expect(result.people.single.profilePath, '/keanu.jpg');

      final catalogue = TmdbCatalogue(client: client);
      final item = catalogue.titleItem(result.media.first);
      expect(
        catalogue.backdrops[item.id].toString(),
        'https://img.genotv.net/t/p/w1280/short_bg.jpg',
      );
    },
  );

  test(
    'compactBackdrop selects w780 on phones and w1280 on desktop/TV',
    () {
      expect(TmdbImageSize.backdropSizeFor(compact: true), 'w780');
      expect(TmdbImageSize.backdropSizeFor(compact: false), 'w1280');

      final client = TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('https://meta.genotv.net'),
      );
      final title = const TmdbTitle(
        id: 550,
        isTv: false,
        title: 'Fight Club',
        backdropPath: '/fc_bg.jpg',
      );
      final phoneCat = TmdbCatalogue(
        client: client,
        compactBackdrop: () => true,
      );
      final phoneItem = phoneCat.titleItem(title);
      expect(
        phoneCat.backdrops[phoneItem.id].toString(),
        'https://img.genotv.net/t/p/w780/fc_bg.jpg',
      );

      final desktopCat = TmdbCatalogue(
        client: client,
        compactBackdrop: () => false,
      );
      final desktopItem = desktopCat.titleItem(title);
      expect(
        desktopCat.backdrops[desktopItem.id].toString(),
        'https://img.genotv.net/t/p/w1280/fc_bg.jpg',
      );
    },
  );

  test(
    'exportPrefixSnapshot and seedPrefixSnapshot round-trip cold search matches',
    () async {
      final client = TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('https://meta.genotv.net'),
        fetchJson: (uri) async {
          if (uri.path.contains('/tv')) {
            return {
              'page': 1,
              'total_pages': 1,
              'results': [
                {
                  'id': 1396,
                  'name': 'Breaking Bad',
                  'first_air_date': '2008-01-20',
                  'popularity': 95.0,
                },
              ],
            };
          }
          return {
            'page': 1,
            'total_pages': 1,
            'results': [
              {
                'id': 603,
                'title': 'The Matrix',
                'release_date': '1999-03-31',
                'popularity': 99.0,
              },
            ],
          };
        },
      );
      await client.trending(isTv: false);
      await client.trending(isTv: true);
      final snapshot = client.exportPrefixSnapshot(maxItems: 200);
      expect(snapshot, hasLength(2));
      expect(snapshot.first.keys.toSet(), {'id', 'title', 'kind', 'year'});

      final cold = TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('https://meta.genotv.net'),
      );
      expect(cold.cachedPrefixMatches('mat'), isEmpty);
      expect(cold.seedPrefixSnapshot(snapshot), 2);
      final movieHits = cold.cachedPrefixMatches('mat');
      expect(movieHits, hasLength(1));
      expect(movieHits.single.id, 603);
      expect(movieHits.single.isTv, isFalse);
      final tvHits = cold.cachedPrefixMatches('break');
      expect(tvHits, hasLength(1));
      expect(tvHits.single.id, 1396);
      expect(tvHits.single.isTv, isTrue);
    },
  );
}
