import 'dart:async';
import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/hls_start.dart';
import 'package:video_player/hls_subtitles.dart';

String _seg(String map, String cues) => 'WEBVTT\n${map.isEmpty ? '' : 'X-TIMESTAMP-MAP=$map\n'}\n$cues';

void main() {
  test('segments join into one header and the cues in order, each once', () {
    final text = joinWebVtt([
      _seg('MPEGTS:900000,LOCAL:00:00:00.000', '1\n00:00:00.008 --> 00:00:00.992 align:start\nBip!\n\n2\n00:00:05.000 --> 00:00:07.000\nspans\n'),
      _seg('MPEGTS:900000,LOCAL:00:00:00.000', '2\n00:00:05.000 --> 00:00:07.000\nspans\n\n3\n00:00:07.500 --> 01:00:08.000\nBop\nline two\n'),
    ]);
    expect(text, '''WEBVTT

00:00:00.008 --> 00:00:00.992 align:start
Bip!

00:00:05.000 --> 00:00:07.000
spans

00:00:07.500 --> 01:00:08.000
Bop
line two
''');
  });

  test('X-TIMESTAMP-MAP of a later segment is applied relative to the first segment', () {
    final text = joinWebVtt([
      _seg('MPEGTS:900000,LOCAL:00:00:00.000', '00:00:01.000 --> 00:00:02.000\na\n'),
      // 6 s of media (540000 ticks) later, cue times restart from 0 in LOCAL time.
      _seg('LOCAL:00:00:00.000,MPEGTS:1440000', '00:00:01.000 --> 00:00:02.000\nb\n'),
      _seg('', '00:00:20.000 --> 00:00:21.000\nno map\n'),
    ]);
    expect(text, contains('00:00:01.000 --> 00:00:02.000\na'));
    expect(text, contains('00:00:07.000 --> 00:00:08.000\nb'));
    expect(text, contains('00:00:20.000 --> 00:00:21.000\nno map'));
  });

  test('segment URIs resolve against the playlist', () {
    expect(
      hlsSegmentUris('#EXTM3U\n#EXTINF:6,\t\nf0.webvtt\n#EXTINF:6,\nhttp://x/abs.vtt\n#EXT-X-ENDLIST\n', Uri.parse('http://h/s/p.m3u8')),
      [Uri.parse('http://h/s/f0.webvtt'), Uri.parse('http://x/abs.vtt')],
    );
  });

  group('downloadHlsSubtitle', () {
    late HttpServer server;
    late Directory dir;
    var active = 0;
    var peak = 0;

    setUp(() async {
      active = peak = 0;
      dir = await Directory.systemTemp.createTemp('hls-subs-test');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        active++;
        if (active > peak) peak = active;
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final path = req.uri.path;
        if (path == '/p.m3u8') {
          req.response.write('#EXTM3U\n${List.generate(20, (i) => '#EXTINF:6,\nf$i.vtt\n').join()}#EXT-X-ENDLIST\n');
        } else if (path == '/bad.m3u8') {
          req.response.statusCode = HttpStatus.notFound;
        } else {
          final i = int.parse(RegExp(r'f(\d+)').firstMatch(path)![1]!);
          req.response.write(_seg('MPEGTS:900000,LOCAL:00:00:00.000', '$i\n00:${i.toString().padLeft(2, '0')}:00.000 --> 00:${i.toString().padLeft(2, '0')}:01.000\ncue $i\n'));
        }
        active--;
        await req.response.close();
      });
    });
    tearDown(() => server.close(force: true));

    HlsRendition rendition(String path) => HlsRendition(uri: Uri.parse('http://127.0.0.1:${server.port}$path'), name: 'English');

    test('fetches the segments up to 6 at a time and writes one ordered .vtt', () async {
      final file = (await downloadHlsSubtitle(rendition('/p.m3u8'), dir: dir))!;
      final text = file.readAsStringSync();
      expect('WEBVTT'.allMatches(text), hasLength(1));
      expect('-->'.allMatches(text), hasLength(20));
      expect(text.indexOf('cue 2\n'), lessThan(text.indexOf('cue 10\n')));
      expect(peak, inInclusiveRange(2, 6));
    });

    test('a refused playlist throws (the session only warns)', () async {
      await expectLater(downloadHlsSubtitle(rendition('/bad.m3u8'), dir: dir), throwsA(isA<HttpException>()));
    });
  });

  group('subtitle loading order (H4)', () {
    HlsRendition r(String lang, {bool isDefault = false}) =>
        HlsRendition(uri: Uri.parse('http://h/$lang.m3u8'), name: lang, language: lang, isDefault: isDefault);
    final fa = playerLanguages.firstWhere((l) => l.code == 'fa');

    test('preferred language first, then the stream default, then the rest in playlist order', () {
      final out = orderHlsSubtitles([r('en'), r('de', isDefault: true), r('per'), r('fr')], preferred: fa);
      expect(out.map((e) => e.language), ['per', 'de', 'en', 'fr']);
    });

    test('no preferred language: default first; nothing marked: playlist order', () {
      expect(orderHlsSubtitles([r('en'), r('de', isDefault: true)]).map((e) => e.language), ['de', 'en']);
      expect(orderHlsSubtitles([r('en'), r('de')]).map((e) => e.language), ['en', 'de']);
    });

    test('the other languages start only after the buffer signal', () async {
      final started = <String>[];
      final buffer = Completer<void>();
      final done = loadHlsSubtitlesInOrder(
        [r('fa'), r('en'), r('de')],
        load: (x) async => started.add(x.language!),
        bufferReady: () => buffer.future,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(started, ['fa'], reason: 'en and de wait for 30 s of buffer');
      buffer.complete();
      await done;
      expect(started, ['fa', 'en', 'de']);
    });

    test('cancelled after the signal: the rest never start', () async {
      final started = <String>[];
      await loadHlsSubtitlesInOrder(
        [r('fa'), r('en')],
        load: (x) async => started.add(x.language!),
        bufferReady: () async {},
        cancelled: () => started.isNotEmpty,
      );
      expect(started, ['fa']);
    });
  });
}
