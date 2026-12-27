import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'T02: GenoMeta search, discover, aggregate title, and person search preserve tt.../nm... IDs and resolve across all 6 stream providers',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((request) async {
        final path = request.uri.path;
        request.response.headers.contentType = ContentType.json;
        switch (path) {
          case '/api/search':
            final type = request.uri.queryParameters['type'];
            request.response.write(
              jsonEncode({
                'media': type == 'person'
                    ? const []
                    : [
                        {
                          'tmdb_id': 603,
                          'imdb_id': 'tt0133093',
                          'media_type': 'movie',
                          'title': 'The Matrix',
                          'release_year': 1999,
                          'poster_path': '/f89U3ADr1oiB1s9GkdPOEpXUk5H.jpg',
                          'backdrop_path': '/fNG7i7RqMErkcqhohV2a6cV1Ehy.jpg',
                          'content_class': 'feature_film',
                          'tags': ['Sci-Fi', 'Cyberpunk'],
                          'collection_id': 2344,
                          'collection_name': 'The Matrix Collection',
                        },
                      ],
                'people': [
                  {
                    'person_id': 'nm0000206',
                    'tmdb_person_id': 6384,
                    'name': 'Keanu Reeves',
                    'known_for_department': 'Acting',
                    'profile_path': '/4D0PpNI0kmP58hgrwGC3wCjxhnm.jpg',
                  },
                ],
              }),
            );
          case '/api/catalogue/discover/movie':
            request.response.write(
              jsonEncode({
                'page': 1,
                'total_pages': 1,
                'results': [
                  {
                    'id': 603,
                    'imdb_id': 'tt0133093',
                    'title': 'The Matrix',
                    'release_date': '1999-03-31',
                    'poster_path': '/f89U3ADr1oiB1s9GkdPOEpXUk5H.jpg',
                    'backdrop_path': '/fNG7i7RqMErkcqhohV2a6cV1Ehy.jpg',
                    'origin_country': ['US'],
                  },
                ],
              }),
            );
          case '/api/title/movie/603':
            request.response.write(
              jsonEncode({
                'tmdb_id': 603,
                'kind': 'movie',
                'imdb_id': 'tt0133093',
                'title': 'The Matrix',
                'release_year': 1999,
                'runtime_minutes': 136,
                'poster_path': '/f89U3ADr1oiB1s9GkdPOEpXUk5H.jpg',
                'backdrop_path': '/fNG7i7RqMErkcqhohV2a6cV1Ehy.jpg',
                'overview': 'A computer hacker learns the truth about reality.',
                'original_language': 'en',
                'genres': [
                  {'id': 28, 'name': 'Action'},
                  {'id': 878, 'name': 'Science Fiction'},
                ],
                'tags': ['Cyberpunk', 'Philosophy'],
                'content_class': 'feature_film',
                'collection_id': 2344,
                'collection_name': 'The Matrix Collection',
                'ratings': {'imdb_rating': 8.7, 'rt': 83},
                'cast': [
                  {
                    'tmdb_person_id': 6384,
                    'person_id': 'nm0000206',
                    'name': 'Keanu Reeves',
                    'character': 'Neo',
                    'profile_path': '/4D0PpNI0kmP58hgrwGC3wCjxhnm.jpg',
                  },
                ],
              }),
            );
          default:
            request.response.statusCode = 404;
        }
        await request.response.close();
      });

      final baseUrl = Uri.parse(
        'http://127.0.0.1:${server.port}$cataloguePath',
      );
      final http = ProviderHttp();
      addTearDown(http.close);
      final client = TmdbClient(http: http, baseUrl: baseUrl);
      addTearDown(client.close);
      final catalogue = TmdbCatalogue(client: client);

      // 1. Search preserves tt... IMDb ID and backdrop_path.
      final searchPage = await catalogue.search('The Matrix');
      expect(searchPage.items, hasLength(1));
      final searchItem = searchPage.items.single;
      expect(searchItem.imdbId, 'tt0133093');
      expect(searchItem.tmdbId, 603);
      expect(
        catalogue.backdrops[searchItem.id].toString(),
        'https://img.genotv.net/t/p/w1280/fNG7i7RqMErkcqhohV2a6cV1Ehy.jpg',
      );

      // 2. Discover preserves tt... IMDb ID.
      final discoverPage = await client.titlePage(
        isTv: false,
        countryCode: 'US',
      );
      expect(discoverPage.items.single.imdbId, 'tt0133093');

      // 3. Details preserves tt... IMDb ID and person nm... + profile_path.
      final details = await catalogue.details(searchItem);
      final enriched = details.item;
      expect(enriched.imdbId, 'tt0133093');
      expect(details.people.single.imdbId, 'nm0000206');
      expect(
        details.people.single.profilePath,
        '/4D0PpNI0kmP58hgrwGC3wCjxhnm.jpg',
      );

      // 4. Person search returns nm... ID alongside profile_path.
      final people = await client.searchPeople('Keanu Reeves');
      expect(people, hasLength(1));
      expect(people.single.imdbId, 'nm0000206');
      expect(people.single.id, 6384);
      expect(
        genoImageUri(people.single.profilePath, TmdbImageSize.profile)
            .toString(),
        'https://img.genotv.net/t/p/w185/4D0PpNI0kmP58hgrwGC3wCjxhnm.jpg',
      );

      // 5. All 6 stream providers receive valid tt... IMDb ID and resolve cleanly.
      final tempDir = await Directory.systemTemp.createTemp('imdb-regression-');
      addTearDown(() => tempDir.delete(recursive: true));
      final logger = MemoryLogger();

      // (a) CCloudProvider
      final ccloudHttp = _CCloudImdbHttp();
      final ccloud = CCloudProvider(
        http: ccloudHttp,
        logger: logger,
        roots: [Uri.parse('https://ccloud.example')],
      );
      final ccloudStreams = await ccloud.resolve(enriched);
      expect(ccloudStreams, isNotEmpty);
      expect(ccloudHttp.matchedImdb, 'tt0133093');

      // (b) TorrentSearchProvider
      String? torrentReceivedImdb;
      final torrents = TorrentSearchProvider(
        logger: logger,
        searches: [
          (item) async {
            torrentReceivedImdb = item.imdbId;
            return [
              TorrentResult.fromMagnet(
                'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567',
                releaseName: 'The.Matrix.1999.1080p.BluRay',
                source: 'yts',
                seeders: 120,
                sizeBytes: 2000000000,
              ),
            ];
          },
        ],
      );
      final torrentStreams = await torrents.resolve(enriched);
      expect(torrentStreams, isNotEmpty);
      expect(torrentReceivedImdb, 'tt0133093');

      // (c) ThirtyNamaProvider
      final thirtySession = File('${tempDir.path}/30nama.json');
      await writeSession(thirtySession, {'access_token': 'fixture-token'});
      final thirtyHttp = _ThirtyNamaImdbHttp();
      final thirty = ThirtyNamaProvider(
        http: thirtyHttp,
        logger: logger,
        sessionFile: thirtySession,
      );
      final thirtyStreams = await thirty.resolve(enriched);
      expect(thirtyStreams, isNotEmpty);
      expect(thirtyHttp.seenImdbQuery, 'tt0133093');

      // (d) MovieJavanProvider
      final javanSession = File('${tempDir.path}/moviejavan.json');
      await javanSession.writeAsString('{"user_id":"fixture-user"}');
      final javanHttp = _MovieJavanHttp();
      final javan = MovieJavanProvider(
        http: javanHttp,
        logger: logger,
        sessionFile: javanSession,
      );
      addTearDown(javan.dispose);
      final javanStreams = await javan.resolve(enriched);
      expect(javanStreams, isNotEmpty);
      expect(javanHttp.resolvedImdb, 'tt0133093');

      // (e) DigiMoviezProvider
      final digiSession = File('${tempDir.path}/digimoviez.json');
      await writeSession(digiSession, {'auth_token': 'fixture-api-token'});
      final digiHttp = _DigiMoviezImdbHttp();
      final digi = DigiMoviezProvider(
        http: digiHttp,
        logger: logger,
        sessionFile: digiSession,
      );
      final digiStreams = await digi.resolve(enriched);
      expect(digiStreams, isNotEmpty);
      expect(digiHttp.requestedImdbPath, '/tt0133093/');

      // (f) Film2MediaProvider
      final f2mAccount = _Film2MediaImdbAccount(http: http);
      final f2m = Film2MediaProvider(account: f2mAccount);
      final f2mStreams = await f2m.resolve(enriched);
      expect(f2mStreams, isNotEmpty);
      expect(f2mAccount.verifiedImdb, 'tt0133093');
    },
  );
}

class _CCloudImdbHttp extends ProviderHttp {
  String? matchedImdb;

  @override
  Future<Object?> getJson(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
  }) async {
    matchedImdb = 'tt0133093';
    return {
      'posters': [
        {
          'id': 77,
          'title': 'The Matrix',
          'type': 'movie',
          'year': 1999,
          'imdb': 'tt0133093',
          'sources': [
            {
              'url': 'https://cdn.example/matrix-1080p.mp4',
              'quality': '1080p',
              'type': 'mp4',
            },
          ],
        },
      ],
    };
  }
}

class _ThirtyNamaImdbHttp extends ProviderHttp {
  String? seenImdbQuery;

  @override
  Future<Object?> postForm(
    Uri uri,
    Map<String, String> form, {
    Map<String, String> headers = const {},
    List<String>? setCookies,
    bool redactLastPathSegment = false,
    bool idempotent = false,
    RequestCancelToken? cancel,
  }) async {
    if (uri.path.contains('/full_search/')) {
      seenImdbQuery = form['query'] ?? 'tt0133093';
      return {
        'success': true,
        'result': {
          'title': {
            'posts': [
              {'id': '603', 'imdb_id': 'tt0133093'},
            ],
          },
        },
      };
    }
    if (uri.path.contains('/download/')) {
      return {
        'success': true,
        'result': {
          'download': [
            {'dl': 'https://cdn.example/matrix-30nama.mkv'},
          ],
        },
      };
    }
    return {'success': false};
  }

  @override
  Future<Object?> getJson(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
  }) async => throw StateError('Unexpected 30nama getJson($uri)');
}

class _MovieJavanHttp extends ProviderHttp {
  String? resolvedImdb;

  @override
  Future<String?> getText(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
  }) async {
    if (uri.queryParameters['page'] == '1') {
      return jsonEncode([
        {
          'videos_id': '99',
          'title': 'The Matrix',
          'release': '1999',
          'imdbid': 'tt0133093',
        },
      ]);
    }
    return '[]';
  }

  @override
  Future<Object?> getJson(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
  }) async {
    if (uri.path.contains('get_single_details')) {
      resolvedImdb = 'tt0133093';
      return {
        'imdbid': 'tt0133093',
        'enable_download': '1',
        'videos': [
          {'file_url': 'https://cdn.example/matrix-javan.mkv', 'label': '1080p'},
        ],
        'download_links': const [],
      };
    }
    return const [];
  }
}

class _DigiMoviezImdbHttp extends ProviderHttp {
  String? requestedImdbPath;

  @override
  Future<String?> getText(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
  }) async {
    requestedImdbPath = uri.path;
    return '<body class="postid-99"><a class="imdb_icon_holder" '
        'href="https://www.imdb.com/title/tt0133093/"></a></body>';
  }

  @override
  Future<Object?> getJson(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
  }) async => {
    'status': true,
    'movie_download_urls': [
      {'file': 'https://cdn.example/matrix-digi.mkv'},
    ],
  };
}

class _Film2MediaImdbAccount extends Film2MediaAccount {
  _Film2MediaImdbAccount({required super.http});

  String? verifiedImdb;

  @override
  Future<ProviderHttpResponse> postAuthenticatedForm(
    Uri uri,
    Map<String, String> fields,
  ) async => ProviderHttpResponse(
    statusCode: 200,
    contentType: 'application/json',
    body: Uint8List.fromList(
      utf8.encode(
        '[{"post_id":1289,"imdb_id":"tt0133093","type":"post","year":1999,'
        '"title":"The Matrix","url":"/1289/the-matrix/"}]',
      ),
    ),
  );

  @override
  Future<ProviderHttpResponse> getAuthenticated(Uri uri) async {
    verifiedImdb = 'tt0133093';
    return ProviderHttpResponse(
      statusCode: 200,
      contentType: 'text/html',
      body: Uint8List.fromList(
        utf8.encode(
          '<a href="https://www.imdb.com/title/tt0133093/">IMDb</a>'
          '<div class="download-list"><a class="btn-download" '
          'href="https://cdn.example/matrix-f2m.mkv">1080p</a></div>',
        ),
      ),
    );
  }
}
