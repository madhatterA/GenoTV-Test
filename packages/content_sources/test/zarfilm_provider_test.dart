import 'dart:convert';
import 'dart:typed_data';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final origin = Uri.parse('https://zarfilm.com');

  test('parses searchajaxstr JSON-encoded HTML and discards untrusted hosts', () {
    final snippet = '''
      <a class="zf-quick-result" href="https://zarfilm.com/series/game-of-thrones/">
        <span class="zf-quick-copy"><strong>Game of Thrones</strong><small><span>سریال · 2011</span></small></span>
      </a>
      <a class="zf-quick-result" href="https://zarfilm.com/the-matrix-1999/">
        <span class="zf-quick-copy"><strong>The Matrix</strong><small><span>فیلم · 1999</span></small></span>
      </a>
      <a class="zf-quick-result" href="https://evil.example/fake/">
        <span class="zf-quick-copy"><strong>Fake</strong><small><span>فیلم · 2020</span></small></span>
      </a>
    ''';
    final items = ZarFilmProvider.parseSearchResults(
      jsonEncode(snippet),
      origin,
    );
    expect(items, hasLength(2));
    expect(items[0].id, 'zarfilm:series:game-of-thrones');
    expect(items[0].kind, MediaKind.episode);
    expect(items[0].year, 2011);
    expect(items[1].id, 'zarfilm:movie:the-matrix-1999');
    expect(items[1].kind, MediaKind.movie);
    expect(items[1].year, 1999);
  });

  test('parses movie subtitle_row, double_row, 2Dubbed, and .mka sound_link', () {
    const html = '''
      <div class="inner_dl_box_n_single">
        <div class="label_dl_row subtitle_row">زیرنویس</div>
        <div class="item_row_dl free_row">
          <div class="quality_name">WEB-DL 1080p</div>
          <div class="item_meta_n_dl enco_meta">انکود Pahe</div>
          <div class="item_meta_n_dl size_meta">حجم 2.00 GB</div>
          <div class="item_meta_n_dl sub_meta">نوع زیرنویس SoftSub</div>
          <a class="dllink subtitle_link" href="https://dl6.dlfreez.com/Movies/Clayface.1080p.WEB-DL.SoftSub.mkv?expires=1&#038;md5=sig&#038;u=9">DL</a>
        </div>
      </div>
      <div class="inner_dl_box_n_single">
        <div class="label_dl_row double_row">دوبله</div>
        <div class="item_row_dl free_row">
          <div class="quality_name">WEB-DL 1080p Full HD</div>
          <div class="item_meta_n_dl enco_meta">انکود ZarFilm</div>
          <div class="item_meta_n_dl size_meta">حجم 5.73 GB</div>
          <div class="item_meta_n_dl sub_meta">نوع زیرنویس SoftSub</div>
          <a class="dllink double_link" href="https://dl6.dlfreez.com/Movies/Clayface.1080p.BluRay.2Dubbed.mkv?expires=1&#038;md5=sig&#038;u=9">DL</a>
          <a class="dllink double_link sound_link" href="https://dl6.dlfreez.com/Movies/Clayface.Dubbed.mka?expires=1&#038;md5=sig&#038;u=9">Audio</a>
        </div>
      </div>
    ''';

    final specs = ZarFilmProvider.parseMovieDownloads(
      html,
      origin: origin,
      id: 'zarfilm:movie:clayface-2026',
    );
    expect(specs, hasLength(3));
    expect(specs[0].quality, '1080p');
    expect(specs[0].label, allOf(contains('SoftSub'), contains('WEB-DL'), contains('Pahe')));
    expect(specs[0].expectedBytes, (2.0 * 1024 * 1024 * 1024).round());
    expect(specs[0].uri.queryParameters.keys, unorderedEquals(['expires', 'md5', 'u']));
    expect(specs[0].cacheKey, isNot(contains('md5')));
    expect(specs[1].label, allOf(contains('Dubbed'), contains('SoftSub'), contains('BluRay')));
    expect(specs[2].quality, isNull);
    expect(specs[2].label, 'Dub Audio · ZarFilm');
    expect(specs[2].fileHint, 'Clayface.Dubbed.mka');
  });

  test('parses inline series seasons, dubled_ba, and rejects conflicting SxxExx', () {
    const html = '''
      <div class="row_season_n_dl">
        <div class="season_name">فصل 8</div>
        <div class="item_quality_n_row free_row">
          <div class="label_row_q_n">زیرنویس</div>
          <div class="item_meta_qu_r_n quality_item_meta"><div class="value_meta_qu">Blu-ray 2160p 4K HDR x265 10bit</div></div>
          <div class="value_meta_qu">8.5 GB</div>
          <div class="item_meta_qu_r_n sub_type_item_meta">Soft</div>
          <div class="inner_parts_holder">
            <div class="item_part"><a class="dllinkhref" href="https://dl4.dlfreez.com/Series/GoT.S08E01.2160p.HDR.x265.mkv?expires=1&#038;md5=a&#038;u=2">دانلود قسمت ۱</a></div>
            <div class="item_part"><a class="dllinkhref" href="https://dl4.dlfreez.com/Series/GoT.S07E01.2160p.HDR.x265.mkv?expires=1&#038;md5=b&#038;u=2">دانلود قسمت ۱</a></div>
          </div>
        </div>
        <div class="item_quality_n_row free_row">
          <div class="label_row_q_n dubled_ba">دوبله</div>
          <div class="item_meta_qu_r_n quality_item_meta"><div class="value_meta_qu">1080p BluRay</div></div>
          <div class="value_meta_qu">1.1 GB</div>
          <div class="inner_parts_holder">
            <div class="item_part"><a class="dllinkhref" href="https://dl1.dlfreez.com/Series/GoT.S08E01.1080p.Dubbed.mkv?expires=1&#038;md5=c&#038;u=2">دانلود قسمت ۱</a></div>
          </div>
        </div>
      </div>
    ''';

    final map = ZarFilmProvider.parseSeriesDownloads(
      html,
      origin: origin,
      id: 'zarfilm:series:game-of-thrones',
    );
    expect(map.containsKey((7, 1)), isFalse);
    final ep = map[(8, 1)]!;
    expect(ep, hasLength(2));
    expect(ep[0].quality, '2160p');
    expect(ep[0].label, allOf(contains('HDR'), contains('H.265'), contains('SoftSub')));
    expect(ep[1].quality, '1080p');
    expect(ep[1].label, contains('Dubbed'));
  });

  test('resolves via owner-confirmed advsearch imdbID and verifies IMDb anchor', () async {
    final http = ProviderHttp();
    addTearDown(http.close);
    final account = _FakeZarAccount(
      http: http,
      pages: {
        '/?advsearch=on&imdbID=tt0133093&search_posttype=post': '''
          <div class="item_body_widget zf-card-item" data-type="post">
            <article class="zf-media-card zf-card-movie">
              <a class="zf-card-link" href="https://zarfilm.com/the-matrix-1999/" aria-label="جزئیات و تماشای The Matrix"></a>
            </article>
          </div>
        ''',
        '/the-matrix-1999/': '''
          <a href="https://www.imdb.com/title/tt0133093/">IMDb</a>
          <div class="inner_dl_box_n_single">
            <div class="label_dl_row subtitle_row">زیرنویس</div>
            <div class="item_row_dl free_row">
              <div class="quality_name">1080p BluRay</div>
              <div class="item_meta_n_dl sub_meta">SoftSub</div>
              <a class="dllink subtitle_link" href="https://dl5.dlfreez.com/Movies/The.Matrix.1999.1080p.mkv?expires=1&#038;md5=m&#038;u=9">DL</a>
            </div>
          </div>
        ''',
      },
    );
    final provider = ZarFilmProvider(account: account);
    final specs = await provider.resolve(
      const MediaItem(
        id: 'tmdb:movie:603',
        title: 'The Matrix',
        kind: MediaKind.movie,
        imdbId: 'tt0133093',
        year: 1999,
      ),
    );
    expect(account.visited, [
      '/?advsearch=on&imdbID=tt0133093&search_posttype=post',
      '/the-matrix-1999/',
    ]);
    expect(specs.single.quality, '1080p');
    expect(specs.single.label, contains('SoftSub'));
  });

  test('falls back to searchajaxstr when advsearch returns no results', () async {
    final http = ProviderHttp();
    addTearDown(http.close);
    final account = _FakeZarAccount(
      http: http,
      pages: {
        '/?advsearch=on&imdbID=tt1234567&search_posttype=post': '<html></html>',
        '/alt-movie-2024/': '''
          <a href="https://www.imdb.com/title/tt1234567/">IMDb</a>
          <div class="inner_dl_box_n_single">
            <div class="label_dl_row double_row">دوبله</div>
            <div class="item_row_dl free_row">
              <div class="quality_name">720p WEB-DL</div>
              <a class="dllink double_link" href="https://dl1.dlfreez.com/Movies/Alt.720p.Dubbed.mkv?expires=1&#038;md5=z&#038;u=9">DL</a>
            </div>
          </div>
        ''',
      },
      ajaxSearch: {
        'Alt Movie': jsonEncode(
          '<a class="zf-quick-result" href="https://zarfilm.com/alt-movie-2024/">'
          '<strong>Alt Movie</strong><small><span>فیلم · 2024</span></small></a>',
        ),
      },
    );
    final provider = ZarFilmProvider(account: account);
    final specs = await provider.resolve(
      const MediaItem(
        id: 'tmdb:movie:99',
        title: 'Alt Movie',
        kind: MediaKind.movie,
        imdbId: 'tt1234567',
        year: 2024,
      ),
    );
    expect(specs.single.quality, '720p');
    expect(specs.single.label, contains('Dubbed'));
  });

  test('returns empty browse page cleanly', () async {
    final http = ProviderHttp();
    addTearDown(http.close);
    final page = await ZarFilmProvider(account: _FakeZarAccount(http: http))
        .browse(const BrowseQuery());
    expect(page.items, isEmpty);
    expect(page.hasMore, isFalse);
  });
}

class _FakeZarAccount extends ZarFilmAccount {
  _FakeZarAccount({
    required super.http,
    this.pages = const {},
    this.ajaxSearch = const {},
  });

  final Map<String, String> pages;
  final Map<String, String> ajaxSearch;
  final visited = <String>[];

  @override
  Future<ProviderHttpResponse> getAuthenticated(
    Uri uri, {
    int maxBytes = 6 * 1024 * 1024,
  }) async {
    final key = uri.hasQuery ? '${uri.path}?${uri.query}' : uri.path;
    visited.add(key);
    final body = pages[key];
    if (body == null) throw const ContentSourceFailure.notFound();
    return ProviderHttpResponse(
      statusCode: 200,
      contentType: 'text/html',
      body: Uint8List.fromList(utf8.encode(body)),
    );
  }

  @override
  Future<ProviderHttpResponse> postAuthenticatedForm(
    Uri uri,
    Map<String, String> fields, {
    int maxBytes = 4 * 1024 * 1024,
  }) async {
    final q = fields['str'] ?? '';
    return ProviderHttpResponse(
      statusCode: 200,
      contentType: 'application/json',
      body: Uint8List.fromList(
        utf8.encode(ajaxSearch[q] ?? '""'),
      ),
    );
  }
}
