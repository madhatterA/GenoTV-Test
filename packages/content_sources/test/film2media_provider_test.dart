import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const origin = 'https://www.honaryab.top';

  test(
    'resolves a TMDB movie by searching Film2Media and verifying its IMDb ID',
    () async {
      final http = ProviderHttp();
      addTearDown(http.close);
      final account = _LookupAccount(http: http);
      final provider = Film2MediaProvider(account: account);
      const item = MediaItem(
        id: 'tmdb:movie:624860',
        title: 'The Matrix Resurrections',
        kind: MediaKind.movie,
        imdbId: 'tt10838180',
        year: 2021,
      );

      final streams = await provider.resolve(item);
      expect(account.visits, [
        '/quick-search',
        '/11208/the-matrix-resurrections-2021/',
      ]);
      expect(streams.single.uri, Uri.https('links.example', '/movie.mkv'));
    },
  );

  test('preserves the sign-in failure when resolving a TMDB movie', () async {
    final http = ProviderHttp();
    addTearDown(http.close);
    final account = _LookupAccount(http: http, hasSession: false);
    final provider = Film2MediaProvider(account: account);

    await expectLater(
      provider.resolve(
        const MediaItem(
          id: 'tmdb:movie:624860',
          title: 'The Matrix Resurrections',
          kind: MediaKind.movie,
          imdbId: 'tt10838180',
        ),
      ),
      throwsA(
        isA<ContentSourceFailure>().having(
          (error) => error.code,
          'code',
          'provider.auth_required',
        ),
      ),
    );
    expect(account.visits, ['/quick-search']);
  });

  test(
    'continues past a rejected result and finds the exact IMDb title',
    () async {
      final http = ProviderHttp();
      addTearDown(http.close);
      final account = _ScriptedAccount(
        http: http,
        results: {
          'Same Name': [
            _titleResult(1, 'tt1234567'),
            _titleResult(2, 'tt7654321'),
          ],
          'tt1234567': [_titleResult(3, 'tt1234567')],
        },
        pages: {
          '/1/': _moviePage('tt7654321', 'incorrect'),
          '/3/': _moviePage('tt1234567', 'correct'),
        },
      );
      final provider = Film2MediaProvider(account: account);

      final streams = await provider.resolve(_sameName);

      expect(streams.single.uri.path, '/correct.mkv');
      expect(account.visits, ['Same Name', '/1/', 'tt1234567', '/3/']);
    },
  );

  test(
    'uses the exact IMDb query before a result missing its IMDb ID',
    () async {
      final http = ProviderHttp();
      addTearDown(http.close);
      final account = _ScriptedAccount(
        http: http,
        results: {
          'Same Name': [_titleResult(1, null)],
          'tt1234567': [_titleResult(3, 'tt1234567')],
        },
        pages: {'/3/': _moviePage('tt1234567', 'correct')},
      );

      final streams = await Film2MediaProvider(account: account)
          .resolve(_sameName);

      expect(streams.single.uri.path, '/correct.mkv');
      expect(account.visits, ['Same Name', 'tt1234567', '/3/']);
    },
  );

  test('rejects a page whose IMDb anchors conflict', () async {
    final http = ProviderHttp();
    addTearDown(http.close);
    final account = _ScriptedAccount(
      http: http,
      results: {
        'Same Name': [_titleResult(1, 'tt1234567')],
      },
      pages: {
        '/1/':
            '<a href="https://www.imdb.com/title/tt1234567/">IMDb</a>'
            '${_moviePage('tt7654321', 'incorrect')}',
      },
    );

    await expectLater(
      Film2MediaProvider(account: account).resolve(_sameName),
      throwsA(isA<ContentSourceFailure>()),
    );
  });

  test(
    'uses the exact catalogue IMDb match when Odyssey omits IMDb on its page',
    () async {
      final http = ProviderHttp();
      addTearDown(http.close);
      const item = MediaItem(
        id: 'tmdb:movie:1368337',
        title: 'The Odyssey',
        kind: MediaKind.movie,
        imdbId: 'tt33764258',
        year: 2026,
      );
      final account = _LookupAccount(
        http: http,
        odysseyCanonical: 'https://www.myf2ms.top/62388/the-odyssey-2026/',
      );
      final provider = Film2MediaProvider(account: account);
      expect((await provider.resolve(item)).single.uri.path, '/odyssey.mkv');

      for (final invalidCanonical in [
        '/other/',
        'https://example.com/62388/the-odyssey-2026/',
      ]) {
        final wrongPage = Film2MediaProvider(
          account: _LookupAccount(
            http: http,
            odysseyCanonical: invalidCanonical,
          ),
        );
        await expectLater(
          wrongPage.resolve(item),
          throwsA(isA<ContentSourceFailure>()),
        );
      }
    },
  );

  test(
    'search parser keeps title records, strips highlights, and maps IMDb ids',
    () {
      final items = Film2MediaProvider.parseSearchResults(
        '[{"term_id":4,"title":"Actor","url":"/actors/example/"},'
        '{"id":9,"post_id":11208,"imdb_id":"tt10838180",'
        '"title":"The <em>Matrix</em> Resurrections","type":"post",'
        '"year":"2021","url":"/11208/the-matrix-resurrections-2021/"},'
        '{"post_id":72,"imdb_id":"tt10986410","title":"Ted Lasso",'
        '"type":"series","year":2020,"url":"/series/ted-lasso/"}]',
        Uri.parse(origin),
      );

      expect(items, hasLength(2));
      expect(items.first.id, 'film2media:movie:11208');
      expect(items.first.title, 'The Matrix Resurrections');
      expect(items.first.imdbId, 'tt10838180');
      expect(items.first.year, 2021);
      expect(items.first.kind, MediaKind.movie);
      expect(items.last.id, 'film2media:series:72');
      expect(items.last.kind, MediaKind.episode);
    },
  );

  test('movie downloads carry no provider cookies and use stable cache keys', () {
    final streams = Film2MediaProvider.parseDownloadOptions(
      '<a href="https://www.imdb.com/title/tt10838180/">IMDb</a>'
      '<div class="download-list"><h3 class="title">SUB</h3><ul><li>'
      '<div class="text">1080p.WEB-DL.mkv</div>'
      '<a class="btn-download" href="https://links.example/1080p.WEB-DL.mkv">1080p</a>'
      '<a class="btn-download" href="/title/?playit=1">Play online</a>'
      '<a class="btn-download" href="#">Copy link</a>'
      '<a class="btn-download" href="https://subtitles.example/">Subtitles</a>'
      '</li></ul></div>',
      origin: Uri.parse(origin),
      id: 'film2media:movie:11208',
      series: false,
      season: null,
      episode: null,
    );

    expect(streams, hasLength(1));
    expect(streams.single.uri.host, 'links.example');
    expect(streams.single.headers, isEmpty);
    expect(streams.single.quality, '1080p');
    expect(streams.single.fileHint, '1080p.WEB-DL.mkv');
    expect(
      streams.single.cacheKey,
      'direct:film2media:movie:11208:0:0:1080p:0',
    );
  });

  test('series downloads require and preserve the selected episode', () {
    final streams = Film2MediaProvider.parseDownloadOptions(
      '<div class="series-downloaditems"><div>S01E02 1080p WEB-DL.mkv '
      '<a class="btn-default" href="https://links.example/episode.mkv">1080p</a>'
      '</div><div>S01E03 1080p WEB-DL.mkv '
      '<a class="btn-default" href="https://links.example/neighbor.mkv">1080p</a>'
      '</div></div>',
      origin: Uri.parse(origin),
      id: 'film2media:series:72',
      series: true,
      season: 1,
      episode: 2,
    );

    expect(streams, hasLength(1));
    expect(streams.single.uri.path, '/episode.mkv');
    expect(streams.single.seasonNumber, 1);
    expect(streams.single.episodeNumber, 2);
  });

  test('deduplicates episode links and rejects a conflicting season', () {
    final streams = Film2MediaProvider.parseDownloadOptions(
      '<div class="download-season">'
      '<h3 data-bs-target="#season-1">Season 1</h3>'
      '<div class="series-downloaditems"><div>Episode 2 '
      '<a class="btn-default" href="https://links.example/ok.S01E02.mkv">1080p</a>'
      '<a class="btn-default" href="https://links.example/ok.S01E02.mkv">1080p</a>'
      '<a class="btn-default" href="https://links.example/wrong.S02E02.mkv">1080p</a>'
      '</div></div></div>',
      origin: Uri.parse(origin),
      id: 'film2media:series:72',
      series: true,
      season: 1,
      episode: 2,
    );

    expect(streams.map((stream) => stream.uri.path), ['/ok.S01E02.mkv']);
  });

  test('uses the button label in a shared episode group', () {
    final streams = Film2MediaProvider.parseDownloadOptions(
      '<div class="download-season">'
      '<h3 data-bs-target="#season-1">فصل اول</h3>'
      '<div class="series-downloaditems">'
      '<a class="btn-default" href="https://links.example/one.S01E01.mkv">قسمت 1</a>'
      '<a class="btn-default" href="https://links.example/two-720p.S01E02.mkv">قسمت 2</a>'
      '<a class="btn-default" href="https://links.example/two-1080p.S01E02.mkv">قسمت 2</a>'
      '<a class="btn-default" href="https://links.example/bad-label.S01E02.mkv">قسمت 1</a>'
      '<div>قسمت 1 <a class="btn-default" '
      'href="https://links.example/bad-row.S01E02.mkv">1080p</a></div>'
      '</div></div>',
      origin: Uri.parse(origin),
      id: 'film2media:series:72',
      series: true,
      season: 1,
      episode: 2,
    );

    expect(streams.map((stream) => stream.uri.path), [
      '/two-720p.S01E02.mkv',
      '/two-1080p.S01E02.mkv',
    ]);
  });

  test(
    'reuses verified episode inventory only within the same session',
    () async {
      final http = ProviderHttp();
      addTearDown(http.close);
      final account = _ScriptedAccount(
        http: http,
        results: {
          'Same Name': [
            {..._titleResult(1, 'tt1234567'), 'type': 'series'},
          ],
        },
        pages: {
          '/1/':
              '<a href="https://www.imdb.com/title/tt1234567/">IMDb</a>'
              '<div class="download-season">'
              '<h3 data-bs-target="#season-1">فصل اول<span>پایان</span></h3>'
              '<div class="series-downloaditems">'
              '<div>قسمت ۱ <a class="btn-default" href="https://links.example/one.mkv">1080p</a></div>'
              '<div>قسمت ۲ <a class="btn-default" href="https://links.example/two.mkv">1080p</a></div>'
              '</div></div>',
        },
      );
      final provider = Film2MediaProvider(account: account);
      MediaItem episode(int number) => MediaItem(
        id: 'tmdb:tv:1:1:$number',
        title: 'Same Name',
        kind: MediaKind.episode,
        imdbId: 'tt1234567',
        year: 2020,
        seasonNumber: 1,
        episodeNumber: number,
      );

      expect((await provider.resolve(episode(1))).single.uri.path, '/one.mkv');
      expect((await provider.resolve(episode(2))).single.uri.path, '/two.mkv');
      expect(account.visits, ['Same Name', '/1/']);

      account.revision++;
      expect((await provider.resolve(episode(2))).single.uri.path, '/two.mkv');
      expect(account.visits, ['Same Name', '/1/', 'Same Name', '/1/']);
    },
  );

  test(
    'an in-flight episode page is discarded after the session changes',
    () async {
      final http = ProviderHttp();
      addTearDown(http.close);
      const episode = MediaItem(
        id: 'tmdb:tv:1:1:1',
        title: 'Same Name',
        kind: MediaKind.episode,
        imdbId: 'tt1234567',
        seasonNumber: 1,
        episodeNumber: 1,
      );
      const oldPage =
          '<a href="https://www.imdb.com/title/tt1234567/">IMDb</a>'
          '<div class="series-downloaditems"><a class="btn-default" '
          'href="https://links.example/old.S01E01.mkv">1080p</a></div>';
      final account = _ScriptedAccount(
        http: http,
        results: {
          'Same Name': [
            {..._titleResult(1, 'tt1234567'), 'type': 'series'},
          ],
        },
        pages: {'/1/': oldPage},
      );
      final provider = Film2MediaProvider(account: account);
      final started = Completer<void>();
      final release = Completer<void>();
      account.beforePageDelivery = () {
        started.complete();
        return release.future;
      };

      final rejected = expectLater(
        provider.resolve(episode),
        throwsA(
          isA<ContentSourceFailure>().having(
            (error) => error.code,
            'code',
            'provider.auth_required',
          ),
        ),
      );
      await started.future;
      account.revision++;
      account.pages['/1/'] = oldPage.replaceFirst('/old.', '/fresh.');
      account.beforePageDelivery = null;
      release.complete();
      await rejected;

      final sources = await provider.resolve(episode);
      expect(sources.single.uri.path, '/fresh.S01E01.mkv');
      expect(account.visits, ['Same Name', '/1/', 'Same Name', '/1/']);
    },
  );

  test(
    'series downloads use explicit season heading and episode button text',
    () {
      final streams = Film2MediaProvider.parseDownloadOptions(
        '<div class="download-season">'
        '<h3 data-bs-target="#season-1">Season 1</h3>'
        '<div class="series-downloaditems"><div>Episode 2 1080p '
        '<a class="btn-default" href="https://links.example/episode.mkv">Download</a>'
        '</div></div></div>',
        origin: Uri.parse(origin),
        id: 'film2media:series:72',
        series: true,
        season: 1,
        episode: 2,
      );
      expect(streams, hasLength(1));
      expect(streams.single.seasonNumber, 1);
      expect(streams.single.episodeNumber, 2);
    },
  );
  _registerFdlTests();
}

const _sameName = MediaItem(
  id: 'tmdb:movie:1',
  title: 'Same Name',
  kind: MediaKind.movie,
  imdbId: 'tt1234567',
  year: 2020,
);

Map<String, Object?> _titleResult(int id, String? imdb) => {
  'post_id': id,
  'imdb_id': imdb,
  'type': 'post',
  'year': 2020,
  'title': 'Same Name',
  'url': '/$id/',
};

String _moviePage(String imdb, String file) =>
    '<a href="https://www.imdb.com/title/$imdb/">IMDb</a>'
    '<div class="download-list"><a class="btn-download" '
    'href="https://links.example/$file.mkv">1080p</a></div>';

class _ScriptedAccount extends Film2MediaAccount {
  _ScriptedAccount({
    required super.http,
    required this.results,
    required this.pages,
  });

  final Map<String, List<Map<String, Object?>>> results;
  final Map<String, String> pages;
  final visits = <String>[];
  int revision = 0;
  Future<void> Function()? beforePageDelivery;

  @override
  int get sessionRevision => revision;

  @override
  Future<ProviderHttpResponse> postAuthenticatedForm(
    Uri uri,
    Map<String, String> fields,
  ) async {
    final query = fields['q']!;
    visits.add(query);
    return _response('application/json', jsonEncode(results[query] ?? []));
  }

  @override
  Future<ProviderHttpResponse> getAuthenticated(Uri uri) async {
    visits.add(uri.path);
    final page = pages[uri.path];
    if (page == null) throw const ContentSourceFailure.notFound();
    await beforePageDelivery?.call();
    return _response('text/html', page);
  }

  ProviderHttpResponse _response(String contentType, String text) =>
      ProviderHttpResponse(
        statusCode: 200,
        contentType: contentType,
        body: Uint8List.fromList(utf8.encode(text)),
      );
}

class _LookupAccount extends Film2MediaAccount {
  _LookupAccount({
    required super.http,
    this.hasSession = true,
    this.odysseyCanonical,
  });

  final bool hasSession;
  final String? odysseyCanonical;
  final visits = <String>[];

  @override
  Future<ProviderHttpResponse> postAuthenticatedForm(
    Uri uri,
    Map<String, String> fields,
  ) async {
    visits.add(uri.path);
    expect(fields['sort'], 'modified_at:desc');
    expect(
      fields['q'],
      isIn(
        odysseyCanonical == null
            ? ['The Matrix Resurrections']
            : ['The Odyssey', 'tt33764258', 'odyssey'],
      ),
    );
    if (!hasSession) throw const ContentSourceFailure.authRequired();
    return ProviderHttpResponse(
      statusCode: 200,
      contentType: 'application/json',
      body: Uint8List.fromList(
        utf8.encode(
          odysseyCanonical == null
              ? '[{"post_id":1289,"imdb_id":"tt0133093","type":"post","year":1999,'
                    '"title":"The Matrix","url":"/1289/the-matrix/"},'
                    '{"post_id":11208,"imdb_id":"tt10838180","type":"post","year":2021,'
                    '"title":"The Matrix Resurrections","url":"/11208/the-matrix-resurrections-2021/"}]'
              : '[{"post_id":62388,"imdb_id":"tt33764258","type":"post","year":2026,'
                    '"title":"The Odyssey","url":"/62388/the-odyssey-2026/"}]',
        ),
      ),
    );
  }

  @override
  Future<ProviderHttpResponse> getAuthenticated(Uri uri) async {
    visits.add(uri.path);
    return ProviderHttpResponse(
      statusCode: 200,
      contentType: 'text/html',
      body: Uint8List.fromList(
        utf8.encode(
          odysseyCanonical == null
              ? '<a href="https://www.imdb.com/title/tt10838180/">IMDb</a>'
                    '<div class="download-list"><a class="btn-download" '
                    'href="https://links.example/movie.mkv">1080p</a></div>'
              : '<meta property="og:url" content="$odysseyCanonical">'
                    '<div class="download-list"><a class="btn-download" '
                    'href="https://links.example/odyssey.mkv">1080p</a></div>',
        ),
      ),
    );
  }
}

// Appended tests for the redesigned `.fdl` series JSON and movie HTML markup.
void _registerFdlTests() {
  test('parses Film2Media .fdl series JSON including dub/sub, audio, and traversal rejection', () {
    const html = '''
<div class="fdl">
  <div class="fdl-seasons">
    <button type="button" class="fdl-season" data-season="0">فصل ۱</button>
    <button type="button" class="fdl-season" data-season="1">فصل ۲</button>
  </div>
  <script type="application/json">{
    "base": {
      "9": "https://cdn.example/pnot",
      "bad": "http://insecure.example/"
    },
    "seasons": [
      {
        "types": {
          "sub": [
            {
              "q": "1080p",
              "spec": "x264",
              "eps": [
                [1, 1, 0, 1256, 62, 9, "Series/Game.of.Thrones/S01/Game.of.Thrones.S01E01.1080p.Farsi.Sub.mkv", 1646],
                [2, 2, 0, 1139, 55, 9, "../escape/Game.of.Thrones.S01E02.1080p.mkv", 1647],
                [3, 3, 0, 500, 50, "bad", "Series/Game.of.Thrones/S01/Game.of.Thrones.S01E03.1080p.mkv", 1648]
              ]
            },
            {
              "q": "صوت",
              "spec": "دوبله",
              "eps": [
                [1, 1, 0, 90, 62, 9, "Series/Game.of.Thrones/S01/Game.of.Thrones.S01E01.Dubbed.mka", 1699]
              ]
            }
          ]
        }
      },
      {
        "types": {
          "dub": [
            {
              "q": "720p",
              "spec": "WEB-DL",
              "eps": [
                [1, 1, 0, 480, 53, 9, "Series/Game.of.Thrones/S02/Game.of.Thrones.S02E01.720p.Dubbed.mkv", 2001]
              ]
            }
          ]
        }
      }
    ]
  }</script>
</div>
''';
    final s1e1 = Film2MediaProvider.parseDownloadOptions(
      html,
      origin: Uri.parse('https://www.honaryab.top'),
      id: 'film2media:series:630',
      series: true,
      season: 1,
      episode: 1,
    );
    expect(s1e1, hasLength(2));
    expect(
      s1e1[0].uri.toString(),
      'https://cdn.example/pnot/Series/Game.of.Thrones/S01/Game.of.Thrones.S01E01.1080p.Farsi.Sub.mkv',
    );
    expect(s1e1[0].quality, '1080p');
    expect(s1e1[0].expectedBytes, 1256 * 1024 * 1024);
    expect(s1e1[0].seasonNumber, 1);
    expect(s1e1[0].episodeNumber, 1);
    expect(s1e1[1].quality, isNull);
    expect(s1e1[1].label, startsWith('Audio · '));

    expect(
      Film2MediaProvider.parseDownloadOptions(
        html,
        origin: Uri.parse('https://www.honaryab.top'),
        id: 'film2media:series:630',
        series: true,
        season: 1,
        episode: 2,
      ),
      isEmpty,
    );
    expect(
      Film2MediaProvider.parseDownloadOptions(
        html,
        origin: Uri.parse('https://www.honaryab.top'),
        id: 'film2media:series:630',
        series: true,
        season: 1,
        episode: 3,
      ),
      isEmpty,
    );

    final s2e1 = Film2MediaProvider.parseDownloadOptions(
      html,
      origin: Uri.parse('https://www.honaryab.top'),
      id: 'film2media:series:630',
      series: true,
      season: 2,
      episode: 1,
    );
    expect(s2e1, hasLength(1));
    expect(s2e1.single.quality, '720p');
    expect(s2e1.single.label, contains('دوبله فارسی'));
  });

  test('parses Film2Media .fdl movie rows and skips playit links', () {
    const html = '''
<div class="fdl">
  <div class="fdl-list" id="fdl-p-dub">
    <section class="fdl-q">
      <h3 class="fdl-qname"><span class="fdl-ltr">1080p</span></h3>
      <div class="fdl-row">
        <div class="fdl-spec">x264</div>
        <div class="fdl-sub">صدا: فارسی</div>
        <div class="fdl-acts">
          <a class="fdl-btn fdl-main" href="https://cdn.example/movie.1080p.mkv?v=123">دانلود</a>
          <a class="fdl-btn fdl-line" href="https://www.honaryab.top/1/?playit=abc">پخش آنلاین</a>
        </div>
      </div>
    </section>
  </div>
</div>
''';
    final specs = Film2MediaProvider.parseDownloadOptions(
      html,
      origin: Uri.parse('https://www.honaryab.top'),
      id: 'film2media:movie:4219',
      series: false,
      season: null,
      episode: null,
    );
    expect(specs, hasLength(1));
    expect(specs.single.uri.toString(), 'https://cdn.example/movie.1080p.mkv?v=123');
    expect(specs.single.quality, '1080p');
    expect(specs.single.label, contains('دوبله فارسی'));
  });
}
