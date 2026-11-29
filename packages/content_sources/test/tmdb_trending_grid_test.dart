import 'dart:convert';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late HttpServer server;
  late Directory temp;
  late TmdbClient client;
  final requests = <Uri>[];
  late Object Function(Uri) respond;
  setUp(() async {
    requests.clear();
    respond = (_) => {
      'results': [
        {
          'id': 1,
          'title': 'First',
          'name': 'First',
          'genre_ids': [28],
          'release_date': '2020-01-01',
          'first_air_date': '2020-01-01',
          'popularity': 1,
        },
        {
          'id': 2,
          'title': 'Second',
          'name': 'Second',
          'genre_ids': [18],
          'release_date': '2010-01-01',
          'first_air_date': '2010-01-01',
          'popularity': 2,
        },
      ],
      'total_pages': 3,
    };
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests.add(request.uri);
      final response = respond(request.uri);
      if (response is int) {
        request.response.statusCode = response;
      } else {
        request.response.write(jsonEncode(response));
      }
      await request.response.close();
    });
    temp = await Directory.systemTemp.createTemp('trending-grid');
    client = TmdbClient(
      http: ProviderHttp(),
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
    );
  });
  tearDown(() async {
    await server.close(force: true);
    await temp.delete(recursive: true);
  });
  for (final tv in [false, true]) {
    test('trending $tv week endpoint, real pages, local filters', () async {
      final page = await client.titlePage(
        isTv: tv,
        trending: true,
        page: 2,
        genreIds: [28],
        yearFrom: 2019,
        sort: 'title',
      );
      expect(page.items.map((t) => t.id), [1]);
      expect(page.nextPage, 3);
      expect(requests.single.path, '/trending/${tv ? 'tv' : 'movie'}/week');
      expect(requests.single.queryParameters['page'], '2');
      expect(requests.single.queryParameters.keys, isNot(contains('sort_by')));
      expect(
        requests.single.queryParameters.keys,
        isNot(contains('with_genres')),
      );
    });
  }
  test(
    'outdated trending and season disk snapshots refresh before display',
    () async {
      final disk = JsonDiskCache(temp, MemoryLogger(), maxBytes: 1 << 20);
      final first = TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('https://example.invalid'),
        disk: disk,
        fetchJson: (uri) async => uri.path.contains('/season/')
            ? {
                'episodes': [
                  {'season_number': 1, 'episode_number': 1, 'name': 'Old'},
                ],
              }
            : {
                'results': [
                  {'id': 1, 'title': 'Old'},
                ],
                'total_pages': 1,
              },
      );
      expect((await first.trending(isTv: false)).single.title, 'Old');
      expect((await first.season(247718, 1)).episodes.single.stillPath, isNull);
      final second = TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('https://example.invalid'),
        disk: disk,
        fetchJson: (uri) async => uri.path.contains('/season/')
            ? {
                'episodes': [
                  {
                    'season_number': 1,
                    'episode_number': 1,
                    'name': 'New',
                    'still_path': '/still.jpg',
                  },
                ],
              }
            : {
                'results': [
                  {'id': 2, 'title': 'New'},
                ],
                'total_pages': 1,
              },
      );
      expect((await second.trending(isTv: false)).single.title, 'New');
      expect(
        (await second.season(247718, 1)).episodes.single.stillPath,
        '/still.jpg',
      );
    },
  );

  test(
    'trending country skips a missing detail and keeps later matches',
    () async {
      respond = (uri) => switch (uri.path) {
        '/movie/1' => HttpStatus.notFound,
        '/movie/2' => {
          'origin_country': ['US'],
        },
        _ => {
          'results': [
            {'id': 1, 'title': 'Removed'},
            {'id': 2, 'title': 'Present'},
          ],
          'total_pages': 1,
        },
      };

      final page = await client.titlePage(
        isTv: false,
        trending: true,
        countryCode: 'US',
      );

      expect(page.items.map((title) => title.id), [2]);
    },
  );

  test('movie trending country resolves missing origin_country', () async {
    respond = (uri) => uri.path == '/movie/1'
        ? {
            'origin_country': ['US'],
          }
        : {
            'results': [
              {'id': 1, 'title': 'First'},
            ],
            'total_pages': 1,
          };
    expect(
      (await client.titlePage(
        isTv: false,
        trending: true,
        countryCode: 'US',
      )).items.single.id,
      1,
    );
    expect(requests.map((r) => r.path), ['/trending/movie/week', '/movie/1']);
  });
  test('person default kind dedupes clicked role credits', () async {
    respond = (_) => {
      'cast': [
        {'id': 1, 'media_type': 'movie'},
        {'id': 1, 'media_type': 'movie'},
        {'id': 2, 'media_type': 'tv'},
        {'id': 3, 'media_type': 'tv'},
      ],
      'crew': [
        {'id': 4, 'media_type': 'movie'},
        {'id': 5, 'media_type': 'movie'},
      ],
    };
    expect(await client.personCreditCounts(7), (movies: 1, tv: 2));
    expect(await client.personCreditCounts(7, crew: true), (movies: 2, tv: 0));
    expect(requests.map((r) => r.path).toSet(), {'/person/7/combined_credits'});
  });

  test(
    'home movies come from released titles only (digital or physical)',
    () async {
      final (titles, total) = await client.releasedMoviesWithTotal(page: 2);
      expect(titles.map((t) => t.id), [1, 2]);
      expect(total, 3);
      final q = requests.single.queryParameters;
      expect(requests.single.path, '/discover/movie');
      expect(q['with_release_type'], '4|5');
      expect(q['release_date.lte'], matches(RegExp(r'^\d{4}-\d{2}-\d{2}$')));
      expect(q['page'], '2');
    },
  );

  test('GenoMeta catalogue omits unsupported discover filters', () async {
    final genoClient = TmdbClient(
      http: ProviderHttp(),
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}/api/catalogue'),
    );
    await genoClient.releasedMoviesWithTotal(page: 1);
    final homeQuery = requests.last.queryParameters;
    expect(requests.last.path, '/api/catalogue/discover/movie');
    expect(homeQuery.keys, isNot(contains('with_release_type')));
    expect(homeQuery.keys, isNot(contains('vote_count.gte')));
    expect(homeQuery.keys, isNot(contains('release_date.lte')));
    expect(
      homeQuery['primary_release_date.lte'],
      matches(RegExp(r'^\d{4}-12-31$')),
    );

    await genoClient.titlePage(
      isTv: true,
      genreIds: [18],
      sort: 'title',
      keywordIds: [99],
      keywordName: 'Greek Mythology',
      page: 2,
    );
    final tvQuery = requests.last.queryParameters;
    expect(requests.last.path, '/api/catalogue/discover/tv');
    expect(tvQuery['keyword_name'], 'greek mythology');
    expect(tvQuery['with_genres'], '18');
    expect(tvQuery['page'], '2');
    expect(tvQuery['sort_by'], 'popularity.desc');
    expect(tvQuery.keys, isNot(contains('with_keywords')));
  });

  test('GenoMeta keyword IDs without their display name fail closed', () async {
    final genoClient = TmdbClient(
      http: ProviderHttp(),
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}/api/catalogue'),
    );
    await expectLater(
      genoClient.titlePage(isTv: false, keywordIds: [2036]),
      throwsArgumentError,
    );
    expect(requests, isEmpty);
  });

  test('GenoMeta keyword names keep separate cached requests', () async {
    final genoClient = TmdbClient(
      http: ProviderHttp(),
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}/api/catalogue'),
    );
    await genoClient.titlePage(isTv: false, keywordName: 'Greek Mythology');
    await genoClient.titlePage(isTv: false, keywordName: 'Roman Mythology');
    expect(requests, hasLength(2));
    expect(requests.map((uri) => uri.queryParameters['keyword_name']), [
      'greek mythology',
      'roman mythology',
    ]);
  });

  test('TMDB still sends keyword IDs', () async {
    await client.titlePage(isTv: false, keywordIds: [2036]);
    expect(requests.single.path, '/discover/movie');
    expect(requests.single.queryParameters['with_keywords'], '2036');
    expect(
      requests.single.queryParameters.keys,
      isNot(contains('keyword_name')),
    );
  });

  test('GenoMeta catalogue excludes unsupported discover genre IDs', () async {
    respond = (uri) {
      if (uri.path.endsWith('/genre/movie/list')) {
        return {
          'genres': [
            {'id': 28, 'name': 'Action'},
            {'id': 10770, 'name': 'TV Movie'},
            {'id': 18, 'name': 'Drama'},
          ],
        };
      }
      if (uri.path.endsWith('/genre/tv/list')) {
        return {
          'genres': [
            {'id': 18, 'name': 'Drama'},
            {'id': 10759, 'name': 'Action & Adventure'},
            {'id': 10762, 'name': 'Kids'},
            {'id': 10763, 'name': 'News'},
            {'id': 10764, 'name': 'Reality'},
            {'id': 10765, 'name': 'Sci-Fi & Fantasy'},
            {'id': 10766, 'name': 'Soap'},
            {'id': 10767, 'name': 'Talk'},
            {'id': 10768, 'name': 'War & Politics'},
          ],
        };
      }
      return {'results': const [], 'total_pages': 1};
    };

    final genoClient = TmdbClient(
      http: ProviderHttp(),
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}/api/catalogue'),
    );
    final genoMovieGenres = await genoClient.genres(isTv: false);
    expect(genoMovieGenres.map((g) => g.id), [28, 18]);
    expect(genoMovieGenres.map((g) => g.id), isNot(contains(10770)));

    final genoTvGenres = await genoClient.genres(isTv: true);
    expect(genoTvGenres.map((g) => g.id), [18, 10765]);
    expect(
      genoTvGenres.map((g) => g.id),
      isNot(
        anyElement(isIn([10759, 10762, 10763, 10764, 10766, 10767, 10768])),
      ),
    );

    final tmdbMovieGenres = await client.genres(isTv: false);
    expect(tmdbMovieGenres.map((g) => g.id), [28, 10770, 18]);
    final tmdbTvGenres = await client.genres(isTv: true);
    expect(tmdbTvGenres.map((g) => g.id), [
      18,
      10759,
      10762,
      10763,
      10764,
      10765,
      10766,
      10767,
      10768,
    ]);
  });
}
