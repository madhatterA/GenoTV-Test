import 'dart:io';
import 'dart:convert';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart'
    show BoundedRetryPolicy, ResilientHttpScheduler, cataloguePath;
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
}
