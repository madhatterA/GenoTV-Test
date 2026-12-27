import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:playback/playback.dart' show EngineCacheProfile;
import 'package:transport/transport.dart';
import 'package:video_player/engine_cache_lease.dart';

const mib = 1024 * 1024;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('portable engine fallback leaves the HTTP ring its share', () {
    final ledger = PlaybackLedger();
    final engine = EngineCacheLease(ledger, totalRam: null, rss: () => 128 * mib);
    expect(engine.reserve(transport: true, requested: 64 * mib), 8 * mib);
    engine.close();
    expect(ledger.promisedRam, 0);
  });

  test('engine lease persists across pause, replaces its charge on reuse and closes once', () {
    final ledger = PlaybackLedger();
    final engine = EngineCacheLease(
      ledger,
      totalRam: 4 * 1024 * mib,
      rss: () => 256 * mib,
    );
    expect(engine.reserve(transport: true, requested: 64 * mib), 16 * mib);
    expect(ledger.promisedRam, 16 * mib);
    expect(engine.reserve(transport: false, requested: 64 * mib), 64 * mib);
    final second = EngineCacheLease(
      ledger,
      totalRam: 4 * 1024 * mib,
      rss: () => 256 * mib,
    );
    expect(second.reserve(transport: true, requested: 64 * mib), 0);
    engine.close();
    engine.close();
    expect(second.reserve(transport: true, requested: 64 * mib), 16 * mib);
    ledger.reportPressure();
    expect(second.reserve(transport: true, requested: 64 * mib), 12 * mib);
    second.close();
    expect(ledger.promisedRam, 0);
  });

  test(
    'post-suspend resume reclaims stale leases and restores full 16 MiB grant while logging refusals',
    () {
      final log = MemoryLogger();
      final ledger = PlaybackLedger();
      // Simulate stale transport lease + background pressure warnings during sleep.
      final orphan = ledger.open(PlaybackWriter.transport);
      orphan.reserve(
        PlaybackCapacity(
          sampledAt: ledger.now,
          volume: 'media',
          portableFallback: true,
          totalRam: 4 * 1024 * mib,
          rss: 190 * mib,
        ),
        ram: 32 * mib,
        minimumRam: 12 * mib,
      );
      ledger.reportPressure(MemoryPressureLevel.warning);
      ledger.reportPressure(MemoryPressureLevel.warning);
      expect(ledger.capacityStep, 1);

      // Before resume reclaim, a new engine reserve fails (< 1 MiB) and logs full ledger snapshot.
      final refused = EngineCacheLease(
        ledger,
        totalRam: 4 * 1024 * mib,
        rss: () => 190 * mib,
        logger: log,
      );
      final beforeResume = refused.reserve(transport: false, requested: 150 * mib);
      expect(beforeResume, lessThan(EngineCacheProfile.minimumBytes));
      final warnRecord = log.records.lastWhere((r) => r.level == LogLevel.warn);
      expect(warnRecord.scope, contains('ledger'));
      final errMap = warnRecord.error as Map<String, Object?>;
      final ledgerMap = errMap['ledger'] as Map<String, Object?>;
      expect(ledgerMap['promisedRam'], 32 * mib);
      expect(ledgerMap['pressureCap'], isTrue);
      expect(ledgerMap['requestedBytes'], 150 * mib);
      expect(ledgerMap['activeLeasesCount'], 1);
      refused.close();

      // Resume with zero active playback sessions reclaims orphaned leases and clears sleep pressure.
      expect(ledger.reclaimIdleOnResume(hasActiveSessions: true), 0);
      expect(ledger.promisedRam, 32 * mib);
      final reclaimed = ledger.reclaimIdleOnResume(hasActiveSessions: false);
      expect(reclaimed, 1);
      expect(ledger.promisedRam, 0);
      expect(ledger.capacityStep, PlaybackLedger.maxCapacityStep);
      expect(ledger.activePressureCap, isFalse);

      // Post-resume HTTP/torrent reserve gets full 16 MiB grant again.
      final recovered = EngineCacheLease(
        ledger,
        totalRam: 4 * 1024 * mib,
        rss: () => 190 * mib,
        logger: log,
      );
      expect(recovered.reserve(transport: true, requested: 150 * mib), 16 * mib);
      recovered.close();
      // Closing the already-reclaimed orphan lease later is safe and idempotent.
      orphan.close();
      expect(ledger.promisedRam, 0);
    },
  );

  test(
    'low-RAM TV with MemAvailable grants engine cache alongside a 72 MiB torrent lease',
    () {
      final ledger = PlaybackLedger();
      final transportLease = ledger.open(PlaybackWriter.transport);
      // Matches the 2.5 GiB Android TV (G08_4K_GB) state from F6:
      // transport gets 3/4 * 96 MiB = 72 MiB when MemAvailable is known.
      final transportGrant = transportLease.reserve(
        PlaybackCapacity(
          sampledAt: ledger.now,
          volume: 'media',
          portableFallback: true,
          systemAvailable: 900 * mib,
          totalRam: 2510 * mib,
          rss: 557 * mib,
          ceiling: 96 * mib,
        ),
        ram: 72 * mib,
        minimumRam: 12 * mib,
      );
      expect(transportGrant.ram, 72 * mib);

      final engine = EngineCacheLease(
        ledger,
        totalRam: 2510 * mib,
        rss: () => 580 * mib,
        systemAvailable: () => 900 * mib,
      );
      final granted = engine.reserve(transport: true, requested: 150 * mib);
      expect(granted, greaterThanOrEqualTo(EngineCacheProfile.minimumBytes));
      engine.close();
      transportLease.close();
    },
  );
}
