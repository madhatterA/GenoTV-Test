import 'dart:async';
import 'dart:io';

import 'package:contracts/fakes/fake_repositories.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/cache_budget.dart';
import 'package:transport/src/cache/cache_governor.dart';
import 'package:transport/transport.dart';

const _mib = 1024 * 1024;
const _gib = 1024 * _mib;

class _FakeFs implements FsNative {
  _FakeFs({required this.free});
  int free;
  final int ram = 8 * _gib;

  @override
  int allocatedBytes(String path, {int offset = 0, int? length}) => 0;

  @override
  int freeBytes(String path) => free;

  @override
  void punchHole(String path, int offset, int length) {}

  @override
  void setSparse(String path) {}

  @override
  int totalRamBytes() => ram;
}

class _ScriptedBackend implements Aria2Backend {
  _ScriptedBackend({required this.totalBytes});
  final int totalBytes;
  final Map<String, StreamController<RangeSet>> _changes = {};
  final List<({ByteRange range, bool updateAhead, bool copyAll})> windowChanges =
      [];
  RangeSet available = RangeSet.empty();
  double bytesPerSecond = 0;
  bool paused = false;

  @override
  Set<String> get activeWindowPaths => const {};

  @override
  Future<String> addDownload(
    SourceSpec spec,
    String outPath, {
    int? totalBytes,
    ByteRange? initialWindow,
    TransportOptions options = const TransportOptions(),
    dynamic timing,
    int? ramRingBytes,
    void Function()? onDiskFull,
    dynamic head,
    String? validator,
  }) async {
    _changes['job-1'] = StreamController<RangeSet>.broadcast();
    return 'job-1';
  }

  @override
  Stream<RangeSet> availabilityChanges(String jobId) =>
      _changes[jobId]!.stream;

  @override
  Future<void> changeWindow(
    String jobId,
    ByteRange range, {
    bool updateAhead = false,
    bool copyAll = false,
  }) async {
    windowChanges.add((
      range: range,
      updateAhead: updateAhead,
      copyAll: copyAll,
    ));
  }

  void pushProgress({required int have, required double speed}) {
    bytesPerSecond = speed;
    available = have <= 0
        ? RangeSet.empty()
        : RangeSet.empty().add(ByteRange(0, have - 1));
    _changes['job-1']?.add(available);
  }

  @override
  String describe(String jobId) => 'scripted';

  @override
  Future<void> forget(String jobId, ByteRange range) async {}

  @override
  Future<Aria2RamStore> moveToRam(
    String jobId,
    int ringBytes, {
    int? resumeFrom,
    Future<void> Function()? onContinuityProven,
    RequestCancelToken? abort,
  }) => throw UnsupportedError('unused');

  @override
  Aria2RamStore? ramStore(String jobId) => null;

  @override
  Future<void> readThrough(String jobId, int offset) async {}

  @override
  Future<void> remove(String jobId) async {
    await _changes.remove(jobId)?.close();
  }

  @override
  int reservedBytes(String jobId) => 0;

  @override
  Future<void> restart(String jobId, int offset) async {}

  @override
  Future<void> setPaused(String jobId, {required bool paused}) async {
    this.paused = paused;
  }

  @override
  Future<void> start() async {}

  @override
  Future<BackendStatus> status(String jobId) async => BackendStatus(
    totalBytes: totalBytes,
    available: available,
    bytesPerSecond: bytesPerSecond,
    peersOrConnections: 1,
    paused: paused,
  );

  @override
  Future<void> stop() async {
    for (final c in _changes.values) {
      await c.close();
    }
    _changes.clear();
  }

  @override
  Future<void> updateOptions(TransportOptions options) async {}
}

void main() {
  test(
    'CacheGovernor ignores 256 MiB diskWindow and never evicts when keepFull is enabled',
    () async {
      final dir = await Directory.systemTemp.createTemp('gov-keep-full-');
      addTearDown(() => dir.delete(recursive: true));
      final logger = MemoryLogger();
      final budget = CacheBudget(
        dir: dir,
        fs: _FakeFs(free: 137 * _gib),
        logger: logger,
        state: FakeTransportStateRepository(),
        openNames: () => const {},
        openKeys: () => const {},
      )..limit = 256 * _mib;

      const total = 1077136282; // Exact Breaking Bad S04E02 size from log (~1.0 GiB)
      final evicted = <List<ByteRange>>[];
      final aheadLimits = <int>[];
      final governor = CacheGovernor(
        budget: budget,
        totalBytes: () => total,
        available: () => RangeSet.empty().add(ByteRange(0, 300 * _mib - 1)),
        evictBatchBytes: 4 * _mib,
        evict: (ranges) async => evicted.add(ranges),
        limitAhead: (_, ahead) async => aheadLimits.add(ahead),
        logger: logger,
        diskWindow: 256 * _mib,
      );

      governor.setKeepFull(true);
      await governor.seekTo(0);

      expect(await governor.aheadFor(total), total);
      expect(aheadLimits, isNotEmpty);
      expect(aheadLimits.last, total);
      expect(evicted, isEmpty);
      expect(
        logger.records.any((r) => r.message.contains('larger than the cache limit')),
        isFalse,
      );
      await governor.dispose();
    },
  );

  test(
    'kept 1 GB download bypasses 256 MiB playback fallback window, reports live progress and speed, and completes',
    () async {
      final dir = await Directory.systemTemp.createTemp('keep-1gb-');
      addTearDown(() => dir.delete(recursive: true));
      await File('${dir.path}/.disk_speed').writeAsString('500.0');
      final total = 1077136282;
      final fs = _FakeFs(free: 137 * _gib);
      final backend = _ScriptedBackend(totalBytes: total);
      final ledger = PlaybackLedger();
      String? completedKey;
      final source = StreamSourceImpl(
        logger: MemoryLogger(),
        cacheDir: dir,
        state: FakeTransportStateRepository(),
        measureDiskSpeed: false,
        playbackGrants: ledger,
        fs: fs,
        onKeepCompleted: (key, _) => completedKey = key,
        httpBackendFactory: ({logger, onDiskFull, boundedTransfers = false}) =>
            backend,
      );
      addTearDown(source.dispose);

      // Spin up a minimal HTTP Range origin so open()'s probe gets exact totalBytes.
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      origin.listen((req) async {
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set('accept-ranges', 'bytes');
        req.response.headers.set('content-range', 'bytes 0-0/$total');
        req.response.contentLength = 1;
        req.response.add(const [0]);
        await req.response.close();
      });

      final spec = SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('http://127.0.0.1:${origin.port}/breaking-bad.mkv'),
        cacheKey: 'bb-s04e02',
      );
      final handle = await source.open(spec);
      expect(await source.keepDownloading(spec), isTrue);
      await handle.dispose();

      // Verify full-file window (0..total-1) with copyAll=true was requested.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(
        backend.windowChanges.any(
          (c) => c.updateAhead && c.copyAll && c.range.endInclusive == total - 1,
        ),
        isTrue,
        reason: 'expected copyAll full-file window change, got ${backend.windowChanges}',
      );

      // Simulate progress and live download speed.
      backend.pushProgress(have: 512 * _mib, speed: 12 * _mib.toDouble());
      await Future<void>.delayed(const Duration(milliseconds: 650));
      final key = deriveSourceKey(spec);
      final status = source.keeping[key];
      expect(status, isNotNull);
      expect(status!.have, 512 * _mib);
      expect(status.total, total);
      expect(status.bytesPerSecond, 12 * _mib.toDouble());
      expect(status.paused, isFalse);

      // Simulate completion.
      backend.pushProgress(have: total, speed: 12 * _mib.toDouble());
      await Future<void>.delayed(const Duration(milliseconds: 650));
      expect(completedKey, key);
      expect(source.keeping, isEmpty);
    },
  );

  test(
    'insufficient free disk space rejects keepDownloading with diskInsufficient instead of stalling',
    () async {
      final dir = await Directory.systemTemp.createTemp('keep-nospace-');
      addTearDown(() => dir.delete(recursive: true));
      final total = 1077136282; // ~1.0 GiB
      final fs = _FakeFs(free: 700 * _mib); // less than 1.0 GiB + 512 MiB reserve
      final backend = _ScriptedBackend(totalBytes: total);
      final source = StreamSourceImpl(
        logger: MemoryLogger(),
        cacheDir: dir,
        state: FakeTransportStateRepository(),
        measureDiskSpeed: false,
        fs: fs,
        httpBackendFactory: ({logger, onDiskFull, boundedTransfers = false}) =>
            backend,
      );
      addTearDown(source.dispose);

      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      origin.listen((req) async {
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set('accept-ranges', 'bytes');
        req.response.headers.set('content-range', 'bytes 0-0/$total');
        req.response.contentLength = 1;
        req.response.add(const [0]);
        await req.response.close();
      });

      final spec = SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('http://127.0.0.1:${origin.port}/breaking-bad.mkv'),
        cacheKey: 'bb-nospace',
      );
      final handle = await source.open(spec);
      await expectLater(
        () => source.keepDownloading(spec),
        throwsA(
          isA<TransportFailure>().having(
            (e) => e.code,
            'code',
            const TransportFailure.diskInsufficient(cause: '').code,
          ),
        ),
      );
      expect(source.keeping, isEmpty);
      await handle.dispose();
    },
  );

  test('hasSpaceForDownload and isDiskLow thresholds', () {
    expect(
      hasSpaceForDownload(freeBytes: 2 * _gib, remainingBytes: 1 * _gib),
      isTrue,
    );
    expect(
      hasSpaceForDownload(
        freeBytes: 1 * _gib + keepDownloadReserveBytes - 1,
        remainingBytes: 1 * _gib,
      ),
      isFalse,
    );
    expect(isDiskLow(lowDiskWarningBytes - 1), isTrue);
    expect(isDiskLow(lowDiskWarningBytes), isFalse);
  });
}
