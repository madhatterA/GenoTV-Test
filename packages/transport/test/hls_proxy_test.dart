import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';
import 'package:transport/src/http/origin_lane.dart';
import 'package:transport/src/server/hls_proxy.dart' show HlsProxy;

/// Counts accepted TCP connections.
class _CountingSocket extends Stream<Socket> implements ServerSocket {
  _CountingSocket(this.inner, this.onAccept);
  final ServerSocket inner;
  final void Function() onAccept;

  @override
  StreamSubscription<Socket> listen(
    void Function(Socket)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => inner.listen(
    (s) {
      onAccept();
      onData?.call(s);
    },
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  int get port => inner.port;
  @override
  InternetAddress get address => inner.address;
  @override
  Future<ServerSocket> close() => inner.close();
}

class _Origin {
  int connections = 0;
  int active = 0;
  int peak = 0;
  int liveReads = 0;
  final List<String> paths = [];
  final Map<String, String?> ranges = {};
  late final HttpServer server;
  String get base => 'http://127.0.0.1:${server.port}';

  static List<int> body(String path) => path == '/huge0.ts'
      ? Uint8List(128 * 1024 * 1024) // more than any socket buffer holds
      : List<int>.generate(path == '/hls/seg1.ts' ? 40000 : 2000, (i) => (path.hashCode + i * 7) & 0xff);

  String? playlist(String path) {
    switch (path) {
      case '/hls/master.m3u8':
        return '#EXTM3U\n'
            '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="en",URI="$base/aud/en.m3u8"\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=1000,AUDIO="a"\nv/index.m3u8\n';
      case '/hls/v/index.m3u8':
        return '#EXTM3U\n#EXT-X-MAP:URI="init.mp4"\n'
            '#EXT-X-KEY:METHOD=AES-128,URI="key.bin",IV=0x01\n'
            '#EXTINF:1,\nseg0.ts\n#EXTINF:1,\n../seg1.ts\n'
            '#EXTINF:1,\n$base/abs/seg2.ts\n'
            '#EXT-X-BYTERANGE:100@100\n#EXTINF:1,\nbig.ts\n'
            '#EXT-X-BYTERANGE:100\n#EXTINF:1,\nbig.ts\n#EXT-X-ENDLIST\n';
      case '/aud/en.m3u8':
        return '#EXTM3U\n#EXTINF:1,\na0.aac\n#EXT-X-ENDLIST\n';
      case '/subs/master.m3u8':
        return '#EXTM3U\n'
            '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="en",URI="sub/en.m3u8"\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=1000,SUBTITLES="s"\nvid.m3u8\n';
      case '/subs/sub/en.m3u8':
        return '#EXTM3U\n#EXTINF:1,\nslow.vtt\n#EXT-X-ENDLIST\n';
      case '/subs/vid.m3u8':
        return '#EXTM3U\n#EXTINF:1,\nfast.ts\n#EXT-X-ENDLIST\n';
      case '/huge.m3u8':
        return '#EXTM3U\n#EXTINF:1,\nhuge0.ts\n#EXTINF:1,\nsmall.ts\n#EXT-X-ENDLIST\n';
      case '/final/dir/pl.m3u8':
        return '#EXTM3U\n#EXTINF:1,\nrel.ts\n#EXT-X-ENDLIST\n';
      case '/rotating.m3u8':
        liveReads++;
        return '#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:$liveReads\n#EXTINF:1,\nl$liveReads.ts\n'
            '#EXT-X-DISCONTINUITY\n#EXTINF:1,\nl${liveReads + 1}.ts\n';
      case '/live.m3u8':
        liveReads++;
        return '#EXTM3U\n${List.generate(liveReads, (i) => '#EXTINF:1,\nl$i.ts\n').join()}';
    }
    return null;
  }

  static Future<_Origin> start() async {
    final origin = _Origin();
    final socket = _CountingSocket(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
      () => origin.connections++,
    );
    origin.server = HttpServer.listenOn(socket);
    origin.server.listen((req) async {
      origin.active++;
      origin.peak = max(origin.peak, origin.active);
      final path = req.uri.path;
      origin.paths.add(path);
      origin.ranges[path] = req.headers.value('range');
      final res = req.response;
      try {
        if (path == '/r/pl.m3u8') {
          res.statusCode = HttpStatus.found;
          res.headers.set('location', '/final/dir/pl.m3u8');
        } else if (path == '/subs/sub/slow.vtt') {
          await Future<void>.delayed(const Duration(seconds: 4));
          res.contentLength = 10;
          res.add(List.filled(10, 1));
        } else if (path == '/oversized.m3u8') {
          res.headers.set('content-encoding', 'gzip');
          res.add(gzip.encode(List.filled(1024 * 1024 + 1, 32)));
        } else if (path == '/hls/v/key.bin') {
          res.statusCode = HttpStatus.notFound;
        } else {
          final text = origin.playlist(path);
          final data = text != null ? utf8.encode(text) : body(path);
          final range = RegExp(r'bytes=(\d+)-(\d+)')
              .firstMatch(req.headers.value('range') ?? '');
          if (range != null) {
            final a = int.parse(range[1]!);
            final b = int.parse(range[2]!);
            res.statusCode = HttpStatus.partialContent;
            res.headers.set('content-range', 'bytes $a-$b/${data.length}');
            res.contentLength = b - a + 1;
            res.add(data.sublist(a, b + 1));
          } else {
            res.contentLength = data.length;
            res.add(data);
          }
        }
        await res.close();
      } finally {
        origin.active--;
      }
    });
    return origin;
  }
}

Future<(int, List<int>)> _get(Uri uri) async {
  final client = HttpClient();
  try {
    final response = await (await client.getUrl(uri)).close();
    final out = <int>[];
    await for (final chunk in response) {
      out.addAll(chunk);
    }
    return (response.statusCode, out);
  } finally {
    client.close(force: true);
  }
}

Future<List<String>> _lines(Uri uri) async => utf8
    .decode((await _get(uri)).$2)
    .split('\n')
    .where((l) => l.isNotEmpty)
    .toList();

List<String> _uris(List<String> lines) => [
  for (final l in lines)
    if (!l.startsWith('#'))
      l
    else
      ...RegExp(r'URI="([^"]*)"').allMatches(l).map((m) => m[1]!),
];

void main() {
  late _Origin origin;
  late StreamSourceImpl source;
  late MemoryLogger logger;

  setUp(() async {
    origin = await _Origin.start();
    final dir = await Directory.systemTemp.createTemp('hls-proxy-test');
    logger = MemoryLogger();
    source = StreamSourceImpl(logger: logger, cacheDir: dir);
    addTearDown(() async {
      await source.dispose();
      OriginLane.closeAll();
      await origin.server.close(force: true);
      if (await dir.exists()) await dir.delete(recursive: true);
    });
  });

  Future<StreamHandle> open(
    String path, {
    Map<String, String> headers = const {},
  }) => source.open(
    SourceSpec(
      kind: SourceKind.hlsUrl,
      uri: Uri.parse('${origin.base}$path'),
      headers: headers,
    ),
  );

  test('master, variant and every file go through one connection per kind, all URLs loopback', () async {
    final handle = await open('/hls/master.m3u8');
    final proxy = handle.playbackUri;
    expect(proxy.host, '127.0.0.1');
    expect(proxy.port, isNot(origin.server.port));
    final master = _uris(await _lines(proxy));
    expect(master, hasLength(2));
    expect(
      master.every((u) => u.startsWith('http://127.0.0.1:${proxy.port}/hls/')),
      isTrue,
    );
    final variant = _uris(await _lines(Uri.parse(master.last)));
    expect(
      variant.every((u) => u.startsWith('http://127.0.0.1:${proxy.port}/hls/')),
      isTrue,
    );
    // mpv fetches several files at once: each kind (playlists, video) has its own lane, one answer at a time.
    final bodies = await Future.wait([
      for (final u in [...variant, master.first]) _get(Uri.parse(u)),
    ]);
    expect(origin.connections, 2, reason: 'playlists lane + video lane');
    expect(origin.peak, lessThanOrEqualTo(2));
    expect(OriginLane.inFlightFor(Uri.parse(origin.base)), 0);
    expect(
      bodies.where((b) => b.$1 == 502),
      hasLength(1),
      reason: 'only key.bin is 404',
    );
    expect(bodies.where((b) => b.$1 == 200), hasLength(bodies.length - 1));
    expect(
      origin.paths,
      containsAll(['/hls/v/init.mp4', '/hls/seg1.ts', '/abs/seg2.ts']),
    );
    await handle.dispose();
    await handle.dispose();
  });

  test('segments are the origin bytes; relative, absolute and redirected URIs resolve', () async {
    final handle = await open('/hls/master.m3u8');
    final variant = _uris(
      await _lines(Uri.parse(_uris(await _lines(handle.playbackUri)).last)),
    );
    // init, key, seg0, ../seg1, absolute seg2, two byte ranges of big.ts
    final seg1 = await _get(Uri.parse(variant[3]));
    expect(seg1.$2, _Origin.body('/hls/seg1.ts'));
    final seg2 = await _get(Uri.parse(variant[4]));
    expect(seg2.$2, _Origin.body('/abs/seg2.ts'));
    await handle.dispose();

    final redirected = await open('/r/pl.m3u8');
    final rel = _uris(await _lines(redirected.playbackUri)).single;
    expect((await _get(Uri.parse(rel))).$2, _Origin.body('/final/dir/rel.ts'));
    expect(origin.connections, 3, reason: 'first handle: playlists + video; redirected handle opens its playlists lane again');
    await redirected.dispose();
  });

  test('#EXT-X-BYTERANGE is sent to the origin as a Range header and removed from the playlist', () async {
    final handle = await open('/hls/master.m3u8');
    final text = (await _lines(
      Uri.parse(_uris(await _lines(handle.playbackUri)).last),
    ));
    expect(text.any((l) => l.contains('BYTERANGE')), isFalse);
    final uris = _uris(text);
    final first = await _get(Uri.parse(uris[5]));
    expect(origin.ranges['/hls/v/big.ts'], 'bytes=100-199');
    expect(first.$2, _Origin.body('/hls/v/big.ts').sublist(100, 200));
    final second = await _get(Uri.parse(uris[6]));
    expect(origin.ranges['/hls/v/big.ts'], 'bytes=200-299');
    expect(second.$2, _Origin.body('/hls/v/big.ts').sublist(200, 300));
    await handle.dispose();
  });

  test('a live playlist re-read returns the new segment list', () async {
    final handle = await open('/live.m3u8');
    expect(_uris(await _lines(handle.playbackUri)), hasLength(1));
    expect(_uris(await _lines(handle.playbackUri)), hasLength(2));
    await handle.dispose();
  });

  test('HLS rotation expires stale URLs while keeping the overlapping boundary', () async {
    final handle = await open('/rotating.m3u8');
    var files = _uris(await _lines(handle.playbackUri));
    for (var i = 0; i < 6; i++) {
      final refreshed = await _lines(handle.playbackUri);
      expect(refreshed, contains('#EXT-X-DISCONTINUITY'));
      final next = _uris(refreshed);
      expect(next.first, files.last);
      expect((await _get(Uri.parse(files.first))).$1, 404);
      expect((await _get(Uri.parse(next.first))).$2, _Origin.body('/l${i + 2}.ts'));
      files = next;
    }
    await handle.dispose();
  });

  test('HLS reserves once, then releases with the final reader', () async {
    final grants = PlaybackLedger();
    await source.dispose();
    source = StreamSourceImpl(logger: logger, cacheDir: source.cacheDir, playbackGrants: grants);
    final first = await open('/live.m3u8');
    final charged = grants.promisedRam;
    expect(charged, greaterThan(0));
    expect(grants.promisedDisk, 0);
    final second = await open('/live.m3u8');
    expect(grants.promisedRam, charged);
    await first.dispose();
    expect(grants.promisedRam, charged);
    await second.dispose();
    expect(grants.promisedRam, 0);
  });

  test('HLS refuses a compressed playlist over the decoded limit', () async {
    final handle = await open('/oversized.m3u8');
    expect((await _get(handle.playbackUri)).$1, 502);
    await handle.dispose();
  });

  test('HLS refuses measured exhaustion before the first request', () async {
    final grants = PlaybackLedger();
    await source.dispose();
    source = StreamSourceImpl(
      logger: logger,
      cacheDir: source.cacheDir,
      playbackGrants: grants,
      residentBytes: () => 1 << 60,
    );
    await expectLater(open('/live.m3u8'), throwsA(isA<TransportFailure>()));
    expect(grants.promisedRam, 0);
    expect(origin.paths, isEmpty);
  });

  test('HLS keeps RAM charged while an active segment finishes', () async {
    final grants = PlaybackLedger()..reportPressure();
    await source.dispose();
    source = StreamSourceImpl(logger: logger, cacheDir: source.cacheDir, playbackGrants: grants);
    final handle = await open('/huge.m3u8');
    final files = _uris(await _lines(handle.playbackUri));
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final response = await (await client.getUrl(Uri.parse(files.first))).close();
    await handle.dispose();
    expect(grants.promisedRam, inInclusiveRange(HlsProxy.minimumRam, 36 * 1024 * 1024));
    expect(await response.fold<int>(0, (n, chunk) => n + chunk.length), 128 * 1024 * 1024);
    await source.dispose();
    expect(grants.promisedRam, 0);
  });

  test('a failing key answers 502 and its URL is never logged', () async {
    final handle = await open('/hls/master.m3u8');
    final variant = _uris(
      await _lines(Uri.parse(_uris(await _lines(handle.playbackUri)).last)),
    );
    final key = await _get(Uri.parse(variant[1]));
    expect(key.$1, 502);
    final logged = logger.records
        .map((r) => '${r.message} ${r.error}')
        .join('\n');
    expect(logged, isNot(contains('key.bin')));
    await handle.dispose();
  });

  test('the origin refusal is named with its host and status, never the loopback relay', () async {
    final handle = await open('/hls/master.m3u8');
    expect((handle as OriginFailureSource).lastOriginFailure, isNull);
    final variant = _uris(
      await _lines(Uri.parse(_uris(await _lines(handle.playbackUri)).last)),
    );
    expect((await _get(Uri.parse(variant[1]))).$1, 502);
    final note = (handle as OriginFailureSource).lastOriginFailure;
    expect(note, '127.0.0.1 answered HTTP 404');
    expect(note, isNot(contains('key.bin')));
    await handle.dispose();
  });

  test('a finished media file is one throughput sample; a small file and a playlist are none', () async {
    final handle = await open('/hls/master.m3u8');
    final source = handle as HlsThroughputSource;
    expect(source.loading, isNull);
    final samples = <HlsSample>[];
    final sub = source.samples.listen(samples.add);
    final variant = _uris(await _lines(Uri.parse(_uris(await _lines(handle.playbackUri)).last)));
    await _get(Uri.parse(variant.firstWhere((u) => u.contains('seg0'))));
    expect(samples, isEmpty);
    await _get(Uri.parse(variant.firstWhere((u) => u.contains('seg1'))));
    expect(samples, hasLength(1));
    expect(samples.single.bytes, 40000);
    expect(samples.single.duration, greaterThan(Duration.zero));
    expect(samples.single.firstByte, lessThanOrEqualTo(samples.single.duration));
    expect(source.loading, isNull);
    await sub.cancel();
    await handle.dispose();
  });

  test('a client that stops reading holds at most 32 MB in the relay; other lanes go on; the next file follows once it reads', () async {
    final handle = await open('/huge.m3u8');
    final files = _uris(await _lines(handle.playbackUri));
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final response = await (await client.getUrl(Uri.parse(files[0]))).close();
    final first = Completer<void>();
    final sub = response.listen((_) {
      if (!first.isCompleted) first.complete();
    });
    await first.future;
    sub.pause(); // mpv stops reading the 128 MB file
    await Future<void>.delayed(const Duration(seconds: 1));
    final loaded = (handle as HlsThroughputSource).loading!.loaded;
    expect(loaded, lessThan(HlsProxy.maxBufferedAnswer + 16 * 1024 * 1024), reason: 'cap plus socket buffers');
    expect(loaded, greaterThanOrEqualTo(HlsProxy.maxBufferedAnswer));
    // A playlist (its own lane) is not held up.
    expect((await _get(handle.playbackUri).timeout(const Duration(seconds: 5))).$1, 200);
    final next = _get(Uri.parse(files[1]));
    sub.resume();
    final (status, bytes) = await next.timeout(const Duration(seconds: 30));
    expect((status, bytes.length), (200, 2000));
    await sub.cancel();
    await handle.dispose();
  });

  test('a finished playlist is fetched once for the life of the stream; a live one every time', () async {
    final handle = await open('/hls/master.m3u8');
    final variant = Uri.parse(_uris(await _lines(handle.playbackUri)).last);
    final a = await _lines(variant);
    final b = await _lines(variant);
    expect(b, a);
    expect(origin.paths.where((p) => p == '/hls/v/index.m3u8'), hasLength(1));
    final live = await open('/live.m3u8');
    await _lines(live.playbackUri);
    await _lines(live.playbackUri);
    expect(origin.paths.where((p) => p == '/live.m3u8'), hasLength(2));
    await handle.dispose();
    await live.dispose();
  });

  test('a slow subtitle segment does not delay a video segment (subtitles have their own origin connection)', () async {
    final handle = await open('/subs/master.m3u8');
    final master = await _lines(handle.playbackUri);
    final sub = _uris(await _lines(Uri.parse(_uris(master).first)));
    final video = _uris(await _lines(Uri.parse(_uris(master).last)));
    final slow = _get(Uri.parse(sub.single));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final (status, bytes) = await _get(Uri.parse(video.single)).timeout(const Duration(seconds: 2));
    expect((status, bytes.isNotEmpty), (200, true));
    expect((await slow).$1, 200);
    await handle.dispose();
  });

  test('a disposed handle forgets its URLs', () async {
    final handle = await open('/hls/master.m3u8');
    final uri = handle.playbackUri;
    await handle.dispose();
    expect((await _get(uri)).$1, 404);
    expect(() => handle.playbackUri, throwsStateError);
  });
}
