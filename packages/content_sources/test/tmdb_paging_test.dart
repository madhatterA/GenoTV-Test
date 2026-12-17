import 'dart:convert';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late HttpServer server;
  late Directory temp;
  late TmdbClient client;
  late List<Uri> requests;
  late Object Function(Uri) respond;
  Map<String, Object?> title(int id, {bool tv = false}) => {
    'id': id,
    tv ? 'name' : 'title': 'Title $id',
    tv ? 'first_air_date' : 'release_date': '2020-06-01',
    'genre_ids': [28, 18],
    'origin_country': ['US'],
    'popularity': id,
    'vote_average': id,
    'vote_count': 300,
  };
  Map<String, Object?> hit(
    int id, {
    bool tv = false,
    int year = 2020,
    List<String> genres = const ['Action', 'Drama'],
  }) => {
    'tmdb_id': id,
    'media_type': tv ? 'tv' : 'movie',
    'title': 'Title $id',
    'release_year': year,
    'genres': genres,
  };
  const genreOptions = {
    'genres': [
      {'id': 28, 'name': 'Action'},
      {'id': 18, 'name': 'Drama'},
    ],
  };
  setUp(() async {
    requests = [];
    respond = (_) => {
      'results': [title(1)],
      'total_pages': 2,
    };
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) async {
      requests.add(r.uri);
      r.response.write(jsonEncode(respond(r.uri)));
      await r.response.close();
    });
    temp = await Directory.systemTemp.createTemp('tmdb-pages');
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
    for (final sort in ['popularity', 'rating', 'releaseDate', 'title']) {
      test('discover $tv $sort exact mapping', () async {
        final result = await client.titlePage(
          isTv: tv,
          page: 2,
          genreIds: [28, 18],
          countryCode: 'US',
          yearFrom: 2000,
          yearTo: 2020,
          sort: sort,
        );
        expect(requests.single.path, '/discover/${tv ? 'tv' : 'movie'}');
        final date = tv ? 'first_air_date' : 'primary_release_date';
        expect(requests.single.queryParameters, {
          'page': '2',
          'include_adult': 'false',
          'with_genres': '28,18',
          'with_origin_country': 'US',
          '$date.gte': '2000-01-01',
          '$date.lte': '2020-12-31',
          'sort_by': switch (sort) {
            'rating' => 'vote_average.desc',
            'releaseDate' => '$date.desc',
            'title' => tv ? 'name.asc' : 'title.asc',
            _ => 'popularity.desc',
          },
          if (sort == 'rating') 'vote_count.gte': '200',
          'language': 'en-US',
        });
        expect(result.hasMore, isFalse);
      });
    }
  }
  test(
    'strict person rejects generic and mismatched responses before caching',
    () async {
      final source = TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}/api/catalogue'),
      );
      for (final filter in [
        null,
        {'role': 'crew', 'id': 101},
        {'role': 'cast', 'id': 202},
      ]) {
        respond = (_) => {
          'results': [title(4)],
          'person_filter': filter,
        };
        await expectLater(
          source.titlePage(isTv: false, personId: 101),
          throwsA(isA<ContentSourceFailure>()),
        );
      }
      respond = (_) => {
        'results': [title(3)],
        'person_filter': {'role': 'cast', 'id': 101},
      };
      expect(
        (await source.titlePage(isTv: false, personId: 101)).items.single.id,
        3,
      );
      expect(requests, hasLength(4));
    },
  );
  test(
    'strict person requires matching typed TV and combined credits',
    () async {
      final source = TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}/api/catalogue'),
      );
      respond = (_) => {'id': 202, 'cast': [], 'crew': []};
      await expectLater(
        source.titlePage(isTv: true, personId: 101),
        throwsA(isA<ContentSourceFailure>()),
      );
      await expectLater(
        source.personCreditCounts(101),
        throwsA(isA<ContentSourceFailure>()),
      );
      respond = (_) => {
        'id': 101,
        'cast': [
          {...title(1, tv: true), 'media_type': 'tv'},
        ],
        'crew': [],
      };
      expect(await source.personCreditCounts(101), (movies: 0, tv: 1));
      expect(
        (await source.titlePage(isTv: true, personId: 101)).items.single.id,
        1,
      );
    },
  );
  for (final strict in [true, false]) {
    test('person filter survives strict=$strict and pagination', () async {
      final base = 'http://127.0.0.1:${server.port}';
      final prefix = strict ? '/api/catalogue' : '';
      final source = TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('$base$prefix'),
      );
      respond = (uri) => {
        'results': [title(1)],
        'total_pages': 2,
        if (strict)
          'person_filter': {
            'role': uri.queryParameters.containsKey('with_cast')
                ? 'cast'
                : 'crew',
            'id': 101,
          },
      };
      for (final crew in [false, true]) {
        for (final page in [1, 2]) {
          await source.titlePage(
            isTv: false,
            personId: 101,
            crew: crew,
            page: page,
          );
          expect(requests.last.path, '$prefix/discover/movie');
          expect(
            requests.last.queryParameters[crew ? 'with_crew' : 'with_cast'],
            '101',
          );
          expect(
            requests.last.queryParameters.containsKey(
              crew ? 'with_cast' : 'with_crew',
            ),
            isFalse,
          );
          expect(requests.last.queryParameters['page'], '$page');
        }
      }
    });
  }
  test('movie person cast and crew mapping; cap 500', () async {
    respond = (_) => {
      'results': [title(1)],
      'total_pages': 900,
    };
    expect((await client.titlePage(isTv: false, personId: 7)).nextPage, 2);
    expect(requests.last.queryParameters['with_cast'], '7');
    expect(
      (await client.titlePage(
        isTv: false,
        personId: 7,
        crew: true,
        page: 500,
      )).hasMore,
      isFalse,
    );
    expect(requests.last.queryParameters['with_crew'], '7');
  });
  test('TV person cached, deduped, filtered, sorted and local pages', () async {
    respond = (_) => {
      'cast': [
        for (var i = 1; i <= 25; i++) title(i, tv: true),
        title(25, tv: true),
      ],
      'crew': [title(99, tv: true)],
    };
    final first = await client.titlePage(
      isTv: true,
      personId: 7,
      genreIds: [28, 18],
      countryCode: 'US',
      yearFrom: 2020,
      yearTo: 2020,
    );
    expect(first.items, hasLength(20));
    expect(first.items.first.id, 25);
    final last = await client.titlePage(isTv: true, personId: 7, page: 2);
    expect(last.items, hasLength(5));
    expect(last.hasMore, isFalse);
    expect(
      (await client.titlePage(
        isTv: true,
        personId: 7,
        crew: true,
      )).items.single.id,
      99,
    );
    expect(requests, hasLength(1));
    expect(requests.single.path, '/person/7/tv_credits');
  });
  test(
    'search filters one ranked response and pages its matches locally',
    () async {
      respond = (uri) => switch (uri.path) {
        '/genre/movie/list' => genreOptions,
        '/api/search' => {
          'media': [
            hit(1, genres: ['Drama']),
            for (var i = 2; i <= 25; i++) hit(i),
          ],
        },
        _ => throw StateError('Unexpected request ${uri.path}'),
      };
      final first = await client.titlePage(
        isTv: false,
        searchText: 'hello',
        genreIds: [28],
      );
      expect(
        first.items.map((item) => item.id),
        List.generate(20, (i) => i + 2),
      );
      expect(first.nextPage, 2);
      final last = await client.titlePage(
        isTv: false,
        searchText: 'hello',
        genreIds: [28],
        page: first.nextPage!,
      );
      expect(last.items.map((item) => item.id), [22, 23, 24, 25]);
      expect(last.nextPage, isNull);
      expect(
        requests.map((r) => r.path),
        unorderedEquals(['/api/search', '/genre/movie/list']),
      );
      final request = requests.singleWhere((r) => r.path == '/api/search');
      expect(request.queryParameters, {
        'q': 'hello',
        'type': 'movie',
        'mode': 'full',
        'limit': '50',
      });
    },
  );
  test('movie country search loads stored production countries', () async {
    respond = (uri) => uri.path == '/movie/1'
        ? {
            'production_countries': [
              {'iso_3166_1': 'US'},
            ],
          }
        : {
            'media': [hit(1)],
          };
    expect(
      (await client.titlePage(
        isTv: false,
        searchText: 'hello',
        countryCode: 'US',
      )).items.single.id,
      1,
    );
    expect(requests.map((r) => r.path), ['/api/search', '/movie/1']);
  });
  test(
    'plain search never fetches movie details; empty end is final',
    () async {
      respond = (uri) => {
        'media': [if (uri.queryParameters['q'] == 'hello') hit(1)],
      };
      expect(
        (await client.titlePage(isTv: false, searchText: 'hello')).items,
        hasLength(1),
      );
      expect(requests, hasLength(1));
      expect(
        (await client.titlePage(isTv: false, searchText: 'nothing')).hasMore,
        isFalse,
      );
      expect(requests.map((r) => r.path), ['/api/search', '/api/search']);
    },
  );
  test('TV person local sort and filters', () async {
    respond = (_) => {
      'cast': [
        {...title(1, tv: true), 'name': 'Z'},
        {...title(2, tv: true), 'name': 'A', 'first_air_date': '2021-01-01'},
        {...title(3, tv: true), 'vote_count': 199},
      ],
    };
    expect(
      (await client.titlePage(
        isTv: true,
        personId: 1,
        sort: 'title',
      )).items.first.id,
      2,
    );
    expect(
      (await client.titlePage(
        isTv: true,
        personId: 1,
        sort: 'releaseDate',
      )).items.first.id,
      2,
    );
    expect(
      (await client.titlePage(
        isTv: true,
        personId: 1,
        sort: 'rating',
      )).items.map((t) => t.id),
      [3, 2, 1],
    );
    expect(
      (await client.titlePage(
        isTv: true,
        personId: 1,
        yearTo: 2020,
        countryCode: 'GB',
      )).items,
      isEmpty,
    );
    expect(
      (await client.titlePage(
        isTv: true,
        personId: 1,
        yearFrom: 2021,
      )).items.single.id,
      2,
    );
  });
  test('TV search combines genre, year and stored origin country', () async {
    respond = (uri) => switch (uri.path) {
      '/genre/tv/list' => genreOptions,
      '/api/search' => {
        'media': [
          hit(1, tv: true),
          hit(2, tv: true),
          hit(3, tv: true),
          hit(4, tv: true, year: 2010),
          hit(5, tv: true, genres: ['Action']),
        ],
      },
      '/tv/1' || '/tv/2' => {
        'origin_country': ['US'],
      },
      '/tv/3' => {
        'origin_country': ['GB'],
      },
      _ => throw StateError('Unexpected request ${uri.path}'),
    };
    expect(
      (await client.titlePage(
        isTv: true,
        searchText: 'tv',
        countryCode: 'US',
        yearFrom: 2019,
        yearTo: 2020,
        genreIds: [28, 18],
        sort: 'rating',
      )).items.map((t) => t.id),
      [1, 2],
    );
    expect(
      requests.map((r) => r.path),
      unorderedEquals([
        '/api/search',
        '/genre/tv/list',
        '/tv/1',
        '/tv/2',
        '/tv/3',
      ]),
    );
    expect(
      requests
          .singleWhere((r) => r.path == '/api/search')
          .queryParameters['type'],
      'tv',
    );
  });
  test(
    'movie detail failure surfaces instead of dropping country matches',
    () async {
      respond = (uri) => uri.path == '/movie/1'
          ? 'invalid details'
          : {
              'media': [hit(1)],
            };
      await expectLater(
        client.titlePage(isTv: false, searchText: 'hello', countryCode: 'US'),
        throwsA(isA<ContentSourceFailure>()),
      );
    },
  );
  test('empty search has no continuation and sends no upstream page', () async {
    respond = (_) => {'media': []};
    expect(
      (await client.titlePage(
        isTv: true,
        searchText: 'none',
        page: 500,
      )).hasMore,
      isFalse,
    );
    expect(requests.single.path, '/api/search');
    expect(requests.single.queryParameters.containsKey('page'), isFalse);
  });
  test('invalid page/sort/mixed base never sends a request', () async {
    await expectLater(
      client.titlePage(isTv: false, page: 501),
      throwsArgumentError,
    );
    await expectLater(
      client.titlePage(isTv: false, page: 0),
      throwsArgumentError,
    );
    await expectLater(
      client.titlePage(isTv: false, sort: 'bad'),
      throwsArgumentError,
    );
    await expectLater(
      client.titlePage(isTv: false, personId: 1, searchText: 'bad'),
      throwsArgumentError,
    );
    expect(requests, isEmpty);
  });
  test('options cache genres per kind and countries', () async {
    respond = (uri) => uri.path == '/configuration/countries'
        ? {}
        : {
            'genres': [
              {'id': 28, 'name': 'Action'},
            ],
          };
    expect((await client.genres(isTv: false)).single.id, 28);
    await client.genres(isTv: false);
    await client.genres(isTv: true);
    expect(requests, hasLength(2));
    final countries = await client.countries();
    expect(countries, hasLength(36));
    expect(countries.map((c) => c.code).toSet(), {
      'US',
      'GB',
      'FR',
      'DE',
      'IT',
      'ES',
      'JP',
      'KR',
      'CN',
      'HK',
      'TW',
      'IN',
      'IR',
      'TR',
      'RU',
      'CA',
      'AU',
      'MX',
      'BR',
      'AR',
      'SE',
      'DK',
      'NO',
      'FI',
      'NL',
      'BE',
      'IE',
      'PL',
      'CH',
      'AT',
      'NZ',
      'TH',
      'EG',
      'NG',
      'ZA',
      'IL',
    });
    final names = countries.map((c) => c.name).toList();
    expect(names, [...names]..sort());
    expect(() => countries.add(countries.first), throwsUnsupportedError);
    await client.countries();
    expect(requests, hasLength(2));
  });

  test('all 36 countries route correctly for GenoMeta trending/discover and direct TMDB discover', () async {
    final countries = await client.countries();
    expect(countries, hasLength(36));

    final geno = TmdbClient(
      http: ProviderHttp(),
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}/api/catalogue'),
    );

    for (final country in countries) {
      final code = country.code;

      // 1. GenoMeta movie trending + country -> /api/catalogue/discover/movie
      requests.clear();
      await geno.titlePage(isTv: false, trending: true, countryCode: code);
      expect(requests.single.path, '/api/catalogue/discover/movie');
      expect(requests.single.queryParameters['with_production_country'], code);
      expect(
        requests.single.queryParameters.containsKey('with_origin_country'),
        isFalse,
      );

      // 2. GenoMeta TV trending + country -> /api/catalogue/discover/tv
      requests.clear();
      await geno.titlePage(isTv: true, trending: true, countryCode: code);
      expect(requests.single.path, '/api/catalogue/discover/tv');
      expect(requests.single.queryParameters['with_origin_country'], code);
      expect(
        requests.single.queryParameters.containsKey('with_production_country'),
        isFalse,
      );

      // 3. GenoMeta movie & TV discover + country (page 2 bypasses page-1 cache)
      requests.clear();
      await geno.titlePage(isTv: false, page: 2, countryCode: code);
      expect(requests.single.path, '/api/catalogue/discover/movie');
      expect(requests.single.queryParameters['with_production_country'], code);

      requests.clear();
      await geno.titlePage(isTv: true, page: 2, countryCode: code);
      expect(requests.single.path, '/api/catalogue/discover/tv');
      expect(requests.single.queryParameters['with_origin_country'], code);

      // 4. Direct TMDB movie & TV discover + country both use with_origin_country
      requests.clear();
      await client.titlePage(isTv: false, countryCode: code);
      expect(requests.single.path, '/discover/movie');
      expect(requests.single.queryParameters['with_origin_country'], code);
      expect(
        requests.single.queryParameters.containsKey('with_production_country'),
        isFalse,
      );

      requests.clear();
      await client.titlePage(isTv: true, countryCode: code);
      expect(requests.single.path, '/discover/tv');
      expect(requests.single.queryParameters['with_origin_country'], code);
      expect(
        requests.single.queryParameters.containsKey('with_production_country'),
        isFalse,
      );
    }
  });
}
