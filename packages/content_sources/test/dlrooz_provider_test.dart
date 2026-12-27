import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final origin = Uri.parse('https://danny.robert-altman.com');

  group('DlRoozProvider parsing', () {
    test('parses search cards from movies/series section and ignores cast', () {
      const html = '''
        <div class="header"><h2><i class="fa fa-film"></i> فیلم و سریال</h2></div>
        <div class="results">
          <div class="rtl row col-12 col-md-6 m-0 p-2 border-bottom">
            <a href="/post/film/5687249/the-matrix-resurrections/"><img data-src="/img/a.webp"></a>
            <div class="col-9">
              <b><a href="/post/film/5687249/the-matrix-resurrections/" class="text-dark">The Matrix Resurrections (2021)</a></b>
            </div>
          </div>
          <div class="rtl row col-12 col-md-6 m-0 p-2 border-bottom">
            <a href="/post/series/5699796/from/"><img data-src="/img/b.webp"></a>
            <div class="col-9">
              <b><a href="/post/series/5699796/from/" class="text-dark">From (2022)</a></b>
            </div>
          </div>
        </div>
        <div class="header"><h2>عوامل و هنرمندان</h2></div>
        <div class="cast">
          <a href="/post/film/999999/should-be-ignored/">Ignored Cast Movie (2020)</a>
        </div>
      ''';

      final hits = DlRoozProvider.parseSearchHtml(html, origin);
      expect(hits, hasLength(2));
      expect(hits[0].item.id, 'dlrooz:film:5687249');
      expect(hits[0].item.title, 'The Matrix Resurrections');
      expect(hits[0].item.year, 2021);
      expect(hits[0].item.kind, MediaKind.movie);
      expect(hits[1].item.id, 'dlrooz:series:5699796');
      expect(hits[1].item.title, 'From');
      expect(hits[1].item.year, 2022);
      expect(hits[1].item.kind, MediaKind.episode);
    });

    test('parses movie boxes with 3 server variants, STREAM List subtitles, and ignores subscene', () {
      const html = '''
        <a href="https://www.imdb.com/title/tt10838180/">IMDb</a>
        <script>
          var STREAM={"main":[[{"id":"106918","subtitles":[{"id":"126800","lang":"fa","gpt":"0"},{"id":"126246","lang":"en","gpt":"1"}]}]],"subtitle":true};
          SubParentName = "5687249/The%20Matrix%20Resurrections%202021";
        </script>
        <div>
          <button class="col-12 dlbox-color">WEB-DL 2160p UHD HDR زبان اصلی 2:27:54 19.20 GB HBOMax</button>
          <div class="boxtoggle" style="display:none">
            <a href="#" onclick="javascript:lnk='https://danny.robert-altman.com/dln/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/5687249/197918/The.Matrix.Resurrections.2021.2160p.HDR.HEVC.mkv';listLcLNK(lnk, 0);">DL</a>
            <div onclick='javascript:streamSubtitles("main", 0, [0]);'>Sub</div>
            <a href="/subscene/subtitles/the-matrix-resurrections/">Other Subs</a>
            <a href="/dlsub/1/2/fake.zip">Zip</a>
          </div>
        </div>
        <div>
          <button class="col-12 dlbox-color">WEBRip 1080p دو زبانه 2:27:55 2.40 GB KingMovie</button>
          <div class="boxtoggle" style="display:none">
            <a href="#" onclick="javascript:lnk='https://danny.robert-altman.com/dln/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/5687249/200027/The.Matrix.Resurrections.2021.1080p.KIMO.DUBLE.mkv';listLcLNK(lnk, 0);">DL</a>
          </div>
        </div>
        <div>
          <button class="col-12 dlbox-color">Audio صوت دوبله 2:27:55 130 MB</button>
          <div class="boxtoggle" style="display:none">
            <a href="#" onclick="javascript:lnk='https://danny.robert-altman.com/dln/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/5687249/200030/The.Matrix.Resurrections.2021.AUDIO.mka';listLcLNK(lnk, 0);">Audio</a>
          </div>
        </div>
      ''';

      expect(
        DlRoozProvider.parseDetailHtml(
          html,
          origin: origin,
          expectedImdbId: 'tt0000000',
          series: false,
        ),
        isNull,
      );

      final result = DlRoozProvider.parseDetailHtml(
        html,
        origin: origin,
        expectedImdbId: 'tt10838180',
        series: false,
      );
      expect(result, isNotNull);
      expect(result!.specs, hasLength(3));

      final hdr = result.specs[0];
      expect(hdr.quality, '2160p');
      expect(hdr.expectedBytes, 19200000000);
      expect(hdr.label, 'Original\nHDR');
      expect(hdr.cacheKey, 'dlrooz:5687249:197918');
      expect(hdr.serverVariants.map((v) => v.label).toList(), [
        'Germany Server',
        'Netherlands Server',
        'US Server',
      ]);
      expect(hdr.serverVariants.map((v) => v.uri.query).toList(), [
        'lc=',
        'lc=nl',
        'lc=u',
      ]);
      expect(hdr.providerSubtitles, hasLength(2));
      expect(hdr.providerSubtitles[0].language, 'fa');
      expect(hdr.providerSubtitles[0].label, 'Persian');
      expect(hdr.providerSubtitles[0].aiGenerated, isFalse);
      expect(hdr.providerSubtitles[0].providerId, 'dlrooz');
      expect(
        hdr.providerSubtitles[0].uri.path,
        '/json/subtitle/126800/5687249/The%20Matrix%20Resurrections%202021%20Persian.srt',
      );
      expect(hdr.providerSubtitles[1].language, 'en');
      expect(hdr.providerSubtitles[1].label, 'English (AI)');
      expect(hdr.providerSubtitles[1].aiGenerated, isTrue);
      // Subscene links must never appear in providerSubtitles.
      expect(
        hdr.providerSubtitles.any(
          (s) => s.uri.path.contains('subscene') || s.uri.path.contains('dlsub'),
        ),
        isFalse,
      );

      expect(result.specs[1].label, 'Dubbed');
      expect(result.specs[1].providerSubtitles, isEmpty);
      expect(result.specs[2].quality, isNull);
      expect(result.specs[2].label, 'Dub Audio');
      expect(result.specs[2].providerSubtitles, isEmpty);
    });

    test('parses series Map STREAM schema with 0, 1, and 3 subtitles and .mp3 dub audio', () {
      const html = '''
        <a href="https://www.imdb.com/title/tt9813792/">IMDb</a>
        <script>
          var STREAM={
            "main":{
              "1":{
                "1":{"id":"10","subtitles":[{"id":"501","lang":"fa","gpt":"0"}]},
                "2":{"id":"11","subtitles":[{"id":"502","lang":"fa","gpt":"0"},{"id":"503","lang":"en","gpt":"0"},{"id":"504","lang":"ar","gpt":"1"}]},
                "105":{"id":"12","subtitles":[{"id":"505","lang":"en","gpt":"0"}]}
              }
            },
            "dub":{
              "1":{"1":{"id":"20","subtitles":[]}}
            },
            "subtitle":true
          };
          SubParentName = "5699796/From";
        </script>
        <div class="row m-0 w-100 cseason" id="cseason_1">
          <div>
            <button class="col-12 dlbox-color">WEBRip 1080p زبان اصلی 52:27 950 MB Master</button>
            <div class="boxtoggle">
              <a onclick="javascript:lnk='https://danny.robert-altman.com/dln/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/5699796/203448/1/From.S01E01.1080p.mkv';listLcLNK(lnk, 0);">E1</a>
              <a onclick="javascript:lnk='https://danny.robert-altman.com/dln/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/5699796/203448/2/From.S01E02.1080p.mkv';listLcLNK(lnk, 0);">E2</a>
              <a onclick="javascript:lnk='https://danny.robert-altman.com/dln/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/5699796/203448/105/From.S01E105.1080p.mkv';listLcLNK(lnk, 0);">E105</a>
              <div onclick='javascript:streamSubtitles("main", 1, [1,2]);'>Sub</div>
              <a href="/subscene/subtitles/from-first-season/">Ignore</a>
            </div>
          </div>
          <div>
            <button class="col-12 dlbox-color">Audio صوت دوبله 52:35 40 MB</button>
            <div class="boxtoggle">
              <a onclick="javascript:lnk='https://danny.robert-altman.com/dln/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/5699796/267005/2/From.S01E02.Audio.Dubbed.mp3';listLcLNK(lnk, 0);">E2</a>
            </div>
          </div>
        </div>
      ''';

      final ep1 = DlRoozProvider.parseDetailHtml(
        html,
        origin: origin,
        expectedImdbId: 'tt9813792',
        series: true,
        seasonNumber: 1,
        episodeNumber: 1,
      );
      expect(ep1!.specs, hasLength(1));
      expect(ep1.specs[0].providerSubtitles, hasLength(1));
      expect(ep1.specs[0].providerSubtitles[0].label, 'Persian');
      expect(
        ep1.specs[0].providerSubtitles[0].uri.path,
        '/json/subtitle/501/5699796/From%20S01E01%20Persian.srt',
      );

      final ep2 = DlRoozProvider.parseDetailHtml(
        html,
        origin: origin,
        expectedImdbId: 'tt9813792',
        series: true,
        seasonNumber: 1,
        episodeNumber: 2,
      );
      expect(ep2!.specs, hasLength(2));
      expect(ep2.specs[0].providerSubtitles, hasLength(3));
      expect(ep2.specs[0].providerSubtitles.map((s) => s.label).toList(), [
        'Persian',
        'English',
        'Arabic (AI)',
      ]);
      expect(ep2.specs[1].quality, isNull);
      expect(ep2.specs[1].label, 'Dub Audio');
      expect(ep2.specs[1].providerSubtitles, isEmpty);

      final ep105 = DlRoozProvider.parseDetailHtml(
        html,
        origin: origin,
        expectedImdbId: 'tt9813792',
        series: true,
        seasonNumber: 1,
        episodeNumber: 105,
      );
      expect(ep105!.specs, hasLength(1));
      expect(ep105.specs[0].providerSubtitles, hasLength(1));
      expect(
        ep105.specs[0].providerSubtitles[0].uri.path,
        '/json/subtitle/505/5699796/From%20S01E105%20English.srt',
      );
    });
  });

  group('DlRoozAccount', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('dlrooz_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    test('validates HTTPS-only origins cleanly', () {
      expect(
        DlRoozAccount.validateOrigin(Uri.parse('https://danny.robert-altman.com'))
            .origin,
        'https://danny.robert-altman.com',
      );
      expect(
        () => DlRoozAccount.validateOrigin(Uri.parse('http://danny.robert-altman.com')),
        throwsFormatException,
      );
      expect(
        () => DlRoozAccount.validateOrigin(Uri.parse('https://user:pass@danny.robert-altman.com')),
        throwsFormatException,
      );
      expect(
        () => DlRoozAccount.validateOrigin(Uri.parse('https://danny.robert-altman.com/subpath')),
        throwsFormatException,
      );
      expect(
        () => DlRoozAccount.validateOrigin(Uri.parse('https://danny.robert-altman.com?a=1')),
        throwsFormatException,
      );
    });

    test('completes 2-step mobile login, resolves cookie-less CDN redirect, and gates subtitles', () async {
      final sessionFile = File('${tempDir.path}/.dlrooz-session.json');
      var loggedInOnServer = false;
      final recordedRequests = <(String method, Uri uri, Map<String, String> headers)>[];

      final http = _FakeProviderHttp((method, uri, headers, body) async {
        recordedRequests.add((method, uri, headers));
        if (method == 'GET' && uri.path == '/user/login/') {
          return ProviderHttpResponse(
            statusCode: 200,
            contentType: 'text/html',
            setCookies: const ['sf=initialsession; path=/; secure'],
            body: utf8.encode('<form method="post"></form>'),
          );
        }
        if (method == 'POST' && uri.path == '/user/login/') {
          final text = utf8.decode(body ?? const []);
          if (!text.contains('name="mobile"')) {
            return ProviderHttpResponse(
              statusCode: 200,
              contentType: 'text/html',
              body: utf8.encode('''
                <form method="post">
                  <input type="hidden" name="username" value="viewer@example.com">
                  <input type="hidden" name="password" value="pw">
                  <input type="hidden" name="recaptchaPass" value="token123">
                  <input type="text" name="mobile" title="Enter 3203***0912 (no SMS)" placeholder="0912***3203">
                </form>
              '''),
            );
          }
          loggedInOnServer = true;
          return ProviderHttpResponse(
            statusCode: 200,
            contentType: 'text/html',
            setCookies: const ['cf=authtoken; Max-Age=3600; path=/; secure'],
            body: utf8.encode('<div class="alert-success">در حال انتقال ...</div>'),
          );
        }
        if (method == 'GET' && uri.path == '/') {
          return ProviderHttpResponse(
            statusCode: 200,
            contentType: 'text/html',
            body: utf8.encode(
              loggedInOnServer
                  ? '<a href="/user/logout/">خروج</a>'
                  : '<a href="/user/login/">ورود</a>',
            ),
          );
        }
        if (method == 'GET' && uri.path.startsWith('/dln/')) {
          expect(headers['Cookie'], contains('cf=authtoken'));
          return ProviderHttpResponse(
            statusCode: 302,
            location: 'https://iedge4.content-amazon.com/dl/halt-test-v3/hash/file.mkv',
            contentType: 'text/html',
            body: Uint8List(0),
          );
        }
        if (method == 'GET' && uri.path.startsWith('/json/subtitle/')) {
          expect(headers['Cookie'], contains('cf=authtoken'));
          return ProviderHttpResponse(
            statusCode: 200,
            contentType: 'application/x-subrip',
            body: utf8.encode('1\n00:00:01,000 --> 00:00:02,000\nHello\n'),
          );
        }
        return ProviderHttpResponse(statusCode: 404, body: Uint8List(0));
      });

      final account = DlRoozAccount(http: http, sessionFile: sessionFile);

      // Subtitle fetch must fail closed while logged out.
      final foreignSub = ProviderSubtitleSpec(
        id: '1',
        language: 'en',
        label: 'English',
        uri: origin.resolve('/json/subtitle/1/movie%20English.srt'),
        providerId: 'other',
      );
      final dlroozSub = ProviderSubtitleSpec(
        id: '2',
        language: 'en',
        label: 'English',
        uri: origin.resolve('/json/subtitle/2/movie%20English.srt'),
        providerId: 'dlrooz',
      );
      await expectLater(
        () => account.fetchDirectSubtitle(dlroozSub),
        throwsA(isA<ContentSourceFailure>()),
      );

      final challenge = await account.beginLogin(
        username: 'viewer@example.com',
        password: 'pw',
      );
      expect(challenge.placeholder, '0912***3203');
      expect(challenge.maskedHint, contains('no SMS'));

      final error = await account.completeLogin(mobile: '09120003203');
      expect(error, isNull);
      expect(await account.signedIn, isTrue);
      expect(await sessionFile.exists(), isTrue);

      final cdnUri = await account.resolveDownloadRedirect(
        origin.resolve('/dln/abc/1/2/file.mkv?lc=nl'),
      );
      expect(cdnUri.host, 'iedge4.content-amazon.com');

      // Foreign provider subtitle still rejected even when logged in.
      await expectLater(
        () => account.fetchDirectSubtitle(foreignSub),
        throwsA(isA<ContentSourceFailure>()),
      );

      final srtBytes = await account.fetchDirectSubtitle(dlroozSub);
      expect(utf8.decode(srtBytes), contains('Hello'));

      // Changing origin wipes session cookie file.
      var currentOrigin = Uri.parse('https://mirror.robert-altman.com');
      final rotatedAccount = DlRoozAccount(
        http: http,
        sessionFile: sessionFile,
        domain: () => currentOrigin,
      );
      expect(await rotatedAccount.signedIn, isFalse);
      expect(await sessionFile.exists(), isFalse);
    });
  });
}

class _FakeProviderHttp extends ProviderHttp {
  _FakeProviderHttp(this._handler);

  final Future<ProviderHttpResponse> Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    List<int>? body,
  )
  _handler;

  @override
  Future<ProviderHttpResponse> sendWithoutRedirects(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
    int maxBodyBytes = 4 * 1024 * 1024,
    Duration? timeout,
    Duration? idleTimeout,
  }) => _handler(method, uri, headers, body);
}
