import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:contracts/fakes/fake_repositories.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/cache_budget.dart';
import 'package:transport/src/cache/range_ops.dart';
import 'package:transport/transport.dart';

import 'harness/guarded_async.dart';

const _mib = 1024 * 1024;
const _gib = 1024 * _mib;

Uint8List _bytes(int start, int count) {
  final out = Uint8List(count);
  for (var i = 0; i < count; i++) {
    final at = start + i;
    out[i] = (at * 31 + (at >> 8) + (at >> 20)) & 0xff;
  }
  return out;
}

FileSystemException _enospc(String path) => FileSystemException(
  'No space left on device',
  path,
  const OSError('No space left on device', 28),
);

class _FakeFs extends FsNative {
  _FakeFs({this.ram = 1 * _gib});
  final int ram;
  final List<(String, int, int)> holes = [];

  @override
  int freeBytes(String path) => 100 * _gib;

  @override
  int totalRamBytes() => ram;

  @override
  void setSparse(String path) {}

  @override
  void punchHole(String path, int offset, int length) {
    holes.add((path, offset, length));
  }
}

class _HookedStateRepository extends FakeTransportStateRepository {
  Future<void> Function(DownloadRecord record)? onUpsert;

  @override
  Future<void> upsert(DownloadRecord record) async {
    await onUpsert?.call(record);
    await super.upsert(record);
  }
}

class _FaultOrigin {
  _FaultOrigin(this.server, this.size);
  final HttpServer server;
  final int size;

  String? etag = '"v1"';
  String? lastModified;
  int? advertisedTotal;
  bool ignoreRange = false;
  bool truncateProbeBody = false;
  bool truncateNextWindow = false;
  bool holdMigrationProbe = false;
  Completer<void>? migrationProbeArrived;
  Completer<void>? releaseMigrationProbe;
  int migrationProbesSeen = 0;
  int bytesSentOnIgnoredRange = 0;
  Duration? chunkDelay;
  final List<(int, int)> requests = [];

  Uri get uri => Uri.parse('http://127.0.0.1:${server.port}/movie.bin');

  static Future<_FaultOrigin> start(int size) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final origin = _FaultOrigin(server, size);
    server.listen(origin._serve);
    addTearDown(() => server.close(force: true));
    return origin;
  }

  Future<void> _serve(HttpRequest req) async {
    final header = req.headers.value(HttpHeaders.rangeHeader);
    final m = header == null
        ? null
        : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(header);
    final start = m == null ? 0 : int.parse(m[1]!);
    final end = m == null || m[2]!.isEmpty
        ? size - 1
        : int.parse(m[2]!).clamp(0, size - 1);
    requests.add((start, end));

    final isSingleByteProbe = m != null && start == end;
    if (isSingleByteProbe && (holdMigrationProbe || start > 0)) {
      migrationProbesSeen++;
      final arrived = migrationProbeArrived;
      if (arrived != null && !arrived.isCompleted) arrived.complete();
      final gate = releaseMigrationProbe;
      if (gate != null) await gate.future;
    }

    final res = req.response;
    if (etag != null) res.headers.set(HttpHeaders.etagHeader, etag!);
    if (lastModified != null) {
      res.headers.set(HttpHeaders.lastModifiedHeader, lastModified!);
    }

    if (ignoreRange && isSingleByteProbe) {
      res.statusCode = HttpStatus.ok;
      res.contentLength = 50 * _mib;
      try {
        final chunk = Uint8List(64 * 1024);
        for (var i = 0; i < 800; i++) {
          res.add(chunk);
          await res.flush();
          bytesSentOnIgnoredRange += chunk.length;
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        await res.close();
      } on Object {
        // Detached/destroyed by client.
      }
      return;
    }

    final totalHeader = advertisedTotal ?? size;
    res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    if (m != null) {
      res.statusCode = HttpStatus.partialContent;
      res.headers.set(
        HttpHeaders.contentRangeHeader,
        advertisedTotal == -1
            ? 'bytes $start-$end/*'
            : 'bytes $start-$end/$totalHeader',
      );
    }
    final count = end - start + 1;
    res.contentLength = count;

    if (truncateProbeBody && isSingleByteProbe) {
      final socket = await res.detachSocket(writeHeaders: true);
      socket.destroy();
      return;
    }

    try {
      if (req.method != 'HEAD') {
        if (truncateNextWindow && count > 1) {
          truncateNextWindow = false;
          res.add(_bytes(start, count ~/ 2));
          await res.flush();
          final socket = await res.detachSocket(writeHeaders: false);
          socket.destroy();
          return;
        }
        for (var at = start; at <= end; at += 256 * 1024) {
          final n = (end - at + 1).clamp(0, 256 * 1024);
          res.add(_bytes(at, n));
          await res.flush();
          if (chunkDelay != null) {
            await Future<void>.delayed(chunkDelay!);
          }
        }
      }
      await res.close();
    } on Object {
      // Closed by client.
    }
  }
}

Future<Uint8List> _httpGet(Uri uri, int from, int to) async {
  final client = HttpClient();
  try {
    final req = await client.getUrl(uri);
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=$from-$to');
    final res = await req.close();
    if (res.statusCode != HttpStatus.partialContent &&
        res.statusCode != HttpStatus.ok) {
      throw HttpException('unexpected status ${res.statusCode}', uri: uri);
    }
    final out = BytesBuilder(copy: false);
    await for (final chunk in res) {
      out.add(chunk);
    }
    return out.takeBytes();
  } finally {
    client.close(force: true);
  }
}

class _RaceBackend implements Aria2Backend {
  Completer<void>? statusGate;
  Future<void> Function(ByteRange range)? onForget;
  final List<ByteRange> forgotten = [];
  RangeSet currentAvailable = RangeSet.empty();

  @override
  Future<BackendStatus> status(String jobId) async {
    final gate = statusGate;
    if (gate != null) await gate.future;
    return BackendStatus(totalBytes: 4 * _mib, available: currentAvailable);
  }

  @override
  Future<void> forget(String jobId, ByteRange range) async {
    forgotten.add(range);
    currentAvailable = subtractRange(currentAvailable, range);
    await onForget?.call(range);
  }

  @override
  int reservedBytes(String jobId) => rangesLength(currentAvailable);

  @override
  Future<void> changeWindow(
    String jobId,
    ByteRange range, {
    bool updateAhead = false,
    bool copyAll = false,
  }) async {}

  @override
  Stream<RangeSet> availabilityChanges(String jobId) => const Stream.empty();

  @override
  Future<void> setPaused(String jobId, {required bool paused}) async {}

  @override
  Future<void> readThrough(String jobId, int offset) async {}

  @override
  Future<void> restart(String jobId, int offset) async {}

  @override
  String describe(String jobId) => 'race-backend';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory work;
  late Directory cache;
  late MemoryLogger logger;

  setUp(() async {
    work = await Directory.systemTemp.createTemp('http-disk-mig-');
    cache = await Directory('${work.path}/cache').create();
    await File('${cache.path}/.disk_speed').writeAsString('120');
    addTearDown(() async {
      if (await work.exists()) await work.delete(recursive: true);
    });
    logger = MemoryLogger();
  });

  group('Direct backend continuity validation', () {
    test(
      'changed ETag, Last-Modified, dropped validator, or size mismatch fails visibly without deleting file or retrying',
      () async {
        for (final mode in [
          'etag_changed',
          'last_modified_changed',
          'validator_dropped',
          'size_changed',
          'size_unknown',
        ]) {
          final origin = await _FaultOrigin.start(8 * _mib);
          if (mode == 'last_modified_changed') {
            origin.etag = null;
            origin.lastModified = 'Mon, 01 Jan 2024 00:00:00 GMT';
          }
          final backend = Aria2FfiBackend(logger: logger);
          addTearDown(backend.stop);
          final path = '${work.path}/$mode.partial';
          final id = await backend.addDownload(
            SourceSpec(kind: SourceKind.httpUrl, uri: origin.uri),
            path,
          );
          addTearDown(() => backend.remove(id));
          await backend.changeWindow(id, const ByteRange(0, 2 * _mib - 1));
          for (var i = 0; i < 60; i++) {
            final st = await backend.status(id);
            if (st.available.containsRange(const ByteRange(0, _mib - 1))) break;
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
          expect(File(path).existsSync(), isTrue, reason: mode);

          switch (mode) {
            case 'etag_changed':
              origin.etag = '"v2"';
            case 'last_modified_changed':
              origin.lastModified = 'Tue, 02 Jan 2024 00:00:00 GMT';
            case 'validator_dropped':
              origin.etag = null;
              origin.lastModified = null;
            case 'size_changed':
              origin.advertisedTotal = 4 * _mib;
            case 'size_unknown':
              origin.advertisedTotal = -1;
          }

          await expectLater(
            backend.moveToRam(id, 4 * _mib),
            throwsA(
              isA<TransportFailure>().having(
                (e) => e.code,
                'code',
                'transport.http.validator_changed',
              ),
            ),
            reason: mode,
          );
          expect(backend.ramStore(id), isNull, reason: mode);
          expect(File(path).existsSync(), isTrue, reason: '$mode must not delete file on failed check');
          final probesAfterFirst = origin.migrationProbesSeen;
          // No repeated migration attempts allowed.
          await expectLater(
            backend.moveToRam(id, 4 * _mib),
            throwsA(isA<TransportFailure>()),
            reason: '$mode retry must be refused',
          );
          expect(origin.migrationProbesSeen, probesAfterFirst, reason: mode);
        }
      },
      timeout: const Timeout(Duration(minutes: 1)),
    );

    test('server returning 200 instead of 206 on migration probe fails visibly and does not download 200 body', () async {
      final origin = await _FaultOrigin.start(8 * _mib);
      final backend = Aria2FfiBackend(logger: logger);
      addTearDown(backend.stop);
      final path = '${work.path}/no206.partial';
      final id = await backend.addDownload(
        SourceSpec(kind: SourceKind.httpUrl, uri: origin.uri),
        path,
      );
      addTearDown(() => backend.remove(id));
      await backend.changeWindow(id, const ByteRange(0, 2 * _mib - 1));
      origin.ignoreRange = true;
      await expectLater(
        backend.moveToRam(id, 4 * _mib),
        throwsA(
          isA<TransportFailure>().having(
            (e) => e.code,
            'code',
            'transport.http.no_range_support',
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(origin.bytesSentOnIgnoredRange, lessThan(_mib));
      expect(backend.ramStore(id), isNull);
      expect(File(path).existsSync(), isTrue);
    });

    test('unsized / non-range job moveToRam fails visibly without offset corruption', () async {
      final origin = await _FaultOrigin.start(8 * _mib);
      final backend = Aria2FfiBackend(logger: logger);
      addTearDown(backend.stop);
      final id = await backend.addDownload(
        SourceSpec(kind: SourceKind.httpUrl, uri: origin.uri),
        '${work.path}/unsized.partial',
      );
      addTearDown(() => backend.remove(id));
      // Simulate a sequential / unsized job or check truncated probe + 200.
      origin.ignoreRange = true;
      await expectLater(
        backend.moveToRam(id, 4 * _mib),
        throwsA(
          isA<TransportFailure>().having(
            (e) => e.code,
            'code',
            'transport.http.no_range_support',
          ),
        ),
      );
    });

    test('truncated probe response during migration fails visibly without creating RAM store', () async {
      final origin = await _FaultOrigin.start(8 * _mib);
      final backend = Aria2FfiBackend(logger: logger);
      addTearDown(backend.stop);
      final path = '${work.path}/trunc.partial';
      final id = await backend.addDownload(
        SourceSpec(kind: SourceKind.httpUrl, uri: origin.uri),
        path,
      );
      addTearDown(() => backend.remove(id));
      origin.truncateProbeBody = true;
      await expectLater(
        backend.moveToRam(id, 4 * _mib),
        throwsA(
          isA<TransportFailure>().having(
            (e) => e.code,
            'code',
            'transport.http.unreachable',
          ),
        ),
      );
      expect(backend.ramStore(id), isNull);
      expect(File(path).existsSync(), isTrue);
    });
  });

  group('StreamSourceImpl disk failure & migration contract', () {
    test(
      'changed ETag during migration preserves file/pinned reads while probing, then fails visibly with no stale partial coverage and no retry',
      () async {
        final origin = await _FaultOrigin.start(16 * _mib);
        origin.chunkDelay = const Duration(milliseconds: 25);
        final state = _HookedStateRepository();
        final grants = PlaybackLedger();
        var triggerFull = false;
        final stream = StreamSourceImpl(
          logger: logger,
          cacheDir: cache,
          state: state,
          fs: _FakeFs(),
          measureDiskSpeed: false,
          playbackGrants: grants,
          residentBytes: () => 128 * _mib,
          httpBackendFactory: ({logger, onDiskFull, boundedTransfers = false}) =>
              Aria2FfiBackend(
                logger: logger,
                onDiskFull: onDiskFull,
                boundedTransfers: boundedTransfers,
                beforeDiskWrite: (phase, _) {
                  if (triggerFull && phase == 'status') {
                    throw _enospc('${cache.path}/x.partial');
                  }
                },
              ),
        );
        addTearDown(stream.dispose);

        final spec = SourceSpec(kind: SourceKind.httpUrl, uri: origin.uri);
        final handle = await stream.open(spec);
        // Read initial 512 KiB so disk has valid cached probe data.
        expect(await _httpGet(handle.playbackUri, 0, 512 * 1024 - 1), _bytes(0, 512 * 1024));

        // Hold migration probe and switch origin ETag.
        origin.etag = '"v2"';
        origin.holdMigrationProbe = true;
        origin.migrationProbeArrived = Completer<void>();
        origin.releaseMigrationProbe = Completer<void>();

        triggerFull = true;
        // Start a read past probe.head so a disk window/status copy hits ENOSPC immediately.
        final blockedRead = _httpGet(handle.playbackUri, _mib, 2 * _mib - 1)
            .then<Object?>((b) => b, onError: (Object e) => e);
        await origin.migrationProbeArrived!.future.timeout(const Duration(seconds: 10));

        // While continuity probe is in flight: file still exists, no RAM store, valid pinned bytes still readable!
        final partials = cache.listSync().whereType<File>().where((f) => f.path.endsWith('.partial')).toList();
        expect(partials, hasLength(1));
        expect(
          await _httpGet(handle.playbackUri, 512 * 1024, _mib - 1),
          _bytes(512 * 1024, _mib - 512 * 1024),
        );
        expect(
          (stream.httpBackend! as Aria2FfiBackend).ramStore('bounded-0'),
          isNull,
        );

        origin.releaseMigrationProbe!.complete();

        final failedStatus = await handle.status
            .firstWhere((s) => s.state == SourceState.failed)
            .timeout(const Duration(seconds: 10));
        expect(failedStatus.failure?.code, 'transport.http.validator_changed');
        expect(failedStatus.available.ranges, isEmpty);
        expect((stream.httpBackend! as Aria2FfiBackend).ramStore('bounded-0'), isNull);

        // Duplicate signals must not re-run migration probe.
        final probes = origin.migrationProbesSeen;
        (stream.httpBackend! as Aria2FfiBackend).onDiskFull?.call();
        await expectLater(
          stream.httpBackend!.moveToRam('bounded-0', 4 * _mib),
          throwsA(isA<TransportFailure>()),
        );
        expect(origin.migrationProbesSeen, probes);

        await handle.dispose();
        await blockedRead;
        expect(grants.promisedRam, 0);
        expect(grants.promisedDisk, 0);
        // No stale partial coverage published for future opens.
        final key = deriveSourceKey(spec);
        expect((await stream.cachedBytes(key)).have, 0);
        expect(await state.get(key), isNull);
      },
      timeout: const Timeout(Duration(minutes: 1)),
    );

    test('RAM grant denied during migration fails visibly and releases leases cleanly', () async {
      final origin = await _FaultOrigin.start(16 * _mib);
      origin.chunkDelay = const Duration(milliseconds: 25);
      final state = _HookedStateRepository();
      final grants = PlaybackLedger();
      var rss = 128 * _mib;
      var triggerFull = false;
      final stream = StreamSourceImpl(
        logger: logger,
        cacheDir: cache,
        state: state,
        fs: _FakeFs(ram: 1 * _gib),
        measureDiskSpeed: false,
        playbackGrants: grants,
        residentBytes: () => rss,
        httpBackendFactory: ({logger, onDiskFull, boundedTransfers = false}) =>
            Aria2FfiBackend(
              logger: logger,
              onDiskFull: onDiskFull,
              boundedTransfers: boundedTransfers,
              beforeDiskWrite: (phase, _) {
                if (triggerFull && phase == 'status') {
                  throw _enospc('${cache.path}/x.partial');
                }
              },
            ),
      );
      addTearDown(stream.dispose);

      final spec = SourceSpec(kind: SourceKind.httpUrl, uri: origin.uri);
      final handle = await stream.open(spec);
      expect(await _httpGet(handle.playbackUri, 0, 262143), _bytes(0, 262144));

      // Exhaust memory headroom before disk failure triggers migration.
      grants.reportPressure();
      rss = 960 * _mib;
      triggerFull = true;
      final blockedRead = _httpGet(handle.playbackUri, _mib, 2 * _mib - 1)
          .then<Object?>((b) => b, onError: (Object e) => e);

      final failedStatus = await handle.status
          .firstWhere((s) => s.state == SourceState.failed)
          .timeout(const Duration(seconds: 10));
      expect(failedStatus.failure?.code, 'transport.memory.insufficient');
      expect((stream.httpBackend! as Aria2FfiBackend).ramStore('bounded-0'), isNull);
      await handle.dispose();
      await blockedRead;
      expect(grants.promisedRam, 0);
      expect(grants.promisedDisk, 0);
    });

    test('open-time disk failure in _storeHead, _prefetchTail, and _statusBounded queues cleanly without LateInitializationError', () async {
      for (final failPhase in ['head', 'tail', 'status']) {
        final origin = await _FaultOrigin.start(8 * _mib);
        final state = _HookedStateRepository();
        final tailHit = Completer<void>();
        if (failPhase == 'tail') {
          state.onUpsert = (_) async {
            await tailHit.future.timeout(const Duration(seconds: 5));
          };
        }
        var thrown = 0;
        final errors = <Object>[];
        await captureAsyncErrors(() async {
          final stream = StreamSourceImpl(
            logger: logger,
            cacheDir: cache,
            state: state,
            fs: _FakeFs(),
            measureDiskSpeed: false,
            httpBackendFactory: ({logger, onDiskFull, boundedTransfers = false}) =>
                Aria2FfiBackend(
                  logger: logger,
                  onDiskFull: onDiskFull,
                  boundedTransfers: boundedTransfers,
                  beforeDiskWrite: (phase, _) {
                    if (phase == failPhase) {
                      thrown++;
                      if (failPhase == 'tail' && !tailHit.isCompleted) {
                        tailHit.complete();
                      }
                      throw _enospc('${cache.path}/open.partial');
                    }
                  },
                ),
          );
          addTearDown(stream.dispose);

          final spec = SourceSpec(kind: SourceKind.httpUrl, uri: origin.uri);
          final handle = await stream.open(spec);
          final got = await _httpGet(handle.playbackUri, 0, 2 * _mib - 1);
          expect(got, _bytes(0, 2 * _mib), reason: failPhase);
          expect(thrown, greaterThanOrEqualTo(1), reason: failPhase);
          expect(
            (stream.httpBackend! as Aria2FfiBackend).ramStore('bounded-0'),
            isNotNull,
            reason: '$failPhase should migrate to RAM',
          );
          expect(
            cache.listSync().whereType<File>().where((f) => f.path.endsWith('.partial')),
            isEmpty,
            reason: failPhase,
          );
          await handle.dispose();
        }, (e, _) => errors.add(e));
        expect(errors, isEmpty, reason: failPhase);
      }
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('duplicate disk-full signals coalesce into a single serialized migration and freeze new disk writes', () async {
      final origin = await _FaultOrigin.start(16 * _mib);
      origin.chunkDelay = const Duration(milliseconds: 25);
      final grants = PlaybackLedger();
      var throwDiskFull = false;
      final stream = StreamSourceImpl(
        logger: logger,
        cacheDir: cache,
        fs: _FakeFs(),
        measureDiskSpeed: false,
        playbackGrants: grants,
        residentBytes: () => 128 * _mib,
        httpBackendFactory: ({logger, onDiskFull, boundedTransfers = false}) =>
            Aria2FfiBackend(
              logger: logger,
              onDiskFull: onDiskFull,
              boundedTransfers: boundedTransfers,
              beforeDiskWrite: (phase, _) {
                if (throwDiskFull && (phase == 'status' || phase == 'readThrough' || phase == 'tail')) {
                  throw _enospc('${cache.path}/dup.partial');
                }
              },
            ),
      );
      addTearDown(stream.dispose);

      final spec1 = SourceSpec(kind: SourceKind.httpUrl, uri: origin.uri);
      final handle1 = await stream.open(spec1);
      expect(await _httpGet(handle1.playbackUri, 0, 512 * 1024 - 1), _bytes(0, 512 * 1024));

      origin.holdMigrationProbe = true;
      origin.migrationProbeArrived = Completer<void>();
      origin.releaseMigrationProbe = Completer<void>();

      throwDiskFull = true;
      final readAfter = _httpGet(handle1.playbackUri, 512 * 1024, 3 * _mib - 1);
      await origin.migrationProbeArrived!.future.timeout(const Duration(seconds: 10));
      // Fire additional concurrent disk-full signals while migration is in flight.
      final backend = stream.httpBackend! as Aria2FfiBackend;
      unawaited(backend.moveToRam('bounded-0', 4 * _mib).catchError((Object _) => throw StateError('unused')));
      origin.releaseMigrationProbe!.complete();

      expect(
        await readAfter.timeout(const Duration(seconds: 10)),
        _bytes(512 * 1024, 3 * _mib - 512 * 1024),
      );
      expect(origin.migrationProbesSeen, 1);
      expect(
        logger.records.where((r) => r.message.contains('HTTP stream moved to memory')),
        hasLength(1),
      );
      await handle1.dispose();

      // New open while disk commitments are frozen goes straight to RAM with no disk files.
      throwDiskFull = false;
      final origin2 = await _FaultOrigin.start(8 * _mib);
      final handle2 = await stream
          .open(SourceSpec(kind: SourceKind.httpUrl, uri: origin2.uri))
          .timeout(const Duration(seconds: 10));
      expect(
        await _httpGet(handle2.playbackUri, 0, _mib - 1).timeout(const Duration(seconds: 10)),
        _bytes(0, _mib),
      );
      expect(
        cache.listSync().whereType<File>().where((f) => f.path.endsWith('.partial')),
        isEmpty,
      );
      await handle2.dispose();
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('concurrent active RandomAccessFile reads survive migration with exact bytes and preserved logical offset', () async {
      final origin = await _FaultOrigin.start(12 * _mib);
      origin.chunkDelay = const Duration(milliseconds: 30);
      var triggerFull = false;
      final errors = <Object>[];
      await captureAsyncErrors(() async {
        final stream = StreamSourceImpl(
          logger: logger,
          cacheDir: cache,
          fs: _FakeFs(),
          measureDiskSpeed: false,
          httpBackendFactory: ({logger, onDiskFull, boundedTransfers = false}) =>
              Aria2FfiBackend(
                logger: logger,
                onDiskFull: onDiskFull,
                boundedTransfers: boundedTransfers,
                beforeDiskWrite: (phase, _) {
                  if (triggerFull && phase == 'status') {
                    throw _enospc('${cache.path}/active.partial');
                  }
                },
              ),
        );
        addTearDown(stream.dispose);

        final handle = await stream.open(SourceSpec(kind: SourceKind.httpUrl, uri: origin.uri));
        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        final req = await client.getUrl(handle.playbackUri);
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${6 * _mib - 1}');
        final res = await req.close();

        final received = BytesBuilder(copy: false);
        await for (final chunk in res) {
          received.add(chunk);
          if (received.length >= _mib && !triggerFull) {
            triggerFull = true;
          }
        }
        expect(triggerFull, isTrue);
        expect(received.length, 6 * _mib);
        expect(received.takeBytes(), _bytes(0, 6 * _mib));
        await handle.dispose();
      }, (e, _) => errors.add(e));
      expect(errors, isEmpty);
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('close() serializes cleanly with an in-flight migration probe and active reader without leaks or unhandled errors', () async {
      final origin = await _FaultOrigin.start(16 * _mib);
      origin.chunkDelay = const Duration(milliseconds: 25);
      final grants = PlaybackLedger();
      var triggerFull = false;
      final errors = <Object>[];
      await captureAsyncErrors(() async {
        final stream = StreamSourceImpl(
          logger: logger,
          cacheDir: cache,
          fs: _FakeFs(),
          measureDiskSpeed: false,
          playbackGrants: grants,
          residentBytes: () => 128 * _mib,
          httpBackendFactory: ({logger, onDiskFull, boundedTransfers = false}) =>
              Aria2FfiBackend(
                logger: logger,
                onDiskFull: onDiskFull,
                boundedTransfers: boundedTransfers,
                beforeDiskWrite: (phase, _) {
                  if (triggerFull && phase == 'status') {
                    throw _enospc('${cache.path}/teardown.partial');
                  }
                },
              ),
        );
        addTearDown(stream.dispose);

        final handle = await stream.open(SourceSpec(kind: SourceKind.httpUrl, uri: origin.uri));
        expect(await _httpGet(handle.playbackUri, 0, 262143), _bytes(0, 262144));

        // Start a second active reader waiting past disk bytes.
        final pendingRead = _httpGet(handle.playbackUri, 262144, 4 * _mib - 1)
            .then<Object?>((b) => b, onError: (Object e) => e);

        origin.holdMigrationProbe = true;
        origin.migrationProbeArrived = Completer<void>();
        origin.releaseMigrationProbe = Completer<void>();

        triggerFull = true;
        await origin.migrationProbeArrived!.future.timeout(const Duration(seconds: 10));

        // Close while migration probe is still suspended.
        final watch = Stopwatch()..start();
        await handle.dispose().timeout(const Duration(seconds: 5));
        expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
        await pendingRead;
        expect(grants.promisedRam, 0);
        expect(grants.promisedDisk, 0);
      }, (e, _) => errors.add(e));
      expect(errors, isEmpty);
    });
  });

  group('HttpSparseSource read, _evict, _poll, and short-read safety', () {
    test('short read on disk partial file recovers via backend forget without crashing with StateError', () async {
      final file = File('${work.path}/short.partial');
      // Only 300 KiB actually on disk even though availability claims 1 MiB.
      await file.writeAsBytes(_bytes(0, 300 * 1024));
      final backend = _RaceBackend()
        ..currentAvailable = RangeSet.empty().add(const ByteRange(0, _mib - 1));
      late HttpSparseSource source;
      backend.onForget = (range) async {
        await file.writeAsBytes(_bytes(0, _mib));
        source.updateAvailability(RangeSet.empty().add(const ByteRange(0, _mib - 1)));
      };
      source = HttpSparseSource(
        file: file,
        totalBytes: _mib,
        available: backend.currentAvailable,
        backend: backend,
        jobId: 'short-job',
        logger: logger,
      );
      addTearDown(source.dispose);

      final out = BytesBuilder(copy: false);
      await for (final chunk in source.read(const ByteRange(0, _mib - 1))) {
        out.add(chunk);
      }
      expect(backend.forgotten, isNotEmpty);
      expect(out.takeBytes(), _bytes(0, _mib));
    });

    test('concurrent _poll cannot resurrect an evicted range under an active reader', () async {
      final file = File('${work.path}/evict_race.partial');
      await file.writeAsBytes(_bytes(0, 8 * _mib));
      final backend = _RaceBackend()
        ..currentAvailable = RangeSet.empty().add(const ByteRange(0, 8 * _mib - 1));
      final fs = _FakeFs();
      final budget = CacheBudget(
        dir: work,
        fs: fs,
        logger: logger,
        state: null,
        openNames: () => {'evict_race.partial'},
        openKeys: () => {},
      )..limit = 4 * _mib;

      final source = HttpSparseSource(
        file: file,
        totalBytes: 8 * _mib,
        available: backend.currentAvailable,
        backend: backend,
        jobId: 'race-job',
      );
      addTearDown(source.dispose);
      source.enableCacheLimit(budget: budget, fs: fs, logger: logger);

      // Start a poll that captures stale availability and pauses before returning.
      backend.statusGate = Completer<void>();
      source.startMonitoring();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Trigger eviction while poll is in flight and reader seeks far ahead (past 2 MiB anchor).
      await source.seekHint(7 * _mib);
      expect(backend.forgotten, isNotEmpty);
      final evictedStart = backend.forgotten.first.start;
      final evictedEnd = backend.forgotten.first.endInclusive;
      expect(
        source.available.containsRange(ByteRange(evictedStart, evictedEnd)),
        isFalse,
      );

      // Release stale poll: evicted range must NOT come back!
      backend.statusGate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        source.available.containsRange(ByteRange(evictedStart, evictedEnd)),
        isFalse,
      );
    });

    test('truncated window response after migration surfaces visible failure without corrupting bytes', () async {
      final origin = await _FaultOrigin.start(8 * _mib);
      final backend = Aria2FfiBackend(logger: logger);
      addTearDown(backend.stop);
      final path = '${work.path}/trunc_win.partial';
      final id = await backend.addDownload(
        SourceSpec(kind: SourceKind.httpUrl, uri: origin.uri),
        path,
      );
      addTearDown(() => backend.remove(id));
      origin.truncateNextWindow = true;
      await backend.moveToRam(id, 4 * _mib);
      Object? failure;
      for (var i = 0; i < 40; i++) {
        try {
          await backend.status(id);
        } on TransportFailure catch (error) {
          failure = error;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(failure, isA<TransportFailure>());
      expect((failure! as TransportFailure).code, 'transport.http.unreachable');
    });

    test('concurrent active readers, _evict, and moveToRam never tear down file under a reader or corrupt bytes', () async {
      final origin = await _FaultOrigin.start(8 * _mib);
      origin.chunkDelay = const Duration(milliseconds: 20);
      var triggerFull = false;
      final errors = <Object>[];
      await captureAsyncErrors(() async {
        final stream = StreamSourceImpl(
          logger: logger,
          cacheDir: cache,
          fs: _FakeFs(),
          measureDiskSpeed: false,
          httpBackendFactory: ({logger, onDiskFull, boundedTransfers = false}) =>
              Aria2FfiBackend(
                logger: logger,
                onDiskFull: onDiskFull,
                boundedTransfers: boundedTransfers,
                beforeDiskWrite: (phase, _) {
                  if (triggerFull && phase == 'status') {
                    throw _enospc('${cache.path}/concurrent.partial');
                  }
                },
              ),
        );
        addTearDown(stream.dispose);
        final handle = await stream.open(SourceSpec(kind: SourceKind.httpUrl, uri: origin.uri));

        final r1 = _httpGet(handle.playbackUri, 0, 3 * _mib - 1);
        final r2 = _httpGet(handle.playbackUri, 256 * 1024, 3 * _mib - 1);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        triggerFull = true;

        final results = await Future.wait([r1, r2]);
        expect(results[0], _bytes(0, 3 * _mib));
        expect(results[1], _bytes(256 * 1024, 3 * _mib - 256 * 1024));
        await handle.dispose();
      }, (e, _) => errors.add(e));
      expect(errors, isEmpty);
    }, timeout: const Timeout(Duration(minutes: 1)));
  });
}
