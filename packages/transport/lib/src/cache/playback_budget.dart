import 'dart:io';
import 'dart:math' as math;

import 'package:core/core.dart' show MemoryPressureLevel;

import 'storage_policy.dart';

const _mib = 1024 * 1024;
const _margin = 32 * _mib;
const _maxBytes = 0x7fffffffffffffff;

/// Best-effort OS available RAM probe (`MemAvailable` from `/proc/meminfo` on
/// Android/Linux). Returns `null` on platforms without `/proc/meminfo` or on
/// read errors so callers fall back to `totalRam`/`rss`.
int? readOsAvailableRamBytes() {
  if (!Platform.isAndroid && !Platform.isLinux) return null;
  try {
    final file = File('/proc/meminfo');
    if (!file.existsSync()) return null;
    for (final line in file.readAsLinesSync()) {
      if (line.startsWith('MemAvailable:')) {
        final match = RegExp(r'(\d+)').firstMatch(line);
        if (match != null) return int.parse(match.group(1)!) * 1024;
        break;
      }
    }
  } catch (_) {
    return null;
  }
  return null;
}

int _remaining(int bytes, int used) => bytes <= used ? 0 : bytes - used;
int _sum(int a, int b) => _maxBytes - a < b ? _maxBytes : a + b;

enum PlaybackWriter {
  engine,
  transport,
  inFlight,
  migration,
  rewind,
  history,
  preload,
}

/// All counters are bytes. Volume keys represent physical storage, not paths.
/// [retained] is the global user quota charge, including inactive files.
/// [inactive] is the deduplicated subset reclaimable on this volume only.
final class PlaybackCapacity {
  const PlaybackCapacity({
    required this.sampledAt,
    required this.volume,
    this.processAvailable,
    this.systemAvailable,
    this.totalRam,
    this.rss,
    this.chargedReclaimable = 0,
    this.pressure = false,
    this.portableFallback = false,
    this.ceiling = 96 * _mib,
    this.free,
    this.retained,
    this.inactive = 0,
    this.diskCap,
    this.writeSafe,
  });

  final Duration sampledAt;
  final Object volume;
  final int? processAvailable, systemAvailable, totalRam, rss;
  final int chargedReclaimable, ceiling;
  final bool pressure, portableFallback;
  final int? free, retained, diskCap;
  final int inactive;
  final bool? writeSafe;

  bool get _fallback => processAvailable == null && systemAvailable == null;

  int ramAllowance(int charged) {
    final cap = math.max(0, pressure ? math.min(ceiling, 48 * _mib) : ceiling);
    if (_fallback) {
      final total = totalRam;
      final resident = rss;
      if (total == null || resident == null) {
        // A missing probe is distinct from a measured lack of memory.
        if (!portableFallback || total == 0) return 0;
        return math.min(cap, (pressure ? 16 : 32) * _mib);
      }
      if (resident < 0) return 0;
      // This is a conservative estimate, not OS-reported process headroom.
      return math.min(
        math.min(cap, 64 * _mib),
        _remaining(total, resident) ~/ 32,
      );
    }
    final headroom = math.min(
      processAvailable ?? _maxBytes,
      systemAvailable ?? _maxBytes,
    );
    final credit = chargedReclaimable.clamp(0, charged);
    if (headroom <= 0) return 0;
    return math.min(cap, _remaining(_sum(headroom, credit), _margin));
  }

  ({int now, int after}) _disk(int volumePromises, int allPromises) {
    final held = retained;
    final writable = free;
    if (pressure ||
        writeSafe != true ||
        held == null ||
        held < 0 ||
        writable == null ||
        writable < 0) {
      return (now: 0, after: 0);
    }
    final cap = math.max(0, diskCap ?? defaultCapBytes);
    int available(int reclaimed) {
      final quota = _remaining(_remaining(cap, held - reclaimed), allPromises);
      final space = _remaining(
        _remaining(_sum(writable, reclaimed), reserveBytes),
        volumePromises,
      );
      return math.min(quota, space);
    }

    return (now: available(0), after: available(inactive.clamp(0, held)));
  }
}

final class PlaybackGrant {
  const PlaybackGrant(
    this.writer,
    this.generation,
    this.reason,
    this.ram,
    this.disk,
    this.afterEviction,
  );
  final PlaybackWriter writer;
  final String reason;
  final int generation, ram, disk;

  /// Informational only. Evict, remeasure and reserve again before spending.
  final int afterEviction;

  int get back => ram ~/ 5;
  int get forward => ram - back;
  int get high => forward;
  int get low => high ~/ 2;
}

typedef _Key = (PlaybackWriter, Object);
typedef _Charge = ({int ram, int disk, Object volume});

/// Immutable diagnostic entry for one active reservation in [PlaybackLedger].
final class PlaybackLeaseSnapshot {
  const PlaybackLeaseSnapshot({
    required this.writer,
    required this.generation,
    required this.ram,
    required this.disk,
  });

  final PlaybackWriter writer;
  final int generation;
  final int ram;
  final int disk;

  Map<String, Object?> toJson() => <String, Object?>{
    'writer': writer.name,
    'generation': generation,
    'ram': ram,
    'disk': disk,
  };
}

/// Immutable accounting snapshot of [PlaybackLedger] for structured logging.
final class PlaybackLedgerSnapshot {
  const PlaybackLedgerSnapshot({
    required this.promisedRam,
    required this.promisedDisk,
    required this.pressureLevel,
    required this.activePressureCap,
    required this.capacityStep,
    required this.activeLeases,
    this.requestedBytes,
  });

  final int promisedRam;
  final int promisedDisk;
  final MemoryPressureLevel pressureLevel;
  final bool activePressureCap;
  final int capacityStep;
  final List<PlaybackLeaseSnapshot> activeLeases;
  final int? requestedBytes;

  Map<String, Object?> toLogData() => <String, Object?>{
    'promisedRam': promisedRam,
    'promisedDisk': promisedDisk,
    'pressureLevel': pressureLevel.name,
    'pressureCap': activePressureCap,
    'capacityStep': capacityStep,
    'activeLeasesCount': activeLeases.length,
    'activeLeases': [for (final lease in activeLeases) lease.toJson()],
    if (requestedBytes != null) 'requestedBytes': requestedBytes,
  };
}

/// Synchronous bookkeeping on the app isolate. Each owner reserves before
/// allocation. An existing grant can shrink only after its owner has trimmed.
/// A migration or queued copy gets a distinct lease while both buffers live.
final class PlaybackLedger {
  PlaybackLedger({Duration Function()? elapsed}) {
    final clock = Stopwatch()..start();
    _elapsed = elapsed ?? () => clock.elapsed;
  }

  late final Duration Function() _elapsed;
  final _readers = <_Key, int>{};
  final _charges = <_Key, _Charge>{};
  final _generations = <_Key, int>{};
  int _next = 0;

  Duration get now => _elapsed();
  static const Duration headroomStepHold = Duration(seconds: 60);
  static const int maxCapacityStep = 4;

  Duration _pressureUntil = Duration.zero;
  MemoryPressureLevel _pressureLevel = MemoryPressureLevel.normal;
  int _capacityStep = maxCapacityStep;
  Duration? _stableHeadroomSince;
  final Set<void Function(MemoryPressureLevel level)> _pressureListeners =
      <void Function(MemoryPressureLevel level)>{};

  MemoryPressureLevel get pressureLevel => _pressureLevel;
  int get capacityStep => _capacityStep;

  /// True while recovering from pressure or inside the pressure hold window.
  bool get underPressure =>
      _pressureLevel != MemoryPressureLevel.normal ||
      now < _pressureUntil ||
      _capacityStep < maxCapacityStep;

  /// True when capacity samples should apply the tight pressure cap (`<= 48 MiB`).
  bool get activePressureCap =>
      _pressureLevel == MemoryPressureLevel.critical ||
      (now < _pressureUntil && _capacityStep <= 2);

  /// True on critical pressure when speculative reads must stop immediately.
  bool get stopSpeculativeReads =>
      _pressureLevel == MemoryPressureLevel.critical;

  void addPressureListener(
    void Function(MemoryPressureLevel level) listener,
  ) => _pressureListeners.add(listener);

  void removePressureListener(
    void Function(MemoryPressureLevel level) listener,
  ) => _pressureListeners.remove(listener);

  /// Maximum ceiling allowed for a requested ceiling under the current step.
  int ceilingFor(int requested) {
    final safe = math.max(0, requested);
    return switch (_capacityStep) {
      <= 0 => math.min(safe, 24 * _mib),
      1 => math.min(safe, 32 * _mib),
      2 => math.min(safe, 48 * _mib),
      3 => math.min(safe, math.max(48 * _mib, (safe * 3) ~/ 4)),
      _ => safe,
    };
  }

  /// Drops capacity immediately on memory pressure and resets the 60s
  /// stable-headroom recovery window. Repeated warnings remain monotonic/safe.
  void reportPressure([
    MemoryPressureLevel level = MemoryPressureLevel.warning,
  ]) {
    if (level == MemoryPressureLevel.normal) return;
    _stableHeadroomSince = null;
    _pressureUntil = now + headroomStepHold;
    if (level == MemoryPressureLevel.critical) {
      _pressureLevel = MemoryPressureLevel.critical;
      _capacityStep = 0;
    } else {
      if (_pressureLevel == MemoryPressureLevel.normal) {
        _pressureLevel = MemoryPressureLevel.warning;
        _capacityStep = math.min(_capacityStep, 2);
      } else if (_pressureLevel == MemoryPressureLevel.warning) {
        _capacityStep = math.max(1, _capacityStep - 1);
      }
    }
    for (final listener in _pressureListeners.toList()) {
      listener(_pressureLevel);
    }
  }

  bool _hasStableHeadroom(PlaybackCapacity sample) {
    final age = now - sample.sampledAt;
    if (age.isNegative ||
        age > const Duration(seconds: 10) ||
        (sample.pressure && !activePressureCap)) {
      return false;
    }
    if (!sample._fallback) {
      final headroom = math.min(
        sample.processAvailable ?? _maxBytes,
        sample.systemAvailable ?? _maxBytes,
      );
      return headroom >= _margin + 16 * _mib;
    }
    final total = sample.totalRam;
    final resident = sample.rss;
    if (total != null && resident != null) {
      if (total <= 0 || resident < 0) return false;
      return resident <= (total * 4) ~/ 5;
    }
    return sample.portableFallback && (total == null || total > 0);
  }

  /// Evaluates headroom at [now] and grows capacity by at most one step only
  /// after [headroomStepHold] (60s) of uninterrupted stable headroom.
  int recordHeadroom(PlaybackCapacity sample) {
    if (_capacityStep >= maxCapacityStep &&
        _pressureLevel == MemoryPressureLevel.normal &&
        now >= _pressureUntil) {
      _stableHeadroomSince = null;
      return _capacityStep;
    }
    if (!_hasStableHeadroom(sample)) {
      _stableHeadroomSince = null;
      return _capacityStep;
    }
    final since = _stableHeadroomSince ??= now;
    if (now - since < headroomStepHold) {
      return _capacityStep;
    }
    if (_capacityStep < maxCapacityStep) {
      _capacityStep++;
    }
    if (_capacityStep >= maxCapacityStep) {
      _pressureLevel = MemoryPressureLevel.normal;
      _pressureUntil = Duration.zero;
      _stableHeadroomSince = null;
    } else {
      if (_capacityStep >= 1) {
        _pressureLevel = MemoryPressureLevel.warning;
      }
      _pressureUntil = now + headroomStepHold;
      _stableHeadroomSince = now;
    }
    return _capacityStep;
  }
  int get promisedRam => _charges.values.fold(0, (n, c) => n + c.ram);
  int get promisedDisk => _charges.values.fold(0, (n, c) => n + c.disk);
  int get activeLeaseCount => _charges.length;

  /// Returns an immutable diagnostic snapshot of current reservations and
  /// memory-pressure state.
  PlaybackLedgerSnapshot snapshot({int? requestedBytes}) =>
      PlaybackLedgerSnapshot(
        promisedRam: promisedRam,
        promisedDisk: promisedDisk,
        pressureLevel: _pressureLevel,
        activePressureCap: activePressureCap,
        capacityStep: _capacityStep,
        activeLeases: List<PlaybackLeaseSnapshot>.unmodifiable([
          for (final entry in _charges.entries)
            PlaybackLeaseSnapshot(
              writer: entry.key.$1,
              generation: _generations[entry.key] ?? 0,
              ram: entry.value.ram,
              disk: entry.value.disk,
            ),
        ]),
        requestedBytes: requestedBytes,
      );

  /// Reclaims orphaned/stale reservations and clears suspend-era pressure-cap
  /// step reductions when resuming from background with zero active playback
  /// sessions. Returns the number of stale lease charges reclaimed.
  int reclaimIdleOnResume({required bool hasActiveSessions}) {
    if (hasActiveSessions) return 0;
    final reclaimed = _charges.length;
    _charges.clear();
    _pressureLevel = MemoryPressureLevel.normal;
    _pressureUntil = Duration.zero;
    _capacityStep = maxCapacityStep;
    _stableHeadroomSince = null;
    return reclaimed;
  }

  PlaybackLease open(PlaybackWriter writer, {Object? shared}) {
    final key = (writer, shared ?? Object());
    _readers[key] = (_readers[key] ?? 0) + 1;
    final generation = ++_next;
    _generations[key] = generation;
    return PlaybackLease._(this, key, generation);
  }

  void _clearCharge(_Key key) {
    _charges.remove(key);
  }

  void _release(_Key key) {
    final readers = _readers[key];
    if (readers == null) {
      _charges.remove(key);
      _generations.remove(key);
      return;
    }
    if (readers > 1) {
      _readers[key] = readers - 1;
      return;
    }
    _readers.remove(key);
    _charges.remove(key);
    _generations.remove(key);
  }

  PlaybackGrant _reserve(
    PlaybackLease lease,
    PlaybackCapacity sample,
    int ram,
    int disk,
    int minimumRam,
  ) {
    final key = lease._key;
    final writer = key.$1;
    final age = now - sample.sampledAt;
    final stale = age.isNegative || age > const Duration(seconds: 10);
    if (!stale) recordHeadroom(sample);
    final total = promisedRam;
    final previous = _charges[key];
    final others = total - (previous?.ram ?? 0);
    final volume = _charges.entries
        .where((e) => e.key != key && e.value.volume == sample.volume)
        .fold<int>(0, (n, e) => n + e.value.disk);
    final available = sample._disk(
      volume,
      promisedDisk - (previous?.disk ?? 0),
    );
    final budget = math.min(
      sample.ramAllowance(total),
      ceilingFor(sample.ceiling),
    );
    final optional = switch (writer) {
      PlaybackWriter.preload => 8,
      PlaybackWriter.history => 4,
      PlaybackWriter.rewind => 2,
      _ => 1,
    };
    final deny = stale || ((sample.pressure || stopSpeculativeReads) && optional > 1);
    final held = math.min(ram, _remaining(budget ~/ optional, others));
    final short = held < minimumRam;
    final grant = deny || short ? 0 : held;
    final writes = deny || short
        ? 0
        : math.min(disk, available.now ~/ optional);
    final reason = stale
        ? 'stale'
        : short
        ? 'minimum'
        : sample.pressure
        ? 'pressure'
        : sample._fallback
        ? 'fallback'
        : grant < ram || writes < disk
        ? 'limited'
        : 'granted';
    if (!stale && !short) {
      final shared = _readers[key]! > 1 && previous != null;
      if (shared && previous.volume != sample.volume) {
        throw StateError('A shared buffer cannot span volumes');
      }
      _charges[key] = (
        ram: shared ? math.max(previous.ram, grant) : grant,
        disk: shared ? math.max(previous.disk, writes) : writes,
        volume: sample.volume,
      );
    }
    return PlaybackGrant(
      writer,
      lease.generation,
      reason,
      grant,
      writes,
      deny || short ? 0 : math.min(disk, available.after ~/ optional),
    );
  }
}

final class PlaybackLease {
  PlaybackLease._(this._ledger, this._key, this.generation);
  final PlaybackLedger _ledger;
  final _Key _key;
  final int generation;
  bool _closed = false;

  PlaybackGrant reserve(
    PlaybackCapacity sample, {
    required int ram,
    int disk = 0,
    int minimumRam = 0,
  }) {
    if (_closed) throw StateError('Playback lease closed');
    if (ram < 0 || disk < 0 || minimumRam < 0) {
      throw ArgumentError('Playback byte requests must be nonnegative');
    }
    return _ledger._reserve(this, sample, ram, disk, minimumRam);
  }

  /// Releases any previously committed charge for this lease while keeping the
  /// lease open (used to roll back stale charges after a failed reservation).
  void releaseCharge() {
    if (_closed) return;
    _ledger._clearCharge(_key);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _ledger._release(_key);
  }
}
