import 'dart:convert';
import 'dart:typed_data';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final origin = Uri.parse('https://sabznama.top');

  test('parses v27_qs JSON, normalizes Persian year, and discards people', () {
    final json = jsonEncode({
      'items': [
        {
          't': 'How I Met Your Mother',
          'r': 'tt0460649',
          'y': '۲۰۰۵',
          'k': 'سریال',
          's': '۸٫۳',
          'p': 'https://sabznama.top/wp-content/uploads/a.jpg',
          'u': 'https://sabznama.top/series/tt0460649/',
          'f': 'چگونه با مادرتان آشنا شدم',
        },
        {
          't': 'The Matrix',
          'r': 'tt0133093',
          'y': '۱۹۹۹',
          'k': 'فیلم',
          's': '۸٫۷',
          'u': 'https://sabznama.top/tt0133093/',
          'f': 'ماتریکس',
        },
        {
          't': 'Untrusted',
          'r': 'tt9999999',
          'y': '2025',
          'k': 'فیلم',
          'u': 'https://evil.example/tt9999999/',
        },
      ],
      'people': [
        {'id': 1, 'en': 'Keanu Reeves', 'u': 'https://sabznama.top/person/x/'},
      ],
      'suggest': ['matrix'],
      'trend': ['Dune'],
    });

    final items = ValaMovieProvider.parseSearchResults(json, origin);
    expect(items, hasLength(2));
    expect(items[0].id, 'valamovie:series:tt0460649');
    expect(items[0].kind, MediaKind.episode);
    expect(items[0].imdbId, 'tt0460649');
    expect(items[0].year, 2005);
    expect(items[1].id, 'valamovie:movie:tt0133093');
    expect(items[1].kind, MediaKind.movie);
    expect(items[1].year, 1999);
  });

  test('parses separate movie v83 edition panels and exact data-bytes', () {
    const html = '''
      <a href="https://www.imdb.com/title/tt32359586/">IMDb</a>
      <section id="movie-files-dubbed" class="v83-panel">
        <div class="v83-qualitygroup" data-res="1080">
          <div class="v83-row" data-bytes="2843880560">
            <div class="v83-format"><b>BluRay</b></div>
            <span class="v83-encoder"><bdi>ValaMovie</bdi></span>
            <a class="v83-dl" href="https://dl1.media.example/Movie.1080p.Farsi.Dubbed.mkv?userid=1">DL</a>
          </div>
        </div>
      </section>
      <section id="movie-files-hardsub" class="v83-panel">
        <div class="v83-qualitygroup" data-res="1080">
          <div class="v83-row" data-bytes="2939755117">
            <div class="v83-format"><b>WEB-DL</b></div>
            <a class="v83-dl" href="https://dl2.media.example/Movie.1080p.WEB-DL.HardSub.mp4?userid=1">DL</a>
          </div>
        </div>
      </section>
      <section id="movie-files-softsub" class="v83-panel">
        <div class="v83-qualitygroup" data-res="720">
          <div class="v83-row" data-bytes="1500000000">
            <div class="v83-format"><b>WEB-DL</b></div>
            <a class="v83-dl" href="https://dl3.media.example/Movie.720p.WEB-DL.SoftSub.mkv?userid=1">DL</a>
          </div>
        </div>
      </section>
      <section id="movie-files-original" class="v83-panel">
        <div class="v83-qualitygroup" data-res="2160">
          <div class="v83-row" data-bytes="5000000000">
            <div class="v83-format"><b>BluRay</b></div>
            <a class="v83-dl" href="https://dl4.media.example/Movie.2160p.HDR.x265.mkv?userid=1">DL</a>
          </div>
        </div>
      </section>
      <section id="movie-files-dub_audio" class="v83-panel">
        <div class="v83-row" data-bytes="100000">
          <a class="v83-dl" href="https://dl5.media.example/Audio.zip?userid=1">ZIP</a>
        </div>
        <div class="v83-row" data-bytes="200000">
          <a class="v83-dl" href="https://dl5.media.example/Audio.mka?userid=1">MKA</a>
        </div>
      </section>
    ''';

    final specs = ValaMovieProvider.parseMovieDownloads(
      html,
      origin: origin,
      id: 'valamovie:movie:tt32359586',
    );
    expect(specs, hasLength(5));
    expect(specs[0].quality, '1080p');
    expect(specs[0].expectedBytes, 2843880560);
    expect(specs[0].label, contains('Dubbed'));
    expect(specs[0].cacheKey, isNot(contains('userid')));
    expect(specs[1].label, contains('HardSub'));
    expect(specs[1].expectedBytes, 2939755117);
    expect(specs[2].quality, '720p');
    expect(specs[2].label, contains('SoftSub'));
    expect(specs[3].quality, '2160p');
    expect(specs[3].label, allOf(contains('HDR'), contains('H.265'), contains('Original')));
    expect(specs[4].quality, isNull);
    expect(specs[4].label, 'Dub Audio');
    expect(specs[4].fileHint, 'Audio.mka');
  });

  test('resolves movie directly by IMDb ID and falls back to watch signed URLs on 403', () async {
    final http = ProviderHttp();
    addTearDown(http.close);
    final account = _FakeValaAccount(
      http: http,
      pages: {
        '/tt0133093/': '''
          <a href="https://www.imdb.com/title/tt0133093/">IMDb</a>
          <section id="movie-files-softsub" class="v83-panel">
            <div class="v83-qualitygroup" data-res="1080">
              <div class="v83-row" data-bytes="1000">
                <a class="v83-dl" href="https://dl22.media.example/Movie/Matrix.1080p.mkv?userid=1">DL</a>
              </div>
            </div>
          </section>
        ''',
        '/watch/tt0133093/':
            '<script>var cfg={"sources":[{"id":"x","height":1080,"codec":"HEVC",'
            '"release":"PSA · HDR","url":"https://dl22.media.example/Movie/Matrix.1080p.mkv?expires=9&md5=sig&userid=1"}]};</script>',
      },
      probeStatus: 403,
    );
    final provider = ValaMovieProvider(account: account);
    final specs = await provider.resolve(
      const MediaItem(
        id: 'tmdb:movie:603',
        title: 'The Matrix',
        kind: MediaKind.movie,
        imdbId: 'tt0133093',
        year: 1999,
      ),
    );
    expect(account.visited, ['/tt0133093/', '/watch/tt0133093/']);
    expect(specs.single.uri.queryParameters['md5'], 'sig');
    expect(specs.single.label, allOf(contains('SoftSub'), contains('HEVC'), contains('HDR')));
  });

  test('loads only the requested series season via v27_episodes and preserves editions', () async {
    final http = ProviderHttp();
    addTearDown(http.close);
    final account = _FakeValaAccount(
      http: http,
      pages: {
        '/series/tt0460649/': '''
          <a href="https://www.imdb.com/title/tt0460649/">IMDb</a>
          <script>window.V27={"ajax":"/wp-admin/admin-ajax.php","nonce":"nonce-1","home":"https://sabznama.top/"};</script>
          <div class="dlt-body dlt-quals" data-v27-picker="213840" data-season="4" data-box="original" data-version="v1">
            <details class="dlt-q" data-dlt-q data-route="r-s4" data-quality="0"><summary>1080p</summary></details>
          </div>
          <div class="dlt-body dlt-quals" data-v27-picker="213840" data-season="5" data-box="softsub" data-version="v2">
            <details class="dlt-q" data-dlt-q data-route="r-s5-soft" data-quality="0"><summary>720p WEB-DL</summary></details>
          </div>
          <div class="dlt-body dlt-quals" data-v27-picker="213840" data-season="5" data-box="dubbed" data-version="v3">
            <details class="dlt-q" data-dlt-q data-route="r-s5-dub" data-quality="1"><summary>1080p WEB-DL</summary></details>
          </div>
        ''',
      },
      episodeResponses: {
        'r-s5-soft': jsonEncode({
          'success': true,
          'data': {
            'html':
                '<div class="dlt-grid">'
                '<div class="dlt-ep"><span class="dlt-et"><b>قسمت ۱</b><small>۱۵۱ مگابایت</small></span>'
                '<a class="dlt-dl" data-ep-link="1" href="https://dl30.media.example/Show.S05E01.720p.SoftSub.mkv?userid=1">DL</a></div>'
                '<div class="dlt-ep"><span class="dlt-et"><b>قسمت ۲</b><small>۱۵۱ مگابایت</small></span>'
                '<a class="dlt-dl" data-ep-link="2" href="https://dl30.media.example/Show.S05E02.720p.SoftSub.mkv?userid=1">DL</a></div>'
                '</div>',
          },
        }),
        'r-s5-dub': jsonEncode({
          'success': true,
          'data': {
            'html':
                '<div class="dlt-grid">'
                '<div class="dlt-ep"><span class="dlt-et"><b>قسمت ۱</b><small>۱٫۲ گیگابایت</small></span>'
                '<a class="dlt-dl" data-ep-link="1" href="https://dl31.media.example/Show.S05E01.1080p.Farsi.Dubbed.mkv?userid=1">DL</a></div>'
                '</div>',
          },
        }),
      },
    );
    final provider = ValaMovieProvider(account: account);
    final specs = await provider.resolve(
      const MediaItem(
        id: 'tmdb:tv:1100:s5e1',
        title: 'How I Met Your Mother',
        kind: MediaKind.episode,
        imdbId: 'tt0460649',
        seasonNumber: 5,
        episodeNumber: 1,
      ),
    );
    // Season 4 was skipped!
    expect(account.episodeRoutesRequested, unorderedEquals(['r-s5-soft', 'r-s5-dub']));
    expect(specs, hasLength(2));
    expect(specs.any((s) => s.label!.contains('SoftSub') && s.quality == '720p'), isTrue);
    expect(specs.any((s) => s.label!.contains('Dubbed') && s.quality == '1080p'), isTrue);
    expect(specs.firstWhere((s) => s.quality == '1080p').expectedBytes, greaterThan(1000000000));

    // Second episode in the same season hits the in-memory inventory cache.
    final ep2 = await provider.resolve(
      const MediaItem(
        id: 'tmdb:tv:1100:s5e2',
        title: 'How I Met Your Mother',
        kind: MediaKind.episode,
        imdbId: 'tt0460649',
        seasonNumber: 5,
        episodeNumber: 2,
      ),
    );
    expect(ep2.single.fileHint, 'Show.S05E02.720p.SoftSub.mkv');
    expect(account.episodeRoutesRequested, hasLength(2));
  });

  test('falls back to v27_qs search when direct IMDb URL returns 404', () async {
    final http = ProviderHttp();
    addTearDown(http.close);
    final account = _FakeValaAccount(
      http: http,
      pages: {
        '/movie-alt/': '''
          <a href="https://www.imdb.com/title/tt7654321/">IMDb</a>
          <section id="movie-files-original" class="v83-panel">
            <div class="v83-qualitygroup" data-res="720">
              <div class="v83-row" data-bytes="700">
                <a class="v83-dl" href="https://dl1.media.example/Alt.720p.mkv?userid=1">DL</a>
              </div>
            </div>
          </section>
        ''',
      },
      searchResponses: {
        'Alt Film': jsonEncode({
          'items': [
            {
              't': 'Alt Film',
              'r': 'tt7654321',
              'y': '۲۰۲۲',
              'k': 'فیلم',
              'u': 'https://sabznama.top/movie-alt/',
            },
          ],
        }),
      },
    );
    final provider = ValaMovieProvider(account: account);
    final specs = await provider.resolve(
      const MediaItem(
        id: 'tmdb:movie:1',
        title: 'Alt Film',
        kind: MediaKind.movie,
        imdbId: 'tt7654321',
        year: 2022,
      ),
    );
    expect(specs.single.fileHint, 'Alt.720p.mkv');
    expect(account.visited, contains('/movie-alt/'));
  });

  test('returns empty browse page cleanly', () async {
    final http = ProviderHttp();
    addTearDown(http.close);
    final provider = ValaMovieProvider(account: _FakeValaAccount(http: http));
    final page = await provider.browse(const BrowseQuery());
    expect(page.items, isEmpty);
    expect(page.hasMore, isFalse);
  });

  test('rejects mismatched episode coordinates in v27_episodes HTML', () {
    final map = ValaMovieProvider.parseEpisodeGrid(
      '<div class="dlt-grid">'
      '<div class="dlt-ep"><span class="dlt-et"><b>قسمت ۱</b></span>'
      '<a class="dlt-dl" data-ep-link="1" href="https://dl1.media.example/Show.S04E01.720p.mkv?userid=1">DL</a></div>'
      '</div>',
      origin: origin,
      stableId: 'valamovie:series:tt0460649',
      season: 5,
      editionKey: 'softsub',
      summaryLabel: '720p',
    );
    expect(map, isEmpty);
  });
}

class _FakeValaAccount extends ValaMovieAccount {
  _FakeValaAccount({
    required super.http,
    this.pages = const {},
    this.searchResponses = const {},
    this.episodeResponses = const {},
    this.probeStatus = 200,
  });

  final Map<String, String> pages;
  final Map<String, String> searchResponses;
  final Map<String, String> episodeResponses;
  final int probeStatus;
  final visited = <String>[];
  final episodeRoutesRequested = <String>[];

  @override
  Future<ProviderHttpResponse> getAuthenticated(
    Uri uri, {
    int maxBytes = 4 * 1024 * 1024,
  }) async {
    if (uri.path == '/wp-admin/admin-ajax.php' &&
        uri.queryParameters['action'] == 'v27_qs') {
      final q = uri.queryParameters['q'] ?? '';
      return ProviderHttpResponse(
        statusCode: 200,
        contentType: 'application/json',
        body: Uint8List.fromList(
          utf8.encode(searchResponses[q] ?? '{"items":[]}'),
        ),
      );
    }
    visited.add(uri.path);
    final html = pages[uri.path];
    if (html == null) throw const ContentSourceFailure.notFound();
    return ProviderHttpResponse(
      statusCode: 200,
      contentType: 'text/html',
      body: Uint8List.fromList(utf8.encode(html)),
    );
  }

  @override
  Future<ProviderHttpResponse> postAuthenticatedForm(
    Uri uri,
    Map<String, String> fields, {
    int maxBytes = 4 * 1024 * 1024,
  }) async {
    final route = fields['route'] ?? '';
    episodeRoutesRequested.add(route);
    return ProviderHttpResponse(
      statusCode: 200,
      contentType: 'application/json',
      body: Uint8List.fromList(
        utf8.encode(episodeResponses[route] ?? '{"success":false}'),
      ),
    );
  }

  @override
  Future<int> probeMediaStatus(Uri mediaUri) async => probeStatus;
}
