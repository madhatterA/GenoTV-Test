import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:contracts/fakes/fake_repositories.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';

const _mib = 1024 * 1024;
const _total = 8 * _mib;

Uint8List _bytes(int start, int count) {
  final out = Uint8List(count);
  for (var i = 0; i < count; i++) {
    out[i] = ((start + i) * 31) & 0xff;
  }
  return out;
}

void main() {
  late Directory cache;
  late HttpServer origin;
  late HttpClient client;
  late FakeTransportStateRepository state;
  // Every request except the open's first (the probe, bytes 0-1048575) is held forever.
  var hangEverything = false;
  // Pause per 64 KiB chunk of every answer except the probe's.
  var slowChunk = Duration.zero;
  final hung = <HttpRequest>[];
  var farRequests = 0;
  // The probe's first bytes are data: 1 MiB, then the rest of the file comes from the origin lane.
  const headBytes = _mib;

  SourceSpec spec() => SourceSpec(
    kind: SourceKind.httpUrl,
    uri: Uri.parse('http://127.0.0.1:${origin.port}/movie.bin'),
  );

  setUp(() async {
    cache = await Directory.systemTemp.createTemp('read-through-');
    addTearDown(() async {
      if (await cache.exists()) await cache.delete(recursive: true);
    });
    state = FakeTransportStateRepository();
    client = HttpClient();
    hangEverything = false;
    slowChunk = Duration.zero;
    hung.clear();
    farRequests = 0;
    origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin.listen((req) async {
      final m = RegExp(r'bytes=(\d+)-(\d*)')
          .firstMatch(req.headers.value('range') ?? '');
      final start = m == null ? 0 : int.parse(m[1]!);
      final probe = m != null && m[1] == '0' && m[2] == '${headBytes - 1}';
      if (start >= 6 * _mib) farRequests++;
      if (hangEverything && !probe) {
        hung.add(req);
        return; // never answer
      }
      final end = m == null || m[2]!.isEmpty
          ? _total - 1
          : int.parse(m[2]!).clamp(start, _total - 1);
      req.response.headers.set('accept-ranges', 'bytes');
      if (m != null) {
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set('content-range', 'bytes $start-$end/$_total');
      }
      req.response.contentLength = end - start + 1;
      if (req.method != 'HEAD') {
        try {
          for (var at = start; at <= end; at += 64 * 1024) {
            req.response.add(_bytes(at, (end - at + 1).clamp(0, 64 * 1024)));
            await req.response.flush();
            if (!probe && slowChunk > Duration.zero) {
              await Future<void>.delayed(slowChunk);
            }
          }
        } on Object {
          // client closed
        }
      }
      await req.response.close().catchError((Object _) => req.response);
    });
  });

  tearDown(() async {
    client.close(force: true);
    for (final r in hung) {
      unawaited(
        r.response.detachSocket().then(
          (s) => s.destroy(),
          onError: (Object _) {},
        ),
      );
    }
    await origin.close(force: true);
  });

  test('watchdog replaces a blocked read at the first missing byte', () async {
    const prefix = 1048576, gap = prefix + 81412, size = gap + 65536;
    final fixture = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => fixture.close(force: true));
    final requests = <int>[];
    fixture.listen((req) async {
      final match = RegExp(r'bytes=(\d+)-(\d+)')
          .firstMatch(req.headers.value('range')!)!;
      final start = int.parse(match[1]!), end = int.parse(match[2]!);
      requests.add(start);
      req.response.statusCode = 206;
      req.response.headers.set('content-range', 'bytes $start-$end/$size');
      req.response.contentLength = end - start + 1;
      if (requests.length == 1) {
        req.response.add(_bytes(start, gap - start));
        await req.response.flush();
        return;
      }
      req.response.add(_bytes(start, end - start + 1));
      await req.response.close().catchError((Object _) => req.response);
    });
    final log = MemoryLogger();
    final backend = Aria2FfiBackend(logger: log);
    addTearDown(backend.stop);
    final file = File('${cache.path}/recovery');
    final id = await backend.addDownload(
      SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('http://127.0.0.1:${fixture.port}/fixture'),
      ),
      file.path,
      totalBytes: size,
      head: _bytes(0, prefix),
    );
    addTearDown(() => backend.remove(id));
    final source = HttpSparseSource(
      file: file,
      totalBytes: size,
      backend: backend,
      jobId: id,
      logger: log,
      available: (await backend.status(id)).available,
      readThroughDelay: Duration.zero,
      stallTimeout: const Duration(milliseconds: 450),
    )..startMonitoring();
    addTearDown(source.dispose);
    final waiting = source.waitFor(ByteRange(prefix, size - 1));
    try {
      await waiting.timeout(const Duration(seconds: 3));
      expect(requests.first, prefix);
      expect(requests[1], gap);
      expect(
        log.records.where((r) => r.message == 'read-through started at $gap'),
        hasLength(1),
      );
      expect(await file.readAsBytes(), _bytes(0, size));
      expect(source.stall, isNull);
    } finally {
      waiting.ignore();
    }
  });

  test('the probe\'s first bytes are served at once while the rest of the origin never answers', () async {
    hangEverything = true;
    final source = StreamSourceImpl(
      logger: MemoryLogger(),
      cacheDir: cache,
      state: state,
    );
    addTearDown(source.dispose);
    final handle = await source.open(spec());
    final clock = Stopwatch()..start();
    final req = await client.getUrl(handle.playbackUri);
    req.headers.set('range', 'bytes=0-65535');
    final res = await req.close();
    final got = <int>[];
    int? firstAt;
    await for (final c in res.timeout(const Duration(seconds: 5))) {
      firstAt ??= clock.elapsedMilliseconds;
      got.addAll(c);
    }
    expect(firstAt, lessThan(1000));
    expect(got, _bytes(0, 65536));
    await handle.dispose();
    await source.dispose();
  }, timeout: const Timeout(Duration(seconds: 30)));

  test(
    'a far seek is not held up by the download still filling the old position',
    () async {
      slowChunk = const Duration(milliseconds: 50);
      final source = StreamSourceImpl(
        logger: MemoryLogger(),
        cacheDir: cache,
        state: state,
      );
      addTearDown(source.dispose);
      final handle = await source.open(spec());
      // Reader A streams from the start and keeps bytes arriving at the old position.
      final a = await client.getUrl(handle.playbackUri);
      a.headers.set('range', 'bytes=0-${_total - 1}');
      final aRes = await a.close();
      final aDone = aRes.drain<void>().catchError((Object _) {});
      await Future<void>.delayed(const Duration(milliseconds: 500));
      // The player seeks to 75%: its bytes must come from a read-through there, not after A reaches it.
      const far = 6 * _mib;
      final clock = Stopwatch()..start();
      final b = await client.getUrl(handle.playbackUri);
      b.headers.set('range', 'bytes=$far-${far + 65535}');
      final bRes = await b.close();
      final got = <int>[];
      int? firstAt;
      await for (final c in bRes.timeout(const Duration(seconds: 10))) {
        firstAt ??= clock.elapsedMilliseconds;
        got.addAll(c);
      }
      expect(got, _bytes(far, 65536));
      expect(
        firstAt,
        lessThan(2500),
        reason: 'old-position bytes must not keep the stall clock reset',
      );
      await handle.dispose();
      await aDone;
      await source.dispose();
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );

  test('a half-open origin reports the source as stalled (unreachable) before it fails', () async {
    hangEverything = true;
    final source = StreamSourceImpl(
      logger: MemoryLogger(),
      cacheDir: cache,
      state: state,
      stallTimeout: const Duration(milliseconds: 500),
    );
    addTearDown(source.dispose);
    final handle = await source.open(spec());
    final stalled = handle.status.firstWhere(
      (s) => s.state == SourceState.stalled,
    );
    final req = await client.getUrl(handle.playbackUri);
    req.headers.set('range', 'bytes=${2 * _mib}-${2 * _mib + 65535}');
    final pending = req
        .close()
        .then((r) => r.drain<void>())
        .catchError((Object _) {});
    final status = await stalled.timeout(const Duration(seconds: 10));
    expect(status.failure, isA<TransportFailure>());
    expect(status.failure!.code, 'transport.http.unreachable');
    await handle.dispose();
    await source.dispose();
    await pending;
  }, timeout: const Timeout(Duration(seconds: 30)));

  test(
    'a stalled origin restarts three times, then the read fails with an error',
    () async {
      hangEverything = true;
      final logger = MemoryLogger();
      final source = StreamSourceImpl(
        logger: logger,
        cacheDir: cache,
        state: state,
        stallTimeout: const Duration(milliseconds: 500),
      );
      addTearDown(source.dispose);
      final handle = await source.open(spec());
      var received = 0;
      try {
        final req = await client.getUrl(handle.playbackUri);
        req.headers.set('range', 'bytes=${2 * _mib}-${2 * _mib + 65535}');
        final res = await req.close();
        await for (final c in res.timeout(const Duration(seconds: 20))) {
          received += c.length;
        }
      } on HttpException {
        // the server aborts the connection once the stream has failed
      }
      expect(received, lessThan(65536));
      final status = await handle.status
          .firstWhere((s) => s.state == SourceState.failed)
          .timeout(const Duration(seconds: 5));
      expect(status.failure, isA<TransportFailure>());
      expect(
        logger.records.where((r) => r.message.contains('restart')).length,
        greaterThanOrEqualTo(3),
      );
      await handle.dispose();
      await source.dispose();
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test(
    'sequential reads outside the aria2 window share one read-through request',
    () async {
      final source = StreamSourceImpl(
        logger: MemoryLogger(),
        cacheDir: cache,
        state: state,
      );
      addTearDown(source.dispose);
      final handle = await source.open(spec());
      // The index of a big file sits far from aria2's window: mpv reads it in small steps.
      const far = 6 * _mib;
      for (var i = 0; i < 8; i++) {
        final at = far + i * 64 * 1024;
        final req = await client.getUrl(handle.playbackUri);
        req.headers.set('range', 'bytes=$at-${at + 65535}');
        final got = <int>[];
        await for (final c in (await req.close()).timeout(
          const Duration(seconds: 10),
        )) {
          got.addAll(c);
        }
        expect(got, _bytes(at, 65536));
      }
      // The lane serves the whole run of small reads from a few bounded pieces, not one request per read.
      expect(farRequests, lessThanOrEqualTo(2));
      await handle.dispose();
      await source.dispose();
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );
}
