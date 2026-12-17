import 'dart:math' as math;

import 'package:contracts/contracts.dart';

import 'playback_budget.dart';
import 'storage_policy.dart';

const _mib = 1024 * 1024;

/// The transport has already coalesced readers by SourceSpec. This lease
/// belongs to the underlying open, not to an individual reader.
final class HttpPlaybackBudget {
  HttpPlaybackBudget(
    this.ledger, {
    required this.totalRam,
    required this.resident,
  }) : _lease = ledger.open(PlaybackWriter.transport);

  final PlaybackLedger ledger;
  final PlaybackLease _lease;
  final int? totalRam;
  final int Function()? resident;

  // Allow for the probe, bounded tail and transfer copies outside the ring.
  static const flight = 4 * _mib;
  static const minimumRing = 4 * _mib;

  // aria2_ram_writer.patch fixes the hard ceiling on first registration at
  // twice the logical ring, including partial pieces and pending writes.
  static int nativeRing(PlaybackGrant grant) => (grant.ram - flight) ~/ 2;
  static const maxWindow = 256 * _mib;
  static const minWindow = 32 * _mib;
  int _held = 0;

  PlaybackCapacity _capacity({
    int? free,
    int? retained,
    int? cap,
    bool? safe,
  }) => PlaybackCapacity(
    sampledAt: ledger.now,
    volume: 'media',
    totalRam: totalRam,
    rss: resident?.call(),
    portableFallback: true,
    ceiling: ledger.ceilingFor(96 * _mib),
    pressure: ledger.activePressureCap,
    free: free,
    retained: retained,
    diskCap: cap,
    writeSafe: safe,
  );

  void beforeProbe() {
    _reserve(_capacity(), flight, 0, flight);
  }

  /// Keep an eight MiB standby ring charged for a disk-full migration.
  /// Never spend inactive cache bytes before eviction and a fresh probe.
  PlaybackGrant plan({
    required int? total,
    required int? free,
    required int? retained,
    required int? speed,
    required int? cap,
  }) {
    final sample = _capacity(
      free: free,
      retained: retained,
      cap: cap,
      safe: speed != null && speed >= diskSpeedFactor * defaultBytesPerSecond,
    );
    final size = total != null && total > 0 ? total : null;
    final target = size == null ? 0 : math.min(maxWindow, size);
    final minimum = math.min(minWindow, target);
    if (target > 0 &&
        cap != 0 &&
        sample.writeSafe == true &&
        !sample.pressure) {
      final disk = _reserve(
        sample,
        flight + 2 * 8 * _mib,
        target,
        flight + 2 * minimumRing,
      );
      if (disk.disk >= minimum) return disk;
    }
    final allowance = sample.ramAllowance(ledger.promisedRam);
    final ring = ledger.stopSpeculativeReads
        ? minimumRing
        : math.max(minimumRing, math.min(size ?? allowance, allowance));
    return _reserve(sample, 2 * ring + flight, 0, flight + 2 * minimumRing);
  }

  /// Re-evaluates process memory headroom before committing a disk-to-RAM
  /// migration, releasing the disk reservation and returning the bounded native
  /// ring size (or throwing [TransportFailure.memoryInsufficient] if denied).
  int migrate({int? total}) {
    final sample = _capacity(
      free: 0,
      retained: 0,
      cap: 0,
      safe: false,
    );
    final size = total != null && total > 0 ? total : null;
    final allowance = sample.ramAllowance(ledger.promisedRam);
    final ring = ledger.stopSpeculativeReads
        ? minimumRing
        : math.max(minimumRing, math.min(size ?? allowance, allowance));
    final grant = _reserve(
      sample,
      2 * ring + flight,
      0,
      flight + 2 * minimumRing,
    );
    return nativeRing(grant);
  }

  PlaybackGrant _reserve(
    PlaybackCapacity sample,
    int bytes,
    int disk,
    int minimum,
  ) {
    final total = sample.ramAllowance(ledger.promisedRam);
    final other = ledger.promisedRam - _held;
    final available = math.max(0, total - total ~/ 4 - other);
    final grant = _lease.reserve(
      sample,
      ram: math.min(bytes, available),
      disk: disk,
      minimumRam: minimum,
    );
    if (grant.ram < minimum) {
      throw const TransportFailure.memoryInsufficient(
        cause: 'Insufficient memory for the HTTP stream',
      );
    }
    _held = grant.ram;
    return grant;
  }

  void close() => _lease.close();
}

/// Leave space for rewind, both pinned index ranges and batched eviction.
int httpWindowAhead(int window, int? size) {
  if (size != null && size <= window) return size;
  return window ~/ 2 - math.min(4 * _mib, window ~/ 8);
}
