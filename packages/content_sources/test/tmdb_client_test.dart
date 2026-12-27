import 'dart:io';
import 'dart:convert';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:core/core.dart'
    show
        BoundedRetryPolicy,
        JsonDiskCache,
        MemoryLogger,
        ResilientHttpScheduler,
        cataloguePath;
import 'package:flutter_test/flutter_test.dart';

String _fixture(String name) =>
    File('test/fixtures/tmdb/$name.json').readAsStringSync();

void main() {
  late HttpServer server;
  late Uri baseUrl;
  late Directory tempDir;
  bool unauthorized = false;
  final searched = <String>[];

  setUp(() async {
    unauthorized = false;
    searched.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = Uri.parse('http://127.0.0.1:${server.port}');
    server.listen((request) async {
      if (unauthorized) {
        request.response.statusCode = 401;
        await request.response.close();
        return;
      }
      expect(request.uri.queryParameters.containsKey('api_key'), isFalse);
      final path = request.uri.path;
      if (path == '/api/search') {
        searched.add(request.uri.queryParameters['q']!);
      } else {
        expect(request.uri.queryParameters['language'], 'en-US');
      }
      if (path == '/discover/movie') {
        expect(request.uri.queryParameters['with_genres'], '28');
      }
      final body = switch (path) {
        '/trending/movie/week' => _fixture('trending_movie'),
        '/api/search' => jsonEncode({
          'media': [
            {'tmdb_id': 27205, 'media_type': 'movie', 'title': 'Inception'},
          ],
        }),
        '/movie/27205' => jsonEncode({
          ...jsonDecode(_fixture('movie_27205')) as Map<String, dynamic>,
          'keywords': {
            'keywords': [
              {'id': 123, 'name': 'dream'},
            ],
          },
          'credits': {
            'crew': [
              {
                'name': 'Director Name',
                'job': 'Director',
                'profile_path': '/director.jpg',
              },
            ],
            'cast': [
              {'name': 'Actor Name', 'character': 'Lead', 'profile_path': null},
            ],
          },
        }),
        '/discover/movie' => _fixture('trending_movie'),
        '/person/9/combined_credits' => jsonEncode({
          'cast': [
            {'id': 1, 'media_type': 'movie', 'title': 'Low', 'popularity': 5},
            {'id': 2, 'media_type': 'tv', 'name': 'High', 'popularity': 50},
            {'id': 1, 'media_type': 'movie', 'title': 'Low', 'popularity': 5},
            {'id': 3, 'media_type': 'person', 'name': 'Skip'},
          ],
          'crew': [
            {
              'id': 4,
              'media_type': 'movie',
              'title': 'Dir',
              'job': 'Director',
              'popularity': 20,
            },
            {'id': 5, 'media_type': 'movie', 'title': 'Cam', 'job': 'Camera'},
          ],
        }),
        '/tv/1396' => _fixture('tv_1396'),
        '/tv/1396/season/2' => _fixture('tv_1396_season_2'),
        _ => throw StateError('unexpected path $path'),
      };
      request.response.write(body);
      await request.response.close();
    });
    tempDir = await Directory.systemTemp.createTemp('tmdb-test');
  });

  tearDown(() async {
    await server.close(force: true);
    await tempDir.delete(recursive: true);
  });

  TmdbClient client() => TmdbClient(http: ProviderHttp(), baseUrl: baseUrl);

  test('trending parses movie results', () async {
    final results = await client().trending(isTv: false);
    expect(results, isNotEmpty);
    expect(results.every((t) => !t.isTv), isTrue);
    expect(results.every((t) => t.title.isNotEmpty), isTrue);
  });

  test('searchMulti keeps movie and tv, drops person', () async {
    final results = await client().searchMulti('Inception');
    expect(results.any((t) => t.id == 27205 && !t.isTv), isTrue);
  });

  test('search text goes out trimmed, lower-case, single spaces', () async {
    await client().searchMulti('  The   INCEPTION ');
    await client().titlePage(isTv: false, searchText: ' Inception\t');
    expect(searched, ['the inception', 'inception']);
  });

  test('movie parses details including imdb id and year', () async {
    final details = await client().movie(27205);
    expect(details.imdbId, 'tt1375666');
    expect(details.year, 2010);
    expect(details.runtimeMinutes, isNotNull);
    expect(details.genres, isNotEmpty);
    expect(details.genreIds.first.id, 28);
    expect(
      details.countries.any(
        (c) => c.name == 'United Kingdom' && c.code == 'GB',
      ),
      isTrue,
    );
    expect(details.keywords.single.name, 'dream');
    expect(details.people.map((p) => p.name), ['Director Name', 'Actor Name']);
    expect(details.people.first.profilePath, '/director.jpg');
    expect(details.people.first.isCrew, isTrue);
    expect(details.people.last.isCrew, isFalse);
  });

  test('paged discover parses results with typed filters', () async {
    final page = await client().titlePage(isTv: false, genreIds: [28]);
    expect(page.items, isNotEmpty);
    await expectLater(
      client().titlePage(isTv: false, sort: 'invalid'),
      throwsArgumentError,
    );
  });

  test('tv parses details including imdb id and seasons', () async {
    final details = await client().tv(1396);
    expect(details.imdbId, 'tt0903747');
    expect(details.seasons.any((s) => s.number == 2), isTrue);
  });

  test('season parses episodes', () async {
    final detail = await client().season(1396, 2);
    expect(detail.episodes, hasLength(13));
    expect(
      detail.episodes.firstWhere((e) => e.episodeNumber == 3).name,
      'Bit by a Dead Bee',
    );
  });

  test('year rule: short or non-numeric date yields null', () {
    expect(tmdbYearOf(null), isNull);
    expect(tmdbYearOf(''), isNull);
    expect(tmdbYearOf('abc'), isNull);
    expect(tmdbYearOf('2010-07-15'), 2010);
  });

  test('HTTP 401 surfaces authRequired', () async {
    unauthorized = true;
    await expectLater(
      client().trending(isTv: false),
      throwsA(
        isA<ContentSourceFailure>().having(
          (e) => e.code,
          'code',
          'provider.auth_required',
        ),
      ),
    );
  });

  test('person credit counts separate clicked cast and crew roles', () async {
    expect(await client().personCreditCounts(9), (movies: 1, tv: 1));
    expect(await client().personCreditCounts(9, crew: true), (
      movies: 2,
      tv: 0,
    ));
  });

  test(
    'GenoMeta filtered trending queries route to /discover instead of scanning /trending',
    () async {
      final seen = <Uri>[];
      final geno = TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('https://meta.example$cataloguePath'),
        fetchJson: (uri) async {
          seen.add(uri);
          return {
            'page': 1,
            'total_pages': 1,
            'results': [
              {'id': 10, 'name': 'Western Show', 'title': 'Western Movie'},
            ],
          };
        },
      );

      // C2-tv: Western TV chip (genre 37) with trending: true -> /discover/tv
      await geno.titlePage(isTv: true, trending: true, genreIds: [37]);
      expect(seen.last.path, '$cataloguePath/discover/tv');
      expect(seen.last.queryParameters['with_genres'], '37');

      // Year-filtered trending movie -> /discover/movie
      await geno.titlePage(isTv: false, trending: true, yearFrom: 2020);
      expect(seen.last.path, '$cataloguePath/discover/movie');
      expect(seen.last.queryParameters['primary_release_date.gte'], '2020-01-01');

      // yearTo-filtered trending TV -> /discover/tv
      await geno.titlePage(isTv: true, trending: true, yearTo: 2022);
      expect(seen.last.path, '$cataloguePath/discover/tv');
      expect(seen.last.queryParameters['first_air_date.lte'], '2022-12-31');

      // Country-filtered trending TV -> /discover/tv
      await geno.titlePage(isTv: true, trending: true, countryCode: 'US');
      expect(seen.last.path, '$cataloguePath/discover/tv');
      expect(seen.last.queryParameters['with_origin_country'], 'US');

      // Unfiltered trending stays on /trending/tv/week
      await geno.titlePage(isTv: true, trending: true);
      expect(seen.last.path, '$cataloguePath/trending/tv/week');
    },
  );

  test(
    'fetchJson bypasses outer TmdbClient scheduler timeout so MetadataRoutes retries/fallback survive',
    () async {
      var calls = 0;
      final tightScheduler = ResilientHttpScheduler.metadata(
        policy: BoundedRetryPolicy(
          maxRetries: 0,
          attemptTimeout: const Duration(milliseconds: 50),
          wallTimeout: const Duration(milliseconds: 50),
        ),
      );
      final geno = TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('https://meta.example$cataloguePath'),
        scheduler: tightScheduler,
        fetchJson: (uri) async {
          calls++;
          // Simulate MetadataRoutes retry + backup fallback taking longer than
          // the outer scheduler's 50ms attemptTimeout.
          await Future<void>.delayed(const Duration(milliseconds: 120));
          return {
            'genres': [
              {'id': 37, 'name': 'Western'},
            ],
          };
        },
      );

      final genres = await geno.genres(isTv: true);
      expect(calls, 1);
      expect(genres.single.name, 'Western');
    },
  );

  test(
    'decodes >= 32 KB payloads accurately via Isolate.run path (S37)',
    () async {
      final largePayload = jsonEncode({
        'page': 1,
        'total_pages': 1,
        'results': [
          for (var i = 1; i <= 180; i++)
            {
              'id': i,
              'title': 'Large Catalogue Movie #$i',
              'overview': 'Overview padding ' * 12,
              'release_date': '2024-05-01',
              'poster_path': '/poster_$i.jpg',
              'backdrop_path': '/backdrop_$i.jpg',
              'popularity': 1000.0 - i,
            },
        ],
      });
      expect(
        largePayload.length,
        greaterThanOrEqualTo(TmdbClient.isolateDecodeThresholdBytes),
      );

      final decoded = await TmdbClient.decodeJsonPayload(largePayload);
      expect(decoded, isA<Map<String, dynamic>>());
      expect((decoded as Map)['results'], hasLength(180));

      final isoClient = TmdbClient(
        http: ProviderHttp(),
        baseUrl: baseUrl,
        fetchJson: (_) async => largePayload,
      );
      final titles = await isoClient.trending(isTv: false);
      expect(titles, hasLength(180));
      expect(titles.first.title, 'Large Catalogue Movie #1');
      expect(titles.last.title, 'Large Catalogue Movie #180');
    },
  );

  test(
    'preloadFromDisk and cachedPrefixMatches hydrate trending and match prefixes synchronously (S35/S43)',
    () async {
      final disk = JsonDiskCache(tempDir, MemoryLogger(), maxBytes: 1 << 20);
      await disk.write('/trending/movie/week?language=en-US&page=1', {
        'page': 1,
        'total_pages': 1,
        'results': [
          {
            'id': 27205,
            'title': 'Inception',
            'release_date': '2010-07-16',
            'poster_path': '/inception.jpg',
            'backdrop_path': '/inception_bg.jpg',
            'popularity': 95.0,
          },
          {
            'id': 157336,
            'title': 'Interstellar',
            'release_date': '2014-11-07',
            'poster_path': '/interstellar.jpg',
            'popularity': 120.0,
          },
          {
            'id': 155,
            'title': 'The Dark Knight',
            'release_date': '2008-07-18',
            'popularity': 110.0,
          },
        ],
      });

      final preloadedClient = TmdbClient(
        http: ProviderHttp(),
        baseUrl: baseUrl,
        disk: disk,
      );
      final count = await preloadedClient.preloadFromDisk();
      expect(count, 1);

      final peeked = preloadedClient.peekTrending(isTv: false);
      expect(peeked, isNotNull);
      expect(peeked!.map((t) => t.title), [
        'Inception',
        'Interstellar',
        'The Dark Knight',
      ]);

      final prefixHits = preloadedClient.cachedPrefixMatches('in');
      expect(prefixHits.map((t) => t.title), ['Interstellar', 'Inception']);

      final wordPrefixHits = preloadedClient.cachedPrefixMatches('dark');
      expect(wordPrefixHits.map((t) => t.title), ['The Dark Knight']);
    },
  );

  test(
    'S14: adult and softcore filters default to hidden in query params and defense-in-depth',
    () async {
      var hideAdult = true;
      var hideSoftcore = true;
      final seen = <Uri>[];
      final geno = TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('https://meta.example$cataloguePath'),
        hideAdult: () => hideAdult,
        hideSoftcore: () => hideSoftcore,
        fetchJson: (uri) async {
          seen.add(uri);
          if (uri.path == '/api/search') {
            return {
              'media': [
                {
                  'tmdb_id': 1,
                  'media_type': 'movie',
                  'title': 'Family Film',
                  'adult': false,
                  'softcore': false,
                },
                {
                  'tmdb_id': 2,
                  'media_type': 'movie',
                  'title': 'Adult Film',
                  'adult': true,
                  'softcore': false,
                },
                {
                  'tmdb_id': 3,
                  'media_type': 'movie',
                  'title': 'Softcore Film',
                  'adult': false,
                  'softcore': true,
                },
              ],
            };
          }
          return {
            'page': 1,
            'total_pages': 1,
            'results': [
              {'id': 1, 'title': 'Family Film', 'adult': false, 'softcore': false},
              {'id': 2, 'title': 'Adult Film', 'adult': true, 'softcore': false},
              {'id': 3, 'title': 'Softcore Film', 'adult': false, 'softcore': true},
            ],
          };
        },
      );

      final safeSearch = await geno.searchMulti('film');
      expect(seen.last.queryParameters['include_adult'], 'false');
      expect(seen.last.queryParameters.containsKey('include_softcore'), isFalse);
      expect(safeSearch.map((t) => t.id), [1]);

      final safeDiscover = await geno.titlePage(isTv: false);
      expect(seen.last.queryParameters['include_adult'], 'false');
      expect(seen.last.queryParameters.containsKey('include_softcore'), isFalse);
      expect(safeDiscover.items.map((t) => t.id), [1]);

      hideAdult = false;
      hideSoftcore = false;
      final unlockedSearch = await geno.searchMulti('film');
      expect(seen.last.queryParameters['include_adult'], 'true');
      expect(seen.last.queryParameters['include_softcore'], 'true');
      expect(unlockedSearch.map((t) => t.id), [1, 2, 3]);

      final unlockedDiscover = await geno.titlePage(isTv: false);
      expect(seen.last.queryParameters['include_adult'], 'true');
      expect(seen.last.queryParameters['include_softcore'], 'true');
      expect(unlockedDiscover.items.map((t) => t.id), [1, 2, 3]);
    },
  );

  test(
    'HTTP 400 fallback strips newer optional params on discover and search and filters softcore client-side',
    () async {
      final seen = <Uri>[];
      var hideSoftcore = true;
      final geno = TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('https://meta.example$cataloguePath'),
        hideAdult: () => true,
        hideSoftcore: () => hideSoftcore,
        fetchJson: (uri) async {
          seen.add(uri);
          final q = uri.queryParameters;
          if (q.containsKey('include_softcore') ||
              q.containsKey('content_class') ||
              q.containsKey('released') ||
              q.containsKey('tag')) {
            throw const ContentSourceFailure.unavailable(400);
          }
          if (uri.path == '/api/search') {
            return {
              'media': [
                {
                  'tmdb_id': 10,
                  'media_type': 'movie',
                  'title': 'Clean Hit',
                  'adult': false,
                  'softcore': false,
                },
                {
                  'tmdb_id': 11,
                  'media_type': 'movie',
                  'title': 'Softcore Hit',
                  'adult': false,
                  'softcore': true,
                },
              ],
            };
          }
          return {
            'page': 1,
            'total_pages': 1,
            'results': [
              {'id': 10, 'title': 'Clean Hit', 'adult': false, 'softcore': false},
              {'id': 11, 'title': 'Softcore Hit', 'adult': false, 'softcore': true},
            ],
          };
        },
      );

      final discoverPage = await geno.titlePage(
        isTv: false,
        contentClass: 'short_film',
        isReleased: true,
        tag: 'cyberpunk',
      );
      expect(seen, hasLength(2));
      expect(seen.first.queryParameters['content_class'], 'short_film');
      expect(seen.first.queryParameters['released'], 'true');
      expect(seen.first.queryParameters['tag'], 'cyberpunk');
      expect(seen.last.queryParameters.containsKey('content_class'), isFalse);
      expect(seen.last.queryParameters.containsKey('released'), isFalse);
      expect(seen.last.queryParameters.containsKey('tag'), isFalse);
      expect(discoverPage.items.map((t) => t.id), [10]);

      seen.clear();
      hideSoftcore = false;
      final searchHits = await geno.searchMulti('hit');
      expect(seen, hasLength(2));
      expect(seen.first.queryParameters['include_softcore'], 'true');
      expect(seen.last.queryParameters.containsKey('include_softcore'), isFalse);
      expect(searchHits.map((t) => t.id), [10, 11]);
    },
  );

  test(
    'aggregate /api/title/* 404 sets 10-minute per-route cooldown before probing again',
    () async {
      var now = DateTime.utc(2026, 12, 18, 12);
      final aggregateCalls = <Uri>[];
      final geno = TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('https://meta.example$cataloguePath'),
        clock: () => now,
        fetchJson: (uri) async {
          if (uri.path.startsWith('/api/title/')) {
            aggregateCalls.add(uri);
            throw const ContentSourceFailure.notFound();
          }
          return {'id': 603, 'title': 'The Matrix'};
        },
      );

      await expectLater(
        geno.movieAggregate(603),
        throwsA(
          isA<ContentSourceFailure>().having(
            (e) => e.code,
            'code',
            'provider.not_found',
          ),
        ),
      );
      expect(aggregateCalls, hasLength(1));

      // Within the 10-minute cooldown, reopens short-circuit with 0 network calls.
      now = now.add(const Duration(minutes: 9));
      await expectLater(
        geno.movieAggregate(603),
        throwsA(isA<ContentSourceFailure>()),
      );
      await expectLater(
        geno.tvAggregate(1396),
        throwsA(isA<ContentSourceFailure>()),
      );
      expect(aggregateCalls, hasLength(1));

      // After 10 minutes, the cooldown expires and probes once more.
      now = now.add(const Duration(minutes: 2));
      await expectLater(
        geno.movieAggregate(603),
        throwsA(isA<ContentSourceFailure>()),
      );
      expect(aggregateCalls, hasLength(2));
    },
  );

  test(
    'season falls back to /3 when GenoMeta catalogue omits episode stills and honors cooldown',
    () async {
      var now = DateTime.utc(2026, 12, 26, 12);
      final requested = <String>[];
      final geno = TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('https://meta.genotv.net$cataloguePath'),
        clock: () => now,
        fetchJson: (uri) async {
          requested.add(uri.path);
          if (uri.path == '$cataloguePath/tv/1399/season/1') {
            return {
              'season_number': 1,
              'name': 'Season 1',
              'episodes': [
                {
                  'season_number': 1,
                  'episode_number': 1,
                  'name': 'Winter Is Coming',
                  'runtime': 62,
                },
              ],
            };
          }
          if (uri.path == '/3/tv/1399/season/1') {
            return {
              'season_number': 1,
              'name': 'Season 1',
              'episodes': [
                {
                  'season_number': 1,
                  'episode_number': 1,
                  'name': 'Winter Is Coming',
                  'runtime': 62,
                  'still_path': '/9hGF3WUkBf7cSjMg0cdMDHJkByd.jpg',
                },
              ],
            };
          }
          if (uri.path == '$cataloguePath/tv/9999/season/1' ||
              uri.path == '/3/tv/9999/season/1') {
            return {
              'season_number': 1,
              'name': 'Season 1',
              'episodes': [
                {'season_number': 1, 'episode_number': 1, 'name': 'Pilot'},
              ],
            };
          }
          throw StateError('Unexpected path ${uri.path}');
        },
      );

      final season = await geno.season(1399, 1);
      expect(requested, [
        '$cataloguePath/tv/1399/season/1',
        '/3/tv/1399/season/1',
      ]);
      expect(season.episodes.single.stillPath, '/9hGF3WUkBf7cSjMg0cdMDHJkByd.jpg');

      // Also verify TmdbCatalogue resolves the still onto img.genotv.net w300.
      final catalogue = TmdbCatalogue(client: geno);
      final items = await catalogue.episodes(
        const MediaItem(
          id: 'tmdb:tv:1399',
          title: 'Game of Thrones',
          kind: MediaKind.episode,
          imdbId: 'tt0944947',
          tmdbId: 1399,
          originalLanguage: 'en',
        ),
        1,
      );
      expect(
        items.single.artwork.toString(),
        'https://img.genotv.net/t/p/w300/9hGF3WUkBf7cSjMg0cdMDHJkByd.jpg',
      );

      // When /3/ also lacks stills, the cooldown avoids hammering /3/.
      requested.clear();
      await geno.season(9999, 1);
      expect(requested, [
        '$cataloguePath/tv/9999/season/1',
        '/3/tv/9999/season/1',
      ]);
      requested.clear();
      now = now.add(const Duration(minutes: 5));
      await geno.season(9999, 1);
      expect(requested, isEmpty);
    },
  );
}
