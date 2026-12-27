import 'dart:math' as math;

import 'package:core/core.dart' show AppLogger;
import 'package:platform_services/platform_services.dart' show PlaybackMemory;
import 'package:playback/playback.dart'
    show EngineCacheOwner, EngineCacheProfile;
import 'package:transport/transport.dart';

/// One real reservation per controller, retained while audio keep-alive pauses
/// the player. A replacement recalculates only after the previous file stops.
final class EngineCacheLease implements EngineCacheOwner {
  EngineCacheLease(
    this.ledger, {
    required this.totalRam,
    this.rss,
    this.systemAvailable,
    AppLogger? logger,
  }) : _owner = ledger.open(PlaybackWriter.engine),
       _logger = logger?.scoped('ledger'),
       _memory = PlaybackMemory(
         onPressureLevel: ledger.reportPressure,
         onLifecycle: (_) {},
       );

  final PlaybackLedger ledger;
  final PlaybackLease _owner;
  final AppLogger? _logger;
  final int? totalRam;
  final int Function()? rss;
  final int? Function()? systemAvailable;
  final PlaybackMemory _memory;

  @override
  int reserve({required bool transport, required int requested}) {
    final resident = rss?.call() ?? _memory.residentBytes;
    final sysRaw = systemAvailable?.call();
    final sys = sysRaw != null && totalRam != null
        ? math.min(sysRaw, math.max(0, totalRam! - resident))
        : sysRaw;
    final capacity = PlaybackCapacity(
      sampledAt: ledger.now,
      volume: 'media',
      portableFallback: true,
      systemAvailable: sys,
      totalRam: totalRam,
      rss: resident,
      pressure: ledger.activePressureCap,
      ceiling: ledger.ceilingFor(requested),
    );
    final target = capacity.ramAllowance(ledger.promisedRam);
    final wanted = transport ? target ~/ 4 : target;
    final grant = _owner.reserve(
      capacity,
      ram: wanted,
      minimumRam: EngineCacheProfile.minimumBytes,
    );
    if (grant.ram < EngineCacheProfile.minimumBytes) {
      // Roll back any lingering previous charge on this lease so a refused
      // reserve never leaks promisedRam.
      _owner.releaseCharge();
      final snapshot = ledger.snapshot(requestedBytes: requested);
      _logger?.warn(
        'Engine cache reserve refused (granted=${grant.ram} < min=${EngineCacheProfile.minimumBytes})',
        error: <String, Object?>{
          'reason': grant.reason,
          'transport': transport,
          'wantedBytes': wanted,
          'grantedBytes': grant.ram,
          'ledger': snapshot.toLogData(),
        },
      );
      return grant.ram;
    }
    if (grant.ram < wanted ||
        ledger.activePressureCap ||
        ledger.capacityStep < PlaybackLedger.maxCapacityStep) {
      final snapshot = ledger.snapshot(requestedBytes: requested);
      _logger?.info(
        'Engine cache reserve downgraded',
        data: <String, Object?>{
          'reason': grant.reason,
          'transport': transport,
          'wantedBytes': wanted,
          'grantedBytes': grant.ram,
          'ledger': snapshot.toLogData(),
        },
      );
    }
    return grant.ram;
  }

  @override
  void close() {
    _owner.close();
    _memory.dispose();
  }
}
