import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:contracts/fakes/fake_repositories.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';
import 'package:transport/src/cache/cache_budget.dart';
import 'package:transport/src/cache/cache_governor.dart';
import 'package:transport/src/cache/http_playback_budget.dart';
import 'package:transport/src/cache/resume_pack.dart';
import 'package:transport/src/open_timing.dart';

const int _mib = 1024 * 1024;

class _FakeFs extends Fake implements FsNative {
  @override
  int totalRamBytes() => 2 * 1024 * _mib;

  @override
  int freeBytes(String path) => 4 * 1024 * _mib;

  @override
  int allocatedBytes(String path, {int offset = 0, int? length}) =>
      length ?? (File(path).existsSync() ? File(path).lengthSync() : 0);

  @override
  void punchHole(String path, int offset, int length) {}
}

class _FakeBackend implements Aria2Backend {
  final List<String> calls = <String>[];
  Completer<void>? unstickGate;
  bool failNextRestart = false;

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
  Future<void> updateOptions(TransportOptions options) async {}

  @override
  Future<BackendStatus> status(String jobId) async => BackendStatus(
    totalBytes: 64 * _mib,
    available: RangeSet.empty(),
    paused: false,
  );

  @override
  int reservedBytes(String jobId) => 0;

  @override
  Set<String> get activeWindowPaths => const {};

  @override
  Stream<RangeSet> availabilityChanges(String jobId) => const Stream.empty();

  @override
  Future<void> changeWindow(
    String jobId,
    ByteRange range, {
    bool updateAhead = false,
    bool copyAll = false,
  }) async {
    calls.add('changeWindow:${range.start}-${range.endInclusive}:ahead=$updateAhead');
  }

  @override
  Future<void> setPaused(String jobId, {required bool paused}) async {
    calls.add('setPaused:$paused');
  }

  @override
  Future<void> forget(String jobId, ByteRange range) async {
    calls.add('forget:${range.start}-${range.endInclusive}');
  }

  @override
  Future<void> remove(String jobId) async {}

  @override
  Future<void> readThrough(String jobId, int offset) async {
    calls.add('readThrough:$offset');
    final gate = unstickGate;
    if (gate != null) await gate.future;
    if (failNextRestart) throw StateError('stale origin read error');
  }

  @override
  Future<void> restart(String jobId, int offset) async {
    calls.add('restart:$offset');
  }

  @override
  String describe(String jobId) => 'fake';

  @override
  Future<void> stop() async {}

  @override
  Future<Aria2RamStore> moveToRam(
    String jobId,
    int ringBytes, {
    int? resumeFrom,
    Future<void> Function()? onContinuityProven,
    RequestCancelToken? abort,
  }) => throw UnimplementedError();

  @override
  Aria2RamStore? ramStore(String jobId) => null;
}

void main() {
  test('PlaybackLedger enforces 60s stable headroom hysteresis per step (fake clock)', () {
    var now = const Duration(seconds: 10);
    final ledger = PlaybackLedger(elapsed: () => now);
    PlaybackCapacity healthy() => PlaybackCapacity(
      sampledAt: now,
      volume: 'media',
      processAvailable: 512 * _mib,
      systemAvailable: 512 * _mib,
    );

    // Warning drops to step 2 (<= 48 MiB) and holds across < 60s.
    ledger.reportPressure(MemoryPressureLevel.warning);
    expect(ledger.underPressure, isTrue);
    expect(ledger.capacityStep, 2);
    expect(ledger.ceilingFor(96 * _mib), 48 * _mib);

    now += const Duration(seconds: 35);
    expect(ledger.underPressure, isTrue);
    expect(ledger.recordHeadroom(healthy()), 2);

    // Repeated warning tightens to step 1 and resets the 60s stability clock.
    ledger.reportPressure(MemoryPressureLevel.warning);
    expect(ledger.capacityStep, 1);
    expect(ledger.recordHeadroom(healthy()), 1);

    // 59s stable headroom: still stuck at step 1.
    now += const Duration(seconds: 59);
    expect(ledger.recordHeadroom(healthy()), 1);

    // At 60s: grows back by AT MOST ONE step (1 -> 2).
    now += const Duration(seconds: 1);
    expect(ledger.recordHeadroom(healthy()), 2);

    // Critical pressure drops to step 0 and stops speculative reads.
    ledger.reportPressure(MemoryPressureLevel.critical);
    expect(ledger.capacityStep, 0);
    expect(ledger.stopSpeculativeReads, isTrue);
    expect(ledger.recordHeadroom(healthy()), 0);

    // Recover one step per 60s of stable headroom until step 4.
    for (final expected in [1, 2, 3, 4]) {
      now += const Duration(seconds: 60);
      expect(ledger.recordHeadroom(healthy()), expected);
    }
    expect(ledger.underPressure, isFalse);
    expect(ledger.pressureLevel, MemoryPressureLevel.normal);
    expect(ledger.stopSpeculativeReads, isFalse);
  });

  test('Critical HttpPlaybackBudget.migrate avoids reallocating a larger ring at peak memory', () {
    var now = const Duration(seconds: 10);
    final ledger = PlaybackLedger(elapsed: () => now);
    final budget = HttpPlaybackBudget(
      ledger,
      totalRam: 4 * 1024 * _mib,
      resident: () => 256 * _mib,
    );
    addTearDown(budget.close);

    ledger.reportPressure(MemoryPressureLevel.critical);
    expect(budget.migrate(total: 512 * _mib), HttpPlaybackBudget.minimumRing);
  });

  test('CacheGovernor trims rewind before forward bytes on warning and drains before replace on critical', () async {
    final cache = await Directory.systemTemp.createTemp('p3c-gov-');
    addTearDown(() => cache.delete(recursive: true));
    final ops = <String>[];
    final available = RangeSet.empty().add(ByteRange(0, 64 * _mib - 1));
    var isPressure = true;
    var isCritical = false;

    final budget = CacheBudget(
      dir: cache,
      fs: _FakeFs(),
      logger: MemoryLogger(),
      state: null,
      openNames: () => const {},
      openKeys: () => const {},
    )..limit = 64 * _mib;

    final gov = CacheGovernor(
      budget: budget,
      totalBytes: () => 256 * _mib,
      available: () => available,
      measuredUsed: () => 64 * _mib,
      evictBatchBytes: 4 * _mib,
      evict: (ranges) async => ops.add(
        'evict:${ranges.map((r) => '${r.start}-${r.endInclusive}').join(',')}',
      ),
      limitAhead: (head, ahead) async => ops.add('ahead:$head:$ahead'),
      logger: MemoryLogger(),
      pressure: () => isPressure,
      criticalPressure: () => isCritical,
    );
    addTearDown(gov.dispose);

    // Warning without httpWindow: rewind [0..32 MiB - 1] trimmed (keeping 8 MiB header pin) before forward [32..64 MiB].
    await gov.seekTo(32 * _mib);
    final evicts = ops.where((o) => o.startsWith('evict:')).toList();
    expect(evicts, isNotEmpty);
    expect(evicts.first, 'evict:8388608-33554431');

    // Critical pressure: drains/evicts old blocks BEFORE calling limitAhead(head, 0).
    ops.clear();
    isCritical = true;
    await gov.seekTo(48 * _mib);
    final evictIdx = ops.indexWhere((o) => o.startsWith('evict:'));
    final aheadIdx = ops.indexWhere((o) => o == 'ahead:${48 * _mib}:0');
    expect(aheadIdx, greaterThanOrEqualTo(0));
    if (evictIdx >= 0) {
      expect(aheadIdx, greaterThan(evictIdx));
    }
  });

  test('CacheGovernor never evicts an active reader range even under eviction pressure', () async {
    final cache = await Directory.systemTemp.createTemp('p3c-reader-pin-');
    addTearDown(() => cache.delete(recursive: true));
    final evicted = <ByteRange>[];
    final available = RangeSet.empty()
        .add(ByteRange(0, 64 * _mib - 1))
        .add(ByteRange(64 * _mib, 128 * _mib - 1));
    final budget = CacheBudget(
      dir: cache,
      fs: _FakeFs(),
      logger: MemoryLogger(),
      state: null,
      openNames: () => const {},
      openKeys: () => const {},
    )..limit = 48 * _mib;

    final governor = CacheGovernor(
      budget: budget,
      totalBytes: () => 256 * _mib,
      available: () => available,
      measuredUsed: () => 128 * _mib,
      evictBatchBytes: 4 * _mib,
      evict: (ranges) async => evicted.addAll(ranges),
      limitAhead: (_, _) async {},
      logger: MemoryLogger(),
      pressure: () => true,
    );
    addTearDown(governor.dispose);

    final reader = Object();
    governor.readAt(reader, 20 * _mib);
    await governor.seekTo(80 * _mib);

    final pinnedRange = ByteRange(19 * _mib, 28 * _mib);
    for (final range in evicted) {
      expect(range.overlaps(pinnedRange), isFalse);
    }
  });

  test('HttpSparseSource and TorrentSparseSource discard superseded seek completions', () async {
    final cache = await Directory.systemTemp.createTemp('p3c-seek-gen-');
    addTearDown(() => cache.delete(recursive: true));
    final backend = _FakeBackend()
      ..unstickGate = Completer<void>()
      ..failNextRestart = true;
    final source = HttpSparseSource(
      file: File('${cache.path}/movie.partial'),
      totalBytes: 64 * _mib,
      backend: backend,
      jobId: 'job-1',
      readThroughDelay: Duration.zero,
    );
    addTearDown(source.dispose);

    final g0 = source.seekGeneration;
    final waiter = source.waitFor(ByteRange(0, 1023));
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(backend.calls.where((c) => c.startsWith('readThrough')), isNotEmpty);

    // Seek bumps generation while the stale readThrough is still suspended.
    await source.seekHint(32 * _mib);
    expect(source.seekGeneration, greaterThan(g0));

    // Stale readThrough fails after seekHint: error must be discarded.
    backend.unstickGate!.complete();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(source.failure, isNull);
    unawaited(waiter.catchError((Object _) {}));

    // PieceScheduler under critical pressure (`maxLookAheadBytes: 0`): demotes speculative ahead pieces!
    final scheduler = PieceScheduler();
    final mapper = PieceMapper(
      pieceLength: _mib,
      fileOffsetInTorrent: 0,
      fileLength: 32 * _mib,
    );
    final normalSchedule = scheduler.plan(
      playHead: 2 * _mib,
      mapper: mapper,
      available: RangeSet.empty(),
      maxLookAheadBytes: 16 * _mib,
    );
    expect(normalSchedule.operations.length, greaterThan(1));

    final criticalSchedule = scheduler.plan(
      playHead: 2 * _mib,
      mapper: mapper,
      available: RangeSet.empty(),
      maxLookAheadBytes: 0,
    );
    expect(criticalSchedule.demotePieces, isNotEmpty);
    expect(criticalSchedule.operations, isEmpty);
  });

  test('Separate resumeDir, bounded startup orphan scan, and sparing downloads/library/account files', () async {
    final root = await Directory.systemTemp.createTemp('p3c-orphan-');
    addTearDown(() => root.delete(recursive: true));
    final cache = Directory('${root.path}/media')..createSync();
    final resume = Directory('${root.path}/torrent_state')..createSync();

    // Non-app files (library, account, kept download) that MUST NEVER be deleted:
    final libraryFile = File('${cache.path}/library_movie.mkv')..writeAsBytesSync(Uint8List(512));
    final accountFile = File('${cache.path}/account.json')..writeAsStringSync('{"token":"keep"}');
    final keptPartial = File('${cache.path}/kept.partial')..writeAsBytesSync(Uint8List(1024));
    final keptControl = File('${keptPartial.path}.aria2')..writeAsStringSync('{}');

    // App-owned orphan entries exceeding scan limit of 3:
    for (var i = 0; i < 6; i++) {
      final win = Directory('${cache.path}/aria2-window-orphan-$i')..createSync();
      File('${win.path}/seg.bin').writeAsBytesSync(Uint8List(256));
      File('${cache.path}/dangling-$i.partial.aria2').writeAsStringSync('orphan');
    }

    final state = FakeTransportStateRepository();
    final keptKey = deriveSourceKey(
      SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('https://example.invalid/kept.mp4'),
      ),
    );
    await state.upsert(
      DownloadRecord(
        sourceKey: keptKey,
        kind: SourceKind.httpUrl,
        filePath: keptPartial.path,
        totalBytes: 1024,
        lastUsedAt: DateTime.now().toUtc().subtract(const Duration(days: 30)),
      ),
    );

    final budget = CacheBudget(
      dir: cache,
      metadataDir: resume,
      protectedKeys: () => {keptKey},
      fs: _FakeFs(),
      logger: MemoryLogger(),
      state: state,
      openNames: () => const {},
      openKeys: () => const {},
    );

    // Pack metadata writes strictly to separate resumeDir, never cacheDir.
    await budget.writePack(
      PackInfo.closed(key: keptKey, stop: 128, total: 1024),
    );
    expect(
      File('${resume.path}/${packFileName(keptKey)}').existsSync(),
      isTrue,
    );
    expect(
      File('${cache.path}/${packFileName(keptKey)}').existsSync(),
      isFalse,
    );

    // Bounded startup scan caps inspected entries at maxEntries (3).
    final report = await budget.reconcileOrphans(maxEntries: 3);
    expect(report.scanned, 3);

    // Reconcile the rest safely too, verifying user/download/resume stay intact.
    await budget.reconcileOrphans(maxEntries: 64);
    expect(libraryFile.existsSync(), isTrue);
    expect(accountFile.existsSync(), isTrue);
    expect(keptPartial.existsSync(), isTrue);
    expect(keptControl.existsSync(), isTrue);
    expect(
      File('${resume.path}/${packFileName(keptKey)}').existsSync(),
      isTrue,
    );
    expect(Directory('${cache.path}/aria2-window-orphan-0').existsSync(), isFalse);
    expect(File('${cache.path}/dangling-0.partial.aria2').existsSync(), isFalse);

    // Evicting inactive cache entries on warning spares kept downloads & library files.
    await budget.evictInactive();
    expect(libraryFile.existsSync(), isTrue);
    expect(accountFile.existsSync(), isTrue);
    expect(keptPartial.existsSync(), isTrue);
  });

  test('401/403 origin response fails visibly on first attempt without blind retry', () async {
    var hits = 0;
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => origin.close(force: true));
    origin.listen((req) async {
      hits++;
      req.response.statusCode = hits == 1
          ? HttpStatus.unauthorized
          : HttpStatus.forbidden;
      await req.response.close();
    });

    final cache = await Directory.systemTemp.createTemp('p3c-auth-');
    addTearDown(() => cache.delete(recursive: true));
    final source = StreamSourceImpl(
      logger: MemoryLogger(),
      cacheDir: cache,
      measureDiskSpeed: false,
    );
    addTearDown(source.dispose);

    await expectLater(
      source.open(
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('http://127.0.0.1:${origin.port}/auth.mp4'),
        ),
      ),
      throwsA(
        isA<TransportFailure>()
            .having((e) => e.code, 'code', 'transport.http.unreachable')
            .having((e) => e.cause.toString(), 'cause', contains('401')),
      ),
    );
    expect(hits, 1);
  });
}
