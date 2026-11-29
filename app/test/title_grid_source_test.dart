import 'dart:convert';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'package:video_player/title_grid_source.dart';

void main() {
  late HttpServer server;
  late Directory directory;
  late TmdbCatalogue catalogue;
  final requests = <Uri>[];

  setUp(() async {
    requests.clear();
    directory = await Directory.systemTemp.createTemp('title-grid-source-');
    addTearDown(() => directory.delete(recursive: true));
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final token = File('${directory.path}/token')
      ..writeAsStringSync('test-key');
    catalogue = TmdbCatalogue(
      client: TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      ),
    );
    addTearDown(catalogue.dispose);
    server.listen((request) async {
      requests.add(request.uri);
      final tv = request.uri.path.contains('tv');
      final item = <String, Object>{
        'id': 42,
        tv ? 'name' : 'title': 'A title',
        tv ? 'first_air_date' : 'release_date': '2020-06-01',
        'poster_path': '/poster.jpg',
        'backdrop_path': '/backdrop.jpg',
        'genre_ids': [18, 28],
        'origin_country': ['GB'],
        'popularity': 12.5,
        'vote_average': 8.5,
        'vote_count': 400,
      };
      request.response.write(
        jsonEncode(
          request.uri.path.contains('/person/')
              ? {
                  'cast': [],
                  'crew': [item],
                }
              : {
                  'page': 1,
                  'total_pages': 2,
                  'results': [item],
                },
        ),
      );
      await request.response.close();
    });
  });

  test('a failing page logs one WARN and rethrows', () async {
    final log = MemoryLogger();
    final dead = TmdbCatalogue(
      client: TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('http://127.0.0.1:1'),
      ),
    );
    addTearDown(dead.dispose);
    await expectLater(
      loadTmdbTitlePage(
        dead,
        TitleQuery(kind: TitleKind.movie),
        3,
        logger: log,
      ),
      throwsA(anything),
    );
    final warns = log.records.where((r) => r.level == LogLevel.warn);
    expect(warns, hasLength(1));
    expect(warns.single.message, 'title page failed: discover movie page 3');
  });

  test('UI query maps to discover and preserves title metadata', () async {
    final query = TitleQuery(
      kind: TitleKind.movie,
      genreIds: [18, 28],
      countryCode: 'GB',
      yearFrom: 2010,
      yearTo: 2022,
      sort: TitleSort.rating,
    );
    final result = await loadTmdbTitlePage(catalogue, query, 1);
    expect(requests.single.path, '/discover/movie');
    expect(
      requests.single.queryParameters,
      containsPair('with_genres', '18,28'),
    );
    expect(
      requests.single.queryParameters,
      containsPair('with_production_country', 'GB'),
    );
    expect(
      requests.single.queryParameters,
      containsPair('primary_release_date.gte', '2010-01-01'),
    );
    expect(
      requests.single.queryParameters,
      containsPair('primary_release_date.lte', '2022-12-31'),
    );
    expect(
      requests.single.queryParameters,
      containsPair('sort_by', 'vote_average.desc'),
    );
    expect(result.nextPage, 2);
    expect(result.items.single.id, 'tmdb:movie:42');
    expect(result.items.single.year, 2020);
    expect(
      result.items.single.artwork.toString(),
      contains('/w342/poster.jpg'),
    );
    final metadata = result.metadata['tmdb:movie:42']!;
    expect(metadata.popularity, 12.5);
    expect(metadata.rating, 8.5);
    expect(metadata.genreIds, [18, 28]);
    expect(metadata.countryCodes, ['GB']);
    expect(
      catalogue.backdrops['tmdb:movie:42'].toString(),
      contains('/w1280/backdrop.jpg'),
    );
  });

  test('TV person crew uses ruled credits path and local paging', () async {
    final result = await loadTmdbTitlePage(
      catalogue,
      TitleQuery(
        kind: TitleKind.tv,
        base: TitleBase.person,
        personId: 9,
        personRole: TitlePersonRole.crew,
        sort: TitleSort.title,
      ),
      1,
    );
    expect(requests.single.path, '/person/9/tv_credits');
    expect(result.items.single.id, 'tmdb:tv:42');
    expect(result.nextPage, isNull);
  });

  test('search base sends text to the typed search endpoint', () async {
    await loadTmdbTitlePage(
      catalogue,
      TitleQuery(
        kind: TitleKind.tv,
        base: TitleBase.search,
        searchText: 'A title',
        sort: TitleSort.releaseDate,
      ),
      1,
    );
    expect(requests.single.path, '/api/search');
    // P9: search text goes out lower-case.
    expect(requests.single.queryParameters, containsPair('q', 'a title'));
    expect(requests.single.queryParameters, containsPair('type', 'tv'));
    expect(requests.single.queryParameters.containsKey('sort_by'), isFalse);
  });

  test('detail keyword link reaches the GenoMeta name filter', () async {
    final genoCatalogue = TmdbCatalogue(
      client: TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}/api/catalogue'),
      ),
    );
    addTearDown(genoCatalogue.dispose);
    final query = titleQueryForDetailLink(
      kind: TitleKind.tv,
      link: const DetailLink('Greek Mythology', '2036', 'with_keywords'),
    );
    expect(query.keywordIds, [2036]);
    expect(query.keywordName, 'greek mythology');
    expect(query, isNot(query.copyWith(keywordName: 'Roman Mythology')));
    expect(query.copyWith().keywordName, 'greek mythology');
    expect(query.copyWith(clearKeywordName: true).keywordName, isNull);
    expect(
      () => TitleQuery(kind: TitleKind.movie, keywordName: '   '),
      throwsArgumentError,
    );

    await loadTmdbTitlePage(genoCatalogue, query, 2);

    expect(requests.single.path, '/api/catalogue/discover/tv');
    expect(requests.single.queryParameters['keyword_name'], 'greek mythology');
    expect(requests.single.queryParameters['page'], '2');
    expect(
      requests.single.queryParameters.keys,
      isNot(contains('with_keywords')),
    );
  });

  group('loadTmdbTitles with non-TMDB ids', () {
    const ids = ['tmdb:movie:155', 'other:movie:35805', 'alt:movie:9'];

    test('tmdb and non-tmdb ids all load, in order', () async {
      final fake = _FakeCatalogue();
      final titles = await loadTmdbTitles(
        fake,
        ids,
        cataloguePrefixes: const ['other:', 'alt:'],
      );
      expect(titles.map((t) => t.id), ids);
      expect(fake.asked, ids);
    });

    StoredTitle stored(String id, {DateTime? at}) => (
      item: MediaItem(
        id: id,
        title: 'Snap $id',
        kind: MediaKind.movie,
        artwork: Uri.parse('https://img/p.jpg'),
      ),
      backdrop: Uri.parse('https://image.tmdb.org/t/p/w1280/b.jpg'),
      savedAt: at ?? DateTime.now(),
    );

    test(
      '30 stored titles: no network call, snapshot data, wide backdrop',
      () async {
        final fake = _FakeCatalogue();
        final stored30 = [for (var i = 0; i < 30; i++) 'tmdb:movie:$i'];
        final titles = await loadTmdbTitles(
          fake,
          stored30,
          snapshotOf: (id) async => stored(id),
          remember: (item, {poster, backdrop}) {},
        );
        expect(titles, hasLength(30));
        expect(titles.first.title, 'Snap tmdb:movie:0');
        expect(fake.asked, isEmpty);
        final wide = await loadTmdbTitles(
          fake,
          ['tmdb:movie:1'],
          wide: true,
          snapshotOf: (id) async => stored(id),
        );
        expect(wide.single.artwork.toString(), contains('/w780/b.jpg'));
        expect(fake.asked, isEmpty);
      },
    );

    test('a title with no snapshot costs one call and is remembered', () async {
      final fake = _FakeCatalogue();
      final remembered = <String>[];
      final titles = await loadTmdbTitles(
        fake,
        ['tmdb:movie:7', 'other:movie:35805'],
        snapshotOf: (id) async => id.startsWith('other') ? stored(id) : null,
        remember: (item, {poster, backdrop}) => remembered.add(item.id),
        cataloguePrefixes: const ['other:', 'alt:'],
      );
      expect(titles, hasLength(2));
      expect(fake.asked, ['tmdb:movie:7']);
      expect(remembered, ['tmdb:movie:7']);
    });

    test('an old snapshot is refreshed in the background once a day', () async {
      final fake = _FakeCatalogue();
      final remembered = <String>[];
      Future<StoredTitle?> old(String id) async =>
          stored(id, at: DateTime.now().subtract(const Duration(days: 2)));
      for (var i = 0; i < 2; i++) {
        final titles = await loadTmdbTitles(
          fake,
          ['tmdb:movie:900'],
          snapshotOf: old,
          remember: (item, {poster, backdrop}) => remembered.add(item.id),
        );
        expect(titles.single.title, 'Snap tmdb:movie:900'); // shown from disk
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(fake.asked, ['tmdb:movie:900']); // one refresh, not two
      expect(remembered, ['tmdb:movie:900']);
    });

    test('a link id is skipped with one DEBUG line across two calls', () async {
      final log = MemoryLogger();
      final fake = _FakeCatalogue();
      for (var i = 0; i < 2; i++) {
        final titles = await loadTmdbTitles(fake, [
          'link:https://x/y.mp4',
        ], logger: log);
        expect(titles, isEmpty);
      }
      expect(fake.asked, isEmpty);
      expect(log.records, hasLength(1));
      expect(log.records.single.level, LogLevel.debug);
    });
  });
}

class _FakeCatalogue extends TmdbCatalogue {
  _FakeCatalogue()
    : super(
        client: TmdbClient(
          http: ProviderHttp(),
          baseUrl: Uri.parse('http://127.0.0.1:1'),
        ),
      );

  final asked = <String>[];

  @override
  Future<TmdbDetails> details(MediaItem item) async {
    asked.add(item.id);
    return TmdbDetails(item: item);
  }
}
