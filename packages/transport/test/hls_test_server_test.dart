import 'dart:convert';
import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';
import 'package:transport/src/http/origin_lane.dart';

import 'harness/hls_test_server.dart';

Future<(int, String)> _get(Uri uri) async {
  final client = HttpClient();
  try {
    final r = await (await client.getUrl(uri)).close();
    return (r.statusCode, utf8.decode(await r.expand((c) => c).toList(), allowMalformed: true));
  } finally {
    client.close(force: true);
  }
}

void main() {
  late HlsTestServer server;
  setUp(() async {
    server = await HlsTestServer.start();
    addTearDown(server.close);
  });

  test('master lists 2 variants, a separate audio group and 3 subtitle groups', () async {
    final (code, text) = await _get(server.master);
    expect(code, 200);
    expect('#EXT-X-STREAM-INF'.allMatches(text), hasLength(2));
    expect('TYPE=AUDIO'.allMatches(text), hasLength(1));
    expect('TYPE=SUBTITLES'.allMatches(text), hasLength(3));
    expect(text, contains('AUDIO="a"'));
    expect(text, contains('SUBTITLES="s"'));
  });

  test('every playlist has 600 pieces and each piece is served', () async {
    for (final p in ['/v/720/index.m3u8', '/v/360/index.m3u8', '/a/en.m3u8', '/s/en.m3u8', '/s/fa.m3u8', '/s/de.m3u8']) {
      final (code, text) = await _get(Uri.parse('${server.base}$p'));
      expect(code, 200, reason: p);
      expect('#EXTINF'.allMatches(text), hasLength(600), reason: p);
    }
    expect((await _get(Uri.parse('${server.base}/v/720/p599.ts'))).$1, 200);
    expect((await _get(Uri.parse('${server.base}/v/720/p600.ts'))).$1, 404);
    expect((await _get(Uri.parse('${server.base}/a/p0.aac'))).$1, 200);
    final vtt = await _get(Uri.parse('${server.base}/s/fa/p3.vtt'));
    expect(vtt.$2, startsWith('WEBVTT'));
  });

  test('a piece request takes at least the set delay; counters count per kind', () async {
    server.delay = const Duration(milliseconds: 300);
    final sw = Stopwatch()..start();
    await Future.wait([
      for (var i = 0; i < 3; i++) _get(Uri.parse('${server.base}/v/720/p$i.ts')),
      _get(Uri.parse('${server.base}/a/p0.aac')),
    ]);
    expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(300));
    expect(sw.elapsedMilliseconds, lessThan(900), reason: 'requests wait side by side, not in turn');
    expect(server.total[HlsKind.video], 3);
    expect(server.total[HlsKind.audio], 1);
    expect(server.peak[HlsKind.video], 3);
    expect(server.peak[HlsKind.audio], 1);
    expect(server.inFlight.values.every((v) => v == 0), isTrue);
    expect(server.peakConnections, greaterThanOrEqualTo(2));
  });

  test('HlsProxy relays a playlist and a piece from it', () async {
    server.delay = const Duration(milliseconds: 50);
    final dir = await Directory.systemTemp.createTemp('hls-test-server');
    final source = StreamSourceImpl(logger: MemoryLogger(), cacheDir: dir);
    addTearDown(() async {
      await source.dispose();
      OriginLane.closeAll();
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final handle = await source.open(SourceSpec(kind: SourceKind.hlsUrl, uri: server.master));
    final (code, master) = await _get(handle.playbackUri);
    expect(code, 200);
    final urls = [
      for (final l in master.split('\n'))
        if (l.startsWith('http')) l,
    ];
    expect(urls, isNotEmpty);
    final (pc, playlist) = await _get(Uri.parse(urls.last));
    expect(pc, 200);
    expect('#EXTINF'.allMatches(playlist), hasLength(600));
    final piece = playlist.split('\n').firstWhere((l) => l.startsWith('http'));
    final (sc, _) = await _get(Uri.parse(piece));
    expect(sc, 200);
    expect(server.total[HlsKind.video], 1);
    await handle.dispose();
  });

  group('lanes (H1)', () {
    late StreamHandle handle;
    late List<String> urls;
    Future<List<String>> lines(Uri u) async =>
        (await _get(u)).$2.split('\n').where((l) => l.isNotEmpty).toList();
    List<String> uriOf(List<String> ls) => [
      for (final l in ls)
        if (!l.startsWith('#')) l else ...RegExp(r'URI="([^"]*)"').allMatches(l).map((m) => m[1]!),
    ];

    setUp(() async {
      final dir = await Directory.systemTemp.createTemp('hls-lanes');
      final source = StreamSourceImpl(logger: MemoryLogger(), cacheDir: dir);
      addTearDown(() async {
        await source.dispose();
        OriginLane.closeAll();
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      handle = await source.open(SourceSpec(kind: SourceKind.hlsUrl, uri: server.master));
      urls = uriOf(await lines(handle.playbackUri));
    });

    test('video and audio pieces are fetched side by side', () async {
      final video = uriOf(await lines(Uri.parse(urls.last))).first;
      final audio = uriOf(await lines(Uri.parse(urls.first))).first;
      server.delay = const Duration(milliseconds: 400);
      final sw = Stopwatch()..start();
      await Future.wait([_get(Uri.parse(video)), _get(Uri.parse(audio))]);
      expect(sw.elapsedMilliseconds, lessThan(700), reason: 'one lane would need 2 x 400 ms');
      expect(server.peak[HlsKind.video]! + server.peak[HlsKind.audio]!, greaterThanOrEqualTo(2));
      await handle.dispose();
    });

    test('a playlist is not stuck behind a slow video piece', () async {
      final variant = Uri.parse(urls.last);
      final video = uriOf(await lines(variant)).first;
      server.delay = const Duration(milliseconds: 600);
      final slow = _get(Uri.parse(video));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final sw = Stopwatch()..start();
      await _get(variant);
      expect(sw.elapsedMilliseconds, lessThan(1000), reason: 'a shared lane would wait for the piece first');
      await slow;
      await handle.dispose();
    });

    // Fetches the piece, reads [readBytes] of it, hangs up like mpv after a seek.
    Future<void> dropAfter(Uri piece, int readBytes) async {
      final client = HttpClient();
      final r = await (await client.getUrl(piece)).close();
      var got = 0;
      await for (final c in r) {
        got += c.length;
        if (got >= readBytes) break;
      }
      client.close(force: true);
    }

    Future<List<Uri>> pieces() async =>
        [for (final u in uriOf(await lines(Uri.parse(urls.last)))) Uri.parse(u)];

    test('H2: a dropped piece with much still to come is aborted; the next request does not wait for it', () async {
      final p = await pieces();
      server
        ..videoPieceBytes = 2 * 1024 * 1024
        ..chunkDelay = const Duration(milliseconds: 20); // about 2.5 s for the whole piece
      await dropAfter(p[0], 100 * 1024);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      server.videoPieceBytes = 2048; // the next piece is small; the slow pace stays for the old one
      final sw = Stopwatch()..start();
      final (code, _) = await _get(p[1]);
      expect(code, 200);
      expect(sw.elapsedMilliseconds, lessThan(1000), reason: 'finish-and-discard would take about 2 s more');
      expect(server.videoBytesSent, lessThan(1024 * 1024), reason: 'far from the 2 MiB of the first piece');
      expect(server.clientPorts.length, 2, reason: 'a new origin connection was opened');
      await handle.dispose();
    });

    test('H2: a dropped piece with under 250 KB left is read to its end and the connection is reused', () async {
      final p = await pieces();
      server
        ..videoPieceBytes = 300 * 1024
        ..chunkDelay = const Duration(milliseconds: 10);
      await dropAfter(p[0], 100 * 1024);
      server.videoPieceBytes = 300 * 1024;
      server.chunkDelay = Duration.zero;
      final (code, _) = await _get(p[1]);
      expect(code, 200);
      expect(server.videoBytesSent, 600 * 1024, reason: 'first piece finished and discarded');
      expect(server.clientPorts.length, 1, reason: 'same origin connection');
      await handle.dispose();
    });

    test('H4: up to 6 subtitle pieces are in flight at once; the video lane is not slowed', () async {
      final sub = Uri.parse(urls[1]); // first subtitle playlist (after the audio one)
      final pieces = uriOf(await lines(sub)).take(12).toList();
      server.delay = const Duration(milliseconds: 300);
      final sw = Stopwatch()..start();
      final subs = Future.wait([for (final u in pieces) _get(Uri.parse(u))]);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final video = uriOf(await lines(Uri.parse(urls.last))).first;
      final vsw = Stopwatch()..start();
      await _get(Uri.parse(video));
      expect(vsw.elapsedMilliseconds, lessThan(600), reason: 'own lane: no wait for 12 subtitle pieces');
      await subs;
      expect(server.peak[HlsKind.subtitle], 6);
      expect(sw.elapsedMilliseconds, lessThan(1000), reason: '12 pieces in two rounds of 6, not 12 in turn (3.6 s)');
      await handle.dispose();
    });
  });
}
