import 'dart:math' as math;

import 'package:contracts/contracts.dart';

import 'playback_budget.dart';
import 'storage_policy.dart';

const _mib = 1024 * 1024;

/// Per-ledger monotonic generation fence tracking active [HttpPlaybackBudget]
/// reservations so closing generation `N` deterministically revokes all
/// remaining leases belonging to generations `<= N` before `N + 1` reserves.
final class _BudgetFence {
  int nextGeneration = 0;
  int revokedThrough = 0;
  final Set<HttpPlaybackBudget> active = <HttpPlaybackBudget>{};
}

/// The transport has already coalesced readers by SourceSpec. This lease
/// belongs to the underlying open, not to an individual reader.
final class HttpPlaybackBudget {
  HttpPlaybackBudget(
    this.ledger, {
    required this.totalRam,
    required this.resident,
    int? generation,
  }) : generation = _assignGeneration(ledger, generation),
       _lease = ledger.open(PlaybackWriter.transport) {
    _fenceFor(ledger).active.add(this);
  }

  static final Expando<_BudgetFence> _fences = Expando<_BudgetFence>(
    'HttpPlaybackBudget.fences',
  );

  static _BudgetFence _fenceFor(PlaybackLedger ledger) =>
      _fences[ledger] ??= _BudgetFence();

  static int _assignGeneration(PlaybackLedger ledger, int? explicit) {
    final fence = _fenceFor(ledger);
    if (explicit == null) {
      return ++fence.nextGeneration;
    }
    if (explicit <= fence.revokedThrough) {
      throw StateError(
        'HTTP playback budget generation $explicit was revoked '
        '(revokedThrough=${fence.revokedThrough})',
      );
    }
    if (explicit > fence.nextGeneration) {
      fence.nextGeneration = explicit;
    }
    return explicit;
  }

  /// Highest generation assigned on [ledger] so far.
  static int currentGeneration(PlaybackLedger ledger) =>
      _fences[ledger]?.nextGeneration ?? 0;

  /// Highest generation revoked on [ledger] so far.
  static int revokedGeneration(PlaybackLedger ledger) =>
      _fences[ledger]?.revokedThrough ?? 0;

  /// Advances the monotonic generation counter on [ledger] without opening a lease.
  static int nextGeneration(PlaybackLedger ledger) =>
      ++_fenceFor(ledger).nextGeneration;

  /// Number of currently unclosed [HttpPlaybackBudget] instances on [ledger].
  static int activeCount(PlaybackLedger ledger) =>
      _fences[ledger]?.active.length ?? 0;

  /// Deterministically closes and revokes every active [HttpPlaybackBudget] on
  /// [ledger] belonging to generation `<= generation`.
  static int revokeThrough(PlaybackLedger ledger, int generation) {
    final fence = _fenceFor(ledger);
    if (generation > fence.revokedThrough) {
      fence.revokedThrough = generation;
    }
    if (generation > fence.nextGeneration) {
      fence.nextGeneration = generation;
    }
    final doomed = fence.active
        .where((budget) => budget.generation <= generation)
        .toList(growable: false);
    for (final budget in doomed) {
      budget.close();
    }
    return doomed.length;
  }

  final PlaybackLedger ledger;
  final int generation;
  final PlaybackLease _lease;
  final int? totalRam;
  final int Function()? resident;
  bool _closed = false;

  bool get isClosed => _closed;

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
    final fence = _fenceFor(ledger);
    if (_closed || generation <= fence.revokedThrough) {
      throw StateError(
        'HTTP playback budget generation $generation was revoked '
        '(revokedThrough=${fence.revokedThrough})',
      );
    }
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

  void close() {
    if (_closed) return;
    _closed = true;
    _held = 0;
    _fences[ledger]?.active.remove(this);
    _lease.close();
  }
}

/// Leave space for rewind, both pinned index ranges and batched eviction.
int httpWindowAhead(int window, int? size) {
  if (size != null && size <= window) return size;
  return window ~/ 2 - math.min(4 * _mib, window ~/ 8);
}
