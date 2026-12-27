import 'dart:io';

import 'package:core/core.dart' show MemoryLogger;
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';

const mib = 1024 * 1024;
const gib = 1024 * mib;
const now = Duration(seconds: 15);

PlaybackCapacity sample({
  int? system = 300 * mib,
  int? process = 150 * mib,
  int? physical = 2 * gib,
  int? rss = 240 * mib,
  int reclaimed = 0,
  int? free = 2 * gib,
  int? retained = 0,
  int? cap,
  int inactive = 0,
  bool? writable = true,
  bool pressure = false,
  Duration at = now,
  Object volume = 'media',
}) => PlaybackCapacity(
  sampledAt: at,
  processAvailable: process,
  systemAvailable: system,
  totalRam: physical,
  rss: rss,
  chargedReclaimable: reclaimed,
  free: free,
  retained: retained,
  diskCap: cap,
  inactive: inactive,
  writeSafe: writable,
  pressure: pressure,
  volume: volume,
);

class _Disk extends Fake implements FsNative {
  @override
  int totalRamBytes() => 3 * gib;
  @override
  int freeBytes(String path) => 4 * gib;
}

void main() {
  test('observation reuses the ordinary cache scan and never infers writable from free bytes', () async {
    final dir = await Directory.systemTemp.createTemp('shadow_budget');
    final stream = StreamSourceImpl(
      logger: MemoryLogger(),
      cacheDir: dir,
      fs: _Disk(),
    );
    try {
      final spec = SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('https://example.invalid/video'),
      );
      expect(stream.playbackStorage(spec)['retained'], isNull);
      expect(await stream.cacheUsedBytes(), 0);
      final sample = stream.playbackStorage(spec);
      expect(sample['totalRam'], 3 * gib);
      expect(sample['free'], 4 * gib);
      expect(sample['retained'], 0);
      expect(sample['writeSafe'], isNull);
      expect(dir.listSync(), isEmpty);
    } finally {
      await stream.dispose();
      await dir.delete(recursive: true);
    }
  });

  late PlaybackLedger ledger;
  setUp(() => ledger = PlaybackLedger(elapsed: () => now));

  test(
    'unknown, stale, future and exhausted capacities cannot fund writes',
    () {
      for (final capacity in [
        sample(system: null, process: null, physical: null, free: null),
        sample(system: 0, writable: null),
        sample(process: 0, retained: null),
        sample(at: Duration.zero),
        sample(at: const Duration(seconds: 16)),
      ]) {
        final result = ledger
            .open(PlaybackWriter.engine)
            .reserve(capacity, ram: gib, disk: gib);
        expect(result.ram, 0);
        expect(result.disk, 0);
      }
    },
  );

  test('current headroom limits all reservations, only charged reclaimable RAM is added back', () {
    final a = ledger.open(PlaybackWriter.engine);
    final b = ledger.open(PlaybackWriter.transport);
    expect(a.reserve(sample(), ram: 80 * mib).ram, 80 * mib);
    final low = sample(system: 42 * mib, reclaimed: 80 * mib);
    expect(b.reserve(low, ram: gib).ram, 10 * mib);
    expect(ledger.promisedRam, 90 * mib);
    expect(b.reserve(low, ram: gib).ram, 10 * mib);
    expect(ledger.promisedRam, 90 * mib);
    expect(b.reserve(sample(system: 0), ram: 1).ram, 0);
    a.close();
    expect(ledger.promisedRam, 0);
    expect(() => a.reserve(sample(), ram: 1), throwsStateError);
  });

  test('physical fallback is conservative at 2 GiB and severe pressure denies speculative work', () {
    for (final total in [2 * gib - 1, 2 * gib, 2 * gib + 1]) {
      final result = ledger.open(PlaybackWriter.engine);
      final grant = result.reserve(
        sample(system: null, process: null, physical: total),
        ram: gib,
      );
      expect(grant.ram, inInclusiveRange(1, 64 * mib));
      expect(grant.reason, contains('fallback'));
      result.close();
    }
    final main = ledger.open(PlaybackWriter.transport);
    final grant = main.reserve(sample(pressure: true), ram: gib, disk: gib);
    expect(grant.ram, 48 * mib);
    expect(grant.disk, 0);
    expect(grant.forward + grant.back, grant.ram);
    expect(grant.high, grant.forward);
    expect(grant.low, grant.high ~/ 2);
    main.close();
    final speculative = ledger.open(PlaybackWriter.preload);
    expect(speculative.reserve(sample(pressure: true), ram: 1, disk: 1).ram, 0);
  });

  test(
    'manual quota, unique volume commitments and unspent inactive bytes',
    () {
      final a = ledger.open(PlaybackWriter.transport);
      final b = ledger.open(PlaybackWriter.migration);
      final huge = 0x7fffffffffffffff;
      expect(a.reserve(sample(cap: 0), ram: 0, disk: huge).disk, 0);
      expect(
        a.reserve(sample(retained: 100, cap: 300), ram: 0, disk: huge).disk,
        200,
      );
      expect(
        b
            .reserve(
              sample(retained: 100, cap: 300, volume: 'other'),
              ram: 0,
              disk: huge,
            )
            .disk,
        0,
      );
      a.close();
      final tight = sample(free: 1536 * mib, retained: 2 * gib, inactive: gib);
      final proposal = b.reserve(tight, ram: 0, disk: huge);
      expect(proposal.disk, 0);
      expect(proposal.afterEviction, gib);
      expect(b.reserve(sample(), ram: 0, disk: huge).disk, 512 * mib);
      final c = ledger.open(PlaybackWriter.transport);
      expect(c.reserve(sample(), ram: 0, disk: 100).disk, 0);
      expect(c.reserve(sample(volume: 'other'), ram: 0, disk: 100).disk, 100);
      b.close();
      c.close();
      expect(ledger.promisedDisk, 0);
    },
  );

  test('a shared buffer is charged once until the last reader; generations never alias', () {
    final first = ledger.open(PlaybackWriter.transport, shared: 'key');
    final second = ledger.open(PlaybackWriter.transport, shared: 'key');
    expect(second.generation, greaterThan(first.generation));
    first.reserve(sample(), ram: 40, disk: 10);
    second.reserve(sample(), ram: 40, disk: 10);
    expect(ledger.promisedRam, 40);
    first.close();
    first.close();
    expect(ledger.promisedDisk, 10);
    second.close();
    expect(ledger.promisedRam, 0);
    expect(ledger.promisedDisk, 0);
  });

  test('a minimum chunk is atomic, invalid requests rejected and preload cannot consume the active share', () {
    final pre = ledger.open(PlaybackWriter.preload);
    final grant = pre.reserve(sample(), ram: gib, disk: gib);
    expect(grant.ram, lessThanOrEqualTo(12 * mib));
    final live = ledger.open(PlaybackWriter.engine);
    expect(
      live
          .reserve(sample(), ram: 90 * mib, minimumRam: 90 * mib, disk: 80)
          .disk,
      0,
    );
    expect(live.reserve(sample(), ram: 84 * mib).ram, 84 * mib);
    expect(() => live.reserve(sample(), ram: -1), throwsArgumentError);
  });

  test('a shared reader cannot release someone else’s allocation on a stale sample', () {
    final first = ledger.open(PlaybackWriter.transport, shared: 'key');
    final second = ledger.open(PlaybackWriter.transport, shared: 'key');
    first.reserve(sample(), ram: 50, disk: 10);
    final denied = second.reserve(sample(at: Duration.zero), ram: 10);
    expect(denied.reason, 'stale');
    expect(ledger.promisedRam, 50);
    expect(ledger.promisedDisk, 10);
    first.close();
    second.close();
  });

  test('real OS available RAM unlocks ceiling beyond the 64 MiB fallback cap', () {
    final fallbackOnly = sample(
      system: null,
      process: null,
      physical: (2.34 * gib).round(),
      rss: 484 * mib,
    );
    expect(fallbackOnly.ramAllowance(0), lessThanOrEqualTo(64 * mib));

    final measured = sample(
      system: 900 * mib,
      process: null,
      physical: (2.34 * gib).round(),
      rss: 484 * mib,
    );
    expect(measured.ramAllowance(0), 96 * mib);
  });

  test('HLS RAM exhaustion throws transport.memory.insufficient', () async {
    final dir = await Directory.systemTemp.createTemp('hls-mem-budget-');
    addTearDown(() => dir.delete(recursive: true));
    final stream = StreamSourceImpl(
      logger: MemoryLogger(),
      cacheDir: dir,
      fs: _Disk(),
      playbackGrants: ledger,
      residentBytes: () => 4 * gib,
    );
    addTearDown(stream.dispose);
    await expectLater(
      stream.open(
        SourceSpec(
          kind: SourceKind.hlsUrl,
          uri: Uri.parse('https://example.invalid/master.m3u8'),
        ),
      ),
      throwsA(
        isA<TransportFailure>().having(
          (e) => e.code,
          'code',
          'transport.memory.insufficient',
        ),
      ),
    );
    expect(ledger.promisedRam, 0);
  });
}
