import 'dart:async';
import 'dart:math' as math;

import 'package:core/core.dart';

import 'cache_budget.dart';

const int _mib = 1024 * 1024;
const int _gib = 1024 * _mib;

/// Free space the app never pushes the device below.
// ponytail: fixed 1.5 GiB (the spec's floor); upgrade to 5% of the volume
// total clamped to 1.5-4 GiB once a total-bytes probe exists in the shims.
const int reserveBytes = 3 * _gib ~/ 2;

/// Largest cache budget (the user's setting lowers it, never raises it).
const int defaultCapBytes = 20 * _gib;

/// The lowest cache limit any open disk-backed stream ever gets. Streams in
/// Streaming mode never use it: they live in memory ([torrentRingBytes],
/// [ramBudgetBytes]).
const int streamingFloorBytes = 256 * _mib;

/// The only remaining refusal: free space below the floor plus its safety.
const int streamingRefuseBelowBytes = 2 * streamingFloorBytes;

/// Free-space safety reserve kept available when starting or continuing a kept
/// download so the device is never pushed completely full.
const int keepDownloadReserveBytes = streamingRefuseBelowBytes;

/// Free-space threshold below which the Downloads screen gently recommends
/// deleting some downloaded titles to free up space.
const int lowDiskWarningBytes = 2 * _gib;

/// Whether [freeBytes] can hold [remainingBytes] plus [reserve].
bool hasSpaceForDownload({
  required int freeBytes,
  required int remainingBytes,
  int reserve = keepDownloadReserveBytes,
}) => freeBytes >= math.max(0, remainingBytes) + reserve;

/// Whether [freeBytes] is critically low enough to recommend clearing downloads.
bool isDiskLow(int freeBytes) => freeBytes < lowDiskWarningBytes;

/// Memory a streaming session may use: 10% of the machine's RAM, 64-512 MiB,
/// halved on a machine with 2 GiB or less.
// ponytail: total RAM <= 2 GiB stands in for Android isLowRamDevice (TV
// boxes); a platform probe for it replaces this when Android needs more.
int ramBudgetBytes(int totalRamBytes) {
  final tenth = totalRamBytes ~/ 10;
  final wanted = totalRamBytes <= 2 * _gib ? tenth ~/ 2 : tenth;
  return wanted.clamp(64 * _mib, 512 * _mib).toInt();
}

/// Memory window of one in-memory torrent: [ramBudget], but at least eight
/// pieces (a piece is stored whole). Only a huge piece length goes above 512 MiB.
int torrentRingBytes(int ramBudget, int pieceLength) =>
    math.max(math.min(ramBudget, 512 * _mib), 8 * pieceLength);

/// Stream rate assumed while the real bitrate is unknown (25 Mbit/s).
const int defaultBytesPerSecond = 25000000 ~/ 8;

/// The disk-speed gate needs this many times the stream rate.
const int diskSpeedFactor = 3;

/// How the cache serves a stream, chosen when it opens.
enum StorageMode {
  /// The whole file is downloaded and kept.
  fullFile,

  /// A window around the play head is kept.
  window,

  /// The stream (HTTP or torrent) lives in memory only, nothing on disk.
  streaming,
}

/// Disk the cache may use: half of what is free above the reserve (our own
/// cache counts as free, it is reusable), capped.
int storageBudget({required int free, required int ownUsed, int? userCapBytes}) {
  final cap = userCapBytes ?? defaultCapBytes;
  final disk = (free + ownUsed - reserveBytes) ~/ 2;
  return disk.clamp(0, math.max(0, cap)).toInt();
}

/// Mode for a stream given the [disk] budget. [current] applies the lower
/// "stay" thresholds so a mode is not left the moment it is only just kept.
/// [diskBytesPerSecond] is the measured write speed (null = unknown, no gate).
StorageMode chooseMode({
  required int disk,
  int? size,
  int? bytesPerSecond,
  int? diskBytesPerSecond,
  StorageMode? current,
  bool minimal = false,
}) {
  final b = bytesPerSecond ?? defaultBytesPerSecond;
  if (minimal) return StorageMode.streaming;
  if (diskBytesPerSecond != null && diskBytesPerSecond < diskSpeedFactor * b) {
    return StorageMode.streaming;
  }
  if (size != null && size > 0) {
    final need = current == StorageMode.fullFile ? size : size * 11 ~/ 10;
    if (disk >= need) return StorageMode.fullFile;
  }
  final need = current == StorageMode.window
      ? math.max(256 * _mib, 60 * b)
      : math.max(512 * _mib, 120 * b);
  return disk >= need ? StorageMode.window : StorageMode.streaming;
}

/// Damps the cache limit: lower is applied at once, higher only after it held
/// for [raiseHold], at most one raise per [raiseEvery], and never within
/// [fullLock] after a disk-full event. Never below [floor].
class LimitHysteresis {
  LimitHysteresis({
    required this._elapsed,
    required int initial,
    this.floor = streamingFloorBytes,
    this.raiseHold = const Duration(seconds: 60),
    this.raiseEvery = const Duration(minutes: 5),
    this.fullLock = const Duration(minutes: 10),
  }) : limit = math.max(initial, floor);

  final Duration Function() _elapsed;
  final int floor;
  final Duration raiseHold;
  final Duration raiseEvery;
  final Duration fullLock;

  /// The limit in force.
  int limit;
  Duration? _heldSince;
  int _heldMin = 0;
  Duration? _lastRaise;
  Duration? _lockedUntil;

  /// Feeds the latest wanted budget; returns the limit to use now.
  int update(int wanted) {
    final target = math.max(wanted, floor);
    final now = _elapsed();
    if (target <= limit) {
      _heldSince = null;
      limit = target;
      return limit;
    }
    if (_lockedUntil != null && now < _lockedUntil!) {
      _heldSince = null;
      return limit;
    }
    if (_heldSince == null) {
      _heldSince = now;
      _heldMin = target;
    } else {
      _heldMin = math.min(_heldMin, target);
    }
    final held = now - _heldSince! >= raiseHold;
    final spaced = _lastRaise == null || now - _lastRaise! >= raiseEvery;
    if (held && spaced) {
      limit = _heldMin;
      _lastRaise = now;
      _heldSince = null;
    }
    return limit;
  }

  /// Disk-full: drop to the floor and lock raises.
  int diskFull() {
    limit = floor;
    _heldSince = null;
    _lockedUntil = _elapsed() + fullLock;
    return limit;
  }
}

/// Errno / Win32 values of "no space left": POSIX ENOSPC 28; EDQUOT 122
/// (Linux, Android) and 69 (Apple); Windows ERROR_DISK_FULL 112 and
/// ERROR_HANDLE_DISK_FULL 39. lt_shim.cpp reports `error.value()` of the
/// file_error_alert unchanged (system or generic category, no category id).
bool isDiskFullErrno(int code) =>
    code == 28 || code == 122 || code == 69 || code == 112 || code == 39;

/// aria2 `ERROR_NOT_ENOUGH_DISK_SPACE`.
const int aria2DiskFullCode = 9;

/// Keeps [CacheBudget.limit] following the free space while streams are
/// open: one timer, every [slow] (every [fast] when less than 1 GiB is free
/// above the reserve), cancelled when the last disk-backed stream closes.
class StorageMonitor {
  StorageMonitor({
    required this.budget,
    required this.freeBytes,
    required this.userCapBytes,
    required this._logger,
    Duration Function()? elapsed,
    this.slow = const Duration(seconds: 30),
    this.fast = const Duration(seconds: 5),
  }) : _clock = Stopwatch()..start() {
    _elapsed = elapsed ?? (() => _clock.elapsed);
  }

  final CacheBudget budget;
  final int Function() freeBytes;
  final int? Function() userCapBytes;
  final Duration slow;
  final Duration fast;
  final AppLogger _logger;
  final Stopwatch _clock;
  late final Duration Function() _elapsed;
  LimitHysteresis? _hysteresis;
  Timer? _timer;
  int _attached = 0;
  int _pinned = 0;

  /// A disk-backed stream opened with [limit]. [pinnedToFloor] marks a
  /// Streaming-mode torrent: the limit stays at the floor while it is open.
  void attach(int limit, {bool pinnedToFloor = false}) {
    if (_attached == 0) {
      _hysteresis = LimitHysteresis(elapsed: _elapsed, initial: limit);
      budget.limit = _hysteresis!.limit;
      _schedule();
    } else {
      budget.limit = _hysteresis!.limit;
    }
    _attached++;
    if (pinnedToFloor) _pinned++;
  }

  void detach({bool pinnedToFloor = false}) {
    if (_attached == 0) return;
    _attached--;
    if (pinnedToFloor && _pinned > 0) _pinned--;
    if (_attached == 0) {
      _timer?.cancel();
      _timer = null;
      _hysteresis = null;
    }
  }

  bool get running => _timer != null;

  void _schedule() {
    _timer?.cancel();
    final free = freeBytes();
    final interval = free - reserveBytes < _gib ? fast : slow;
    _timer = Timer(interval, () => unawaited(_safeTick()));
  }

  Future<void> _safeTick() async {
    try {
      await tick();
      if (_attached > 0) _schedule();
    } on Object catch (error, stack) {
      _logger.error('Storage limit update failed', error: error, stack: stack);
    }
  }

  /// One recomputation of the limit.
  Future<void> tick() async {
    final h = _hysteresis;
    if (h == null) return;
    final wanted = _pinned > 0
        ? streamingFloorBytes
        : storageBudget(
            free: freeBytes(),
            ownUsed: await budget.usedBytes(),
            userCapBytes: userCapBytes(),
          );
    await _apply(h.update(wanted), 'free space changed');
  }

  /// A write hit a full disk: floor, lock raises, free what is closed and let
  /// every open stream evict behind its play head.
  Future<void> diskFull(String source) async {
    final h = _hysteresis;
    _logger.warn('Storage: disk full ($source) -> streaming floor');
    if (h == null) {
      budget.limit = streamingFloorBytes;
    } else {
      await _apply(h.diskFull(), 'disk full', quiet: true);
      return;
    }
    await budget.makeRoom(force: true);
    budget.reevaluateAll();
  }

  Future<void> _apply(int next, String reason, {bool quiet = false}) async {
    final before = budget.limit;
    if (next == before && !quiet) return;
    budget.limit = next;
    if (next != before) _logger.info('Storage: limit $before -> $next ($reason)');
    await budget.makeRoom(force: true);
    budget.reevaluateAll();
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}
