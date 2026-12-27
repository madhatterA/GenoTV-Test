import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:contracts/fakes/fake_repositories.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/cache_budget.dart';
import 'package:transport/src/cache/cache_governor.dart';
import 'package:transport/src/open_timing.dart';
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
  // Every request except the open's first (the probe, bytes 0-131071) is held forever.
  var hangEverything = false;
  // Pause per 64 KiB chunk of every answer except the probe's.
  var slowChunk = Duration.zero;
  final hung = <HttpRequest>[];
  var farRequests = 0;
  // The probe's first bytes are data: 128 KiB, then the rest of the file comes from the origin lane.
  const headBytes = RangeSupportProbe.defaultHeadBytes;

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

  test(
    'boundedTransfers read-through streams continuously up to active ahead window',
    () async {
      const size = 12 * _mib;
      const windowEnd = 6 * _mib - 1;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requestedRanges = <(int, int)>[];
      server.listen((req) async {
        final match = RegExp(r'bytes=(\d+)-(\d+)')
            .firstMatch(req.headers.value('range') ?? '');
        final start = match == null ? 0 : int.parse(match[1]!);
        final end = match == null
            ? size - 1
            : int.parse(match[2]!).clamp(start, size - 1);
        requestedRanges.add((start, end));
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set('accept-ranges', 'bytes');
        req.response.headers.set('content-range', 'bytes $start-$end/$size');
        req.response.contentLength = end - start + 1;
        for (var at = start; at <= end; at += 64 * 1024) {
          req.response.add(_bytes(at, (end - at + 1).clamp(0, 64 * 1024)));
        }
        await req.response.close().catchError((Object _) => req.response);
      });
      final log = MemoryLogger();
      final backend = Aria2FfiBackend(
        logger: log,
        boundedTransfers: true,
        stopSpeculativeReads: () => true,
      );
      addTearDown(backend.stop);
      final file = File('${cache.path}/bounded-through');
      final id = await backend.addDownload(
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('http://127.0.0.1:${server.port}/bounded.bin'),
        ),
        file.path,
        totalBytes: size,
        initialWindow: ByteRange(0, windowEnd),
        head: _bytes(0, _mib),
      );
      addTearDown(() => backend.remove(id));
      // Pause aria2 window so only read-through delivers 1 MiB..6 MiB.
      await backend.changeWindow(
        id,
        ByteRange(0, windowEnd),
        updateAhead: true,
      );
      await backend.readThrough(id, _mib);
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!(await backend.status(id)).available
              .containsRange(ByteRange(_mib, windowEnd)) &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final status = await backend.status(id);
      expect(
        status.available.containsRange(ByteRange(_mib, windowEnd)),
        isTrue,
        reason: 'single bounded read-through must fill up to active ahead window, not stop at 1 MiB',
      );
      expect(
        log.records.where((r) => r.message.startsWith('read-through started')),
        hasLength(1),
      );
      expect(
        requestedRanges.every((r) => r.$2 <= windowEnd),
        isTrue,
        reason: 'bounded read-through must honor cache window upper bound: $requestedRanges',
      );
    },
  );

  test(
    'HttpSparseSource avoids 1s cooldown stall when prior read-through advances cleanly',
    () async {
      final file = File('${cache.path}/no-cooldown.partial');
      await file.writeAsBytes(Uint8List(4 * _mib));
      final backend = _SteppingThroughBackend();
      final source = HttpSparseSource(
        file: file,
        totalBytes: 4 * _mib,
        backend: backend,
        jobId: 'job-1',
        readThroughDelay: Duration.zero,
        stallTimeout: const Duration(seconds: 5),
      )..startMonitoring();
      addTearDown(source.dispose);

      final clock = Stopwatch()..start();
      await source.waitFor(ByteRange(0, 2 * _mib - 1)).timeout(
        const Duration(seconds: 2),
      );
      expect(backend.readThroughOffsets, [0, _mib]);
      expect(
        clock.elapsedMilliseconds,
        lessThan(600),
        reason: 'must not stall on 1s _sinceThrough cooldown after clean read-through progress',
      );
    },
  );

  test(
    'CacheGovernor re-anchors head promptly when stream seek diverges from seek hint',
    () async {
      const total = 200 * _mib;
      final dir = await Directory.systemTemp.createTemp('governor-reanchor-');
      addTearDown(() => dir.delete(recursive: true));
      final budget = CacheBudget(
        dir: dir,
        fs: FsNative(),
        logger: MemoryLogger(),
        state: null,
        openNames: () => {},
        openKeys: () => {},
      )..limit = 32 * _mib;
      final heads = <int>[];
      final governor = CacheGovernor(
        budget: budget,
        totalBytes: () => total,
        available: RangeSet.empty,
        evictBatchBytes: _mib,
        evict: (_) async {},
        limitAhead: (head, _) async => heads.add(head),
        logger: MemoryLogger(),
      );
      addTearDown(governor.dispose);

      // Control-plane linear estimate lands at 100 MiB.
      await governor.seekTo(100 * _mib);
      expect(governor.playHead, 100 * _mib);

      // MKV Cue jumps 7 MiB earlier to 93 MiB; after just 256 KiB delivered,
      // head must re-anchor promptly instead of waiting for 1 MiB+.
      const reader = Object();
      governor.readAt(reader, 93 * _mib);
      governor.readAt(reader, 93 * _mib + 256 * 1024);
      expect(governor.playHead, 93 * _mib + 256 * 1024);

      // Also verify HttpSparseSource immediately re-anchors on divergent seek read
      // before any bytes arrive.
      final file = File('${cache.path}/reanchor.partial');
      await file.writeAsBytes(Uint8List(1024));
      final backend = _SteppingThroughBackend();
      final source = HttpSparseSource(
        file: file,
        totalBytes: total,
        backend: backend,
        jobId: 'job-2',
        readThroughDelay: const Duration(seconds: 10),
      );
      addTearDown(source.dispose);
      source.enableCacheLimit(
        budget: budget,
        fs: FsNative(),
        logger: MemoryLogger(),
      );
      await source.seekHint(100 * _mib);
      backend.windowMoves.clear();
      final waiting = source.waitFor(ByteRange(93 * _mib, 93 * _mib + 65535));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      backend.completeRange(ByteRange(93 * _mib, 93 * _mib + 65535));
      source.updateAvailability(backend.available);
      await waiting.timeout(const Duration(seconds: 2));
      expect(
        backend.windowMoves.any((m) => m.updateAhead && m.range.start == 93 * _mib),
        isTrue,
        reason: 'divergent seek read must re-anchor CacheGovernor ahead window to 93 MiB: ${backend.windowMoves}',
      );
    },
  );

  test(
    'authoritative post-seek Range request supersedes in-flight speculative seekHint and cancels stale eviction',
    () async {
      const total = 431 * _mib;
      const hintOffset = 28 * _mib;
      const cueOffset = 21 * _mib;
      final dir = await Directory.systemTemp.createTemp('governor-supersede-');
      addTearDown(() => dir.delete(recursive: true));
      final budget = CacheBudget(
        dir: dir,
        fs: FsNative(),
        logger: MemoryLogger(),
        state: null,
        openNames: () => {},
        openKeys: () => {},
      )..limit = 32 * _mib;

      // 1) CacheGovernor aborts an in-flight speculative eviction/limitAhead when
      // an authoritative seek re-anchors the head mid-evaluation.
      final evalPaused = Completer<void>();
      final releaseEval = Completer<void>();
      final evictedAt = <List<ByteRange>>[];
      final limitHeads = <int>[];
      var usedCalls = 0;
      final governor = CacheGovernor(
        budget: budget,
        totalBytes: () => total,
        available: () => RangeSet.empty().add(
          const ByteRange(cueOffset, cueOffset + 8 * _mib - 1),
        ),
        evictBatchBytes: _mib,
        enforceAllocatedCeiling: true,
        measuredUsed: () async {
          if (++usedCalls == 1) {
            evalPaused.complete();
            await releaseEval.future;
          }
          return 30 * _mib;
        },
        evict: (ranges) async => evictedAt.add(ranges),
        limitAhead: (head, _) async => limitHeads.add(head),
        logger: MemoryLogger(),
      );
      addTearDown(governor.dispose);

      // Start speculative seek evaluation for 28 MiB; wait until it suspends.
      final specSeek = governor.seekTo(hintOffset);
      await evalPaused.future.timeout(const Duration(seconds: 2));

      // Authoritative mpv Range request arrives at 21 MiB before speculative eval finishes.
      final authSeek = governor.seekTo(cueOffset, authoritative: true);
      releaseEval.complete();
      await Future.wait([specSeek, authSeek]);

      expect(
        limitHeads,
        isNot(contains(hintOffset)),
        reason: 'superseded speculative head must never call limitAhead: $limitHeads',
      );
      expect(limitHeads.last, cueOffset);
      expect(
        evictedAt.expand((r) => r).any((r) => r.start <= cueOffset && r.endInclusive >= cueOffset),
        isFalse,
        reason: 'active authoritative cue offset must never be evicted: $evictedAt',
      );

      // 2) HttpSparseSource bumps _seekGeneration when authoritative waitFor arrives
      // before an in-flight speculative seekHint calls changeWindow(hintOffset).
      final file = File('${cache.path}/supersede.partial');
      await file.writeAsBytes(Uint8List(1024));
      final backend = _SteppingThroughBackend();
      final source = HttpSparseSource(
        file: file,
        totalBytes: total,
        backend: backend,
        jobId: 'job-supersede',
        readThroughDelay: const Duration(seconds: 10),
        criticalPressure: () => true,
      );
      addTearDown(source.dispose);
      source.enableCacheLimit(
        budget: budget,
        fs: FsNative(),
        logger: MemoryLogger(),
      );

      // Kick off speculative seekHint(28 MiB) without awaiting it, then immediately
      // issue authoritative waitFor(21 MiB).
      final hintFuture = source.seekHint(hintOffset);
      final waitFuture = source.waitFor(
        const ByteRange(cueOffset, cueOffset + 65535),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      backend.completeRange(const ByteRange(cueOffset, cueOffset + 65535));
      source.updateAvailability(backend.available);
      await Future.wait([hintFuture, waitFuture]).timeout(
        const Duration(seconds: 2),
      );

      expect(
        backend.windowMoves.any((m) => !m.updateAhead && m.range.start == hintOffset),
        isFalse,
        reason: 'superseded speculative seekHint must not issue changeWindow(hintOffset): ${backend.windowMoves}',
      );
      expect(
        backend.windowMoves.any((m) => !m.updateAhead && m.range.start == cueOffset),
        isTrue,
        reason: 'authoritative cue offset must steer window: ${backend.windowMoves}',
      );
    },
  );
}

final class _SteppingThroughBackend implements Aria2Backend {
  final StreamController<RangeSet> _changes = StreamController<RangeSet>.broadcast();
  RangeSet available = RangeSet.empty();
  final List<int> readThroughOffsets = <int>[];
  final List<({ByteRange range, bool updateAhead})> windowMoves = [];

  void completeRange(ByteRange range) {
    available = available.add(range);
    if (!_changes.isClosed) _changes.add(available);
  }

  @override
  Future<void> start() async {}

  @override
  Future<String> addDownload(
    SourceSpec spec,
    String outPath, {
    int? totalBytes,
    ByteRange? initialWindow,
    TransportOptions options = const TransportOptions(),
    OpenTiming? timing,
    int? ramRingBytes,
    void Function()? onDiskFull,
    Uint8List? head,
    String? validator,
  }) async => 'job-1';

  @override
  Aria2RamStore? ramStore(String jobId) => null;

  @override
  Future<Aria2RamStore> moveToRam(
    String jobId,
    int ringBytes, {
    int? resumeFrom,
    Future<void> Function()? onContinuityProven,
    RequestCancelToken? abort,
  }) => throw UnimplementedError();

  @override
  Future<void> updateOptions(TransportOptions options) async {}

  @override
  Future<BackendStatus> status(String jobId) async =>
      BackendStatus(totalBytes: 4 * _mib, available: available);

  @override
  int reservedBytes(String jobId) => 0;

  @override
  Set<String> get activeWindowPaths => const {};

  @override
  Stream<RangeSet> availabilityChanges(String jobId) => _changes.stream;

  @override
  Future<void> changeWindow(
    String jobId,
    ByteRange range, {
    bool updateAhead = false,
    bool copyAll = false,
  }) async {
    windowMoves.add((range: range, updateAhead: updateAhead));
  }

  @override
  Future<void> setPaused(String jobId, {required bool paused}) async {}

  @override
  Future<void> forget(String jobId, ByteRange range) async {}

  @override
  Future<void> remove(String jobId) async {
    await _changes.close();
  }

  @override
  Future<void> readThrough(String jobId, int offset) async {
    readThroughOffsets.add(offset);
    // Cleanly deliver 1 MiB per read-through call.
    completeRange(ByteRange(offset, offset + _mib - 1));
  }

  @override
  Future<void> restart(String jobId, int offset) async {}

  @override
  String describe(String jobId) => 'fake';

  @override
  Future<void> stop() async {
    await _changes.close();
  }
}
