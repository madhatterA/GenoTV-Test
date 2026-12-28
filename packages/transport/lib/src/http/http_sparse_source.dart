import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import '../cache/cache_budget.dart';
import '../cache/cache_governor.dart';
import '../cache/fs_native.dart';
import '../cache/http_read_window.dart';
import '../cache/range_ops.dart';
import '../cache/storage_policy.dart' show isDiskFullErrno;
import '../open_timing.dart';
import '../server/sparse_source.dart';
import 'aria2_backend.dart';
import 'block_disk_store.dart';
import 'ffi/aria2_ffi_backend.dart' show Aria2FfiBackend;
import 'ffi/aria2_ffi_session.dart' show Aria2RamStore;
import 'origin_lane.dart' show isPermanentAuthCause;

/// Reads aria2's partial output only after the backend marks pieces complete.
class HttpSparseSource implements SparseSource, TransportStatsProvider {
  HttpSparseSource({
    required this.file,
    required this.totalBytes,
    RangeSet? available,
    this.backend,
    this.jobId,
    this.logger,
    this.timing,
    this.ram,
    this.readWindow,
    this.readThroughDelay = const Duration(milliseconds: 300),
    this.stallTimeout = const Duration(seconds: 8),
    this.onDiskFailure,
    this.pressure,
    this.criticalPressure,
  }) : _available = available ?? RangeSet.empty() {
    _noteDownloaded(_available);
  }
  final File file;

  /// The stream's bytes live in this memory store instead of [file] (no disk budget, or a full disk).
  Aria2RamStore? ram;
  late final BlockDiskStore _diskStore = BlockDiskStore(file.path);
  final HttpReadWindow? readWindow;
  @override
  int? totalBytes;
  final Aria2Backend? backend;
  final String? jobId;
  final AppLogger? logger;
  final OpenTiming? timing;
  final Future<void> Function()? onDiskFailure;
  final bool Function()? pressure;
  final bool Function()? criticalPressure;

  /// A reader that has waited this long with no new bytes arriving gets a direct origin read-through.
  final Duration readThroughDelay;

  /// With no new bytes at all for this long a waiting reader restarts the download; the third restart
  /// without progress fails the stream with a [TransportFailure] instead of buffering forever.
  final Duration stallTimeout;
  static const int _maxRestarts = 3;
  static const Duration _tick = Duration(milliseconds: 100);
  RangeSet _available;

  /// Every byte this stream has had on disk since it opened, evicted or not:
  /// the cache limit frees bytes behind the play head, so the on-disk set
  /// stays about one window long while the download really progresses.
  RangeSet _everDownloaded = RangeSet.empty();
  final StreamController<void> _changed = StreamController<void>.broadcast();
  Timer? _poller;
  StreamSubscription<RangeSet>? _availabilityEvents;
  Object? _failure;
  TransportFailure? _stall;
  bool _disposed = false;
  CacheGovernor? _governor;
  FsNative? _fs;
  final Set<_ReaderHandle> _readers = <_ReaderHandle>{};
  int _activeIoReaders = 0;
  int _waitingExclusive = 0;
  bool _ioExclusive = false;
  final List<Completer<void>> _ioWaiters = <Completer<void>>[];
  int _availabilityEpoch = 0;
  int _seekGeneration = 0;
  int get seekGeneration => _seekGeneration;
  int _evicting = 0;
  bool _migratingToRam = false;
  bool _diskFrozen = false;
  Completer<void>? _migrationGate;
  int _logicalOffset = 0;

  void _wakeIoWaiters() {
    if (_ioWaiters.isEmpty) return;
    final waiters = List<Completer<void>>.of(_ioWaiters);
    _ioWaiters.clear();
    for (final c in waiters) {
      if (!c.isCompleted) c.complete();
    }
  }

  Future<T> _withReadIo<T>(Future<T> Function() body) async {
    while (_ioExclusive || _waitingExclusive > 0) {
      final c = Completer<void>();
      _ioWaiters.add(c);
      await c.future;
    }
    _activeIoReaders++;
    try {
      return await body();
    } finally {
      _activeIoReaders--;
      if (_activeIoReaders == 0) _wakeIoWaiters();
    }
  }

  Future<T> _withExclusiveIo<T>(Future<T> Function() body) async {
    _waitingExclusive++;
    try {
      while (_ioExclusive || _activeIoReaders > 0) {
        final c = Completer<void>();
        _ioWaiters.add(c);
        await c.future;
      }
      _ioExclusive = true;
      try {
        return await body();
      } finally {
        _ioExclusive = false;
        _wakeIoWaiters();
      }
    } finally {
      _waitingExclusive--;
      if (!_ioExclusive && _waitingExclusive == 0) _wakeIoWaiters();
    }
  }

  /// Reader offset to preserve across disk-to-RAM migration.
  int get migrationOffset {
    final size = totalBytes;
    final base = math.max(_governor?.playHead ?? 0, _logicalOffset);
    int? activeNear;
    for (final reader in _readers) {
      final pos = reader.offset;
      if ((pos - base).abs() <= 16 * 1024 * 1024) {
        activeNear = activeNear == null ? pos : math.min(activeNear, pos);
      }
    }
    final offset = activeNear ?? base;
    if (size == null || size <= 0) return math.max(0, offset);
    return offset.clamp(0, size - 1);
  }

  /// The main download is paused (cache limit reached or a seek window).
  bool paused = false;

  /// Ranges were punched out of [file]: it is no longer a reusable prefix.
  bool hasEvicted = false;
  double _bytesPerSecond = 0;
  int _peersOrConnections = 0;
  double get bytesPerSecond => _bytesPerSecond;
  int get peersOrConnections => _peersOrConnections;
  bool get keepFull => _governor?.keepFull ?? false;
  bool get inRam => _governor?.inRam ?? ram != null;
  void setKeepFull(bool value) => _governor?.setKeepFull(value);
  @override
  RangeSet get available => _available;
  Object? get failure => _failure;

  /// The origin is unreachable and the backend is retrying; null while bytes
  /// flow.
  TransportFailure? get stall => _stall ?? _watchdogStall;

  /// A half-open origin never errors, so the backend reports no outage: the idle watchdog below declares
  /// it once a waiting reader has had no bytes for [stallTimeout], and clears it when bytes flow again.
  TransportFailure? _watchdogStall;
  void startMonitoring() {
    if (_poller != null || backend == null || jobId == null) return;
    _availabilityEvents = backend!
        .availabilityChanges(jobId!)
        .listen(updateAvailability);
    _poller = Timer.periodic(const Duration(milliseconds: 500), (_) => _poll());
    unawaited(_poll());
  }

  /// Keeps this stream inside [budget]'s limit: stops the download once the
  /// ahead window is full and frees data outside the play-head window.
  void enableCacheLimit({
    required CacheBudget budget,
    required FsNative fs,
    required AppLogger logger,
    Future<void> Function(int stop)? onClosing,
    RamLimits? ramLimits,
    int? diskWindow,
  }) {
    _fs = fs;
    final store = ram;
    _governor = CacheGovernor(
      budget: budget,
      totalBytes: () => totalBytes,
      available: () => _available,
      measuredUsed: store != null
          ? () => store.bytes
          : () => backend!.reservedBytes(jobId!),
      evictBatchBytes: store != null
          ? ramEvictBatch
          : diskWindow != null ? 4 * 1024 * 1024 : budget.batchFor(16 * 1024 * 1024),
      evict: _evict,
      limitAhead: _limitAhead,
      logger: logger,
      onClosing: onClosing,
      ram: ramLimits,
      diskWindow: diskWindow,
      httpWindow: readWindow,
      pressure: pressure,
      criticalPressure: criticalPressure,
    );
  }

  /// Applies a system memory pressure reaction cleanly: stops speculative reads
  /// on critical pressure and triggers cache window/rewind trimming.
  Future<void> onMemoryPressure(MemoryPressureLevel level) async {
    if (_disposed) return;
    if (level == MemoryPressureLevel.critical &&
        backend != null &&
        jobId != null) {
      final b = backend!;
      if (b is Aria2FfiBackend) {
        await b.cancelSpeculative(jobId!);
      } else {
        await b.setPaused(jobId!, paused: true);
      }
    }
    _governor?.reevaluate();
  }

  /// Memory evicts in 1 MiB steps (the store frees whole 1 MiB chunks).
  static const int ramEvictBatch = 1024 * 1024;

  /// Called only after continuity and RAM grant are proven, immediately before
  /// the backend deletes the disk partial file: waits for active chunk reads and
  /// closes all open [RandomAccessFile] handles so no file is deleted under a reader.
  Future<void> prepareRamMigration() async {
    _diskFrozen = true;
    await _availabilityEvents?.cancel();
    _availabilityEvents = null;
    await _withExclusiveIo(() async {
      _migratingToRam = true;
      _migrationGate ??= Completer<void>();
      _availabilityEpoch++;
      for (final reader in _readers.toList()) {
        await reader.closeHandle();
      }
    });
  }

  /// Releases any paused migration state after a failed migration attempt.
  void abortRamMigration() {
    _migratingToRam = false;
    final gate = _migrationGate;
    _migrationGate = null;
    if (gate != null && !gate.isCompleted) gate.complete();
    if (!_changed.isClosed) _changed.add(null);
  }

  /// Records a terminal failure (e.g. failed migration continuity or denied RAM grant)
  /// so waiting and active readers fail visibly without reading stale partial data.
  void fail(Object error, {bool clearAvailable = false}) {
    _diskFrozen = true;
    _migratingToRam = false;
    _failure = error;
    _availabilityEpoch++;
    if (clearAvailable) {
      _available = RangeSet.empty();
    }
    final gate = _migrationGate;
    _migrationGate = null;
    if (gate != null && !gate.isCompleted) gate.complete();
    if (!_changed.isClosed) _changed.add(null);
  }

  /// Disk full: the backend has moved the download to [store]. Everything on disk is forgotten; the
  /// governor now bounds memory and fetches again from the play head.
  Future<void> moveToRam(
    Aria2RamStore store,
    RamLimits limits, {
    int? resumeFrom,
  }) async {
    final size = totalBytes;
    if (size == null || size <= 0) {
      throw const TransportFailure.httpNoRangeSupport(
        cause: 'cannot migrate stream without total size and range support',
      );
    }
    await _withExclusiveIo(() async {
      for (final reader in _readers.toList()) {
        await reader.closeHandle();
      }
      ram = store;
      _available = RangeSet.empty();
      _availabilityEpoch++;
      _migratingToRam = false;
      _governor?.enterRam(
        ram: limits,
        used: () => store.bytes,
        evictBatch: ramEvictBatch,
      );
      final gate = _migrationGate;
      _migrationGate = null;
      if (gate != null && !gate.isCompleted) gate.complete();
    });
    if (!_disposed && backend != null && jobId != null) {
      await _availabilityEvents?.cancel();
      _availabilityEvents = backend!
          .availabilityChanges(jobId!)
          .listen(updateAvailability);
    }
    if (!_changed.isClosed) _changed.add(null);
    final governor = _governor;
    if (governor != null) {
      await governor.seekTo((resumeFrom ?? migrationOffset).clamp(0, size - 1));
    }
    if (!_disposed && _poller != null) {
      unawaited(_poll());
    }
  }

  Future<void> _limitAhead(int head, int aheadBytes) async {
    if (_disposed || backend == null || jobId == null) return;
    final gen = _seekGeneration;
    final size = totalBytes;
    if (size == null || size <= 0 || head >= size) return;
    if (aheadBytes <= 0) {
      await backend!.setPaused(jobId!, paused: true);
      return;
    }
    if (aheadBytes >= size) {
      // The whole file fits: fetch from the play head to the end, then the
      // part before it.
      final whole = ByteRange(0, size - 1);
      if (_available.containsRange(whole)) return;
      final tail = ByteRange(head, size - 1);
      if (_disposed || gen != _seekGeneration) return;
      await backend!.changeWindow(
        jobId!,
        _available.containsRange(tail) ? whole : tail,
        updateAhead: true,
        copyAll: true,
      );
      return;
    }
    if (_disposed || gen != _seekGeneration) return;
    await backend!.changeWindow(
      jobId!,
      ByteRange(head, (head + aheadBytes - 1).clamp(head, size - 1)),
      updateAhead: true,
    );
  }

  Future<void> _evict(List<ByteRange> ranges) async {
    if (_disposed || backend == null || jobId == null || _migratingToRam) {
      return;
    }
    final store = ram;
    if (store == null && _diskFrozen) return;
    _evicting++;
    _availabilityEpoch++;
    try {
      if (store == null && !hasEvicted) {
        try {
          // Persist before punching: a crash must not reopen aria2's stale bits.
          await File('${file.path}.evicted').writeAsString('1', flush: true);
          hasEvicted = true;
        } on FileSystemException catch (error) {
          if (error.osError != null &&
              isDiskFullErrno(error.osError!.errorCode)) {
            _diskFrozen = true;
            unawaited(onDiskFailure?.call());
          }
          return;
        }
      }
      for (final rawRange in ranges) {
        if (_disposed || _migratingToRam || !identical(ram, store)) return;
        var safeSet = RangeSet.empty().add(rawRange);
        for (final reader in _readers) {
          final from = math.max(0, reader.offset - 256 * 1024);
          final to = reader.offset + 256 * 1024 - 1;
          safeSet = subtractRange(safeSet, ByteRange(from, to));
        }
        for (final range in safeSet.ranges) {
          if (_disposed || _migratingToRam || !identical(ram, store)) return;
          // Hide the range before punching so no reader starts on bytes about to
          // vanish. forget() is queued behind any status poll already running,
          // so a stale poll cannot bring the range back.
          await backend!.forget(jobId!, range);
          await _withExclusiveIo(() async {
            if (_disposed ||
                _migratingToRam ||
                !identical(ram, store) ||
                (store == null && _diskFrozen)) {
              return;
            }
            for (final reader in _readers) {
              if (reader.offset >= range.start &&
                  reader.offset <= range.endInclusive) {
                return;
              }
            }
            _available = subtractRange(_available, range);
            _availabilityEpoch++;
            if (store != null) {
              store.drop(range.start, range.length);
            } else if (_diskStore.existsSync()) {
              await _diskStore.evict(range);
            } else {
              _fs!.punchHole(file.path, range.start, range.length);
            }
            hasEvicted = true;
          });
        }
      }
    } finally {
      _evicting--;
    }
    if (hasEvicted && _evicting == 0 && !_disposed) unawaited(_poll());
    if (!_changed.isClosed) _changed.add(null);
  }

  /// One on-demand read of aria2's live counters (speed, connections).
  @override
  Future<TransportStats> readStats() async {
    _check();
    final status = await backend!.status(jobId!);
    _noteDownloaded(status.available);
    return TransportStats(
      downloadBytesPerSecond: status.bytesPerSecond,
      downloadedBytes: _everDownloaded.ranges.fold<int>(
        0,
        (sum, r) => sum + r.length,
      ),
      totalBytes: totalBytes ?? status.totalBytes,
      connections: status.peersOrConnections,
    );
  }

  // One status poll at a time: with a slow disk a poll (it copies the window
  // into the file) outlasts the 500 ms timer, and stacked polls would queue
  // every seek's window change behind minutes of status work.
  bool _polling = false;
  DateTime? _originWaitUntil;

  Future<void> _poll() async {
    if (_polling || _disposed || backend == null || jobId == null) return;
    _polling = true;
    final epoch = _availabilityEpoch;
    final storeBefore = ram;
    try {
      final status = await backend!.status(jobId!);
      if (_disposed) return;
      final complete =
          totalBytes != null &&
          totalBytes! > 0 &&
          _available.containsRange(ByteRange(0, totalBytes! - 1));
      final allowAvailability =
          !complete &&
          status.available.ranges.isNotEmpty &&
          epoch == _availabilityEpoch &&
          _evicting == 0 &&
          !_migratingToRam &&
          identical(ram, storeBefore);
      var changed = allowAvailability && !_sameRanges(status.available, _available);
      if (allowAvailability) {
        _available = status.available;
        _noteDownloaded(_available);
      }
      paused = status.paused;
      _originWaitUntil = status.waitUntil;
      final speedChanged =
          (status.bytesPerSecond - _bytesPerSecond).abs() >= 1024 ||
          (status.bytesPerSecond == 0 && _bytesPerSecond != 0) ||
          (status.bytesPerSecond > 0 && _bytesPerSecond == 0);
      if (speedChanged) {
        _bytesPerSecond = status.bytesPerSecond;
        changed = true;
      }
      if (status.peersOrConnections != _peersOrConnections) {
        _peersOrConnections = status.peersOrConnections;
        changed = true;
      }
      if (totalBytes == null && status.totalBytes != null) {
        totalBytes = status.totalBytes;
        changed = true;
      }
      if (status.error != null) {
        _failure = status.error;
        changed = true;
      }
      if (status.stall?.code != _stall?.code) {
        _stall = status.stall;
        changed = true;
      }
      if (_disposed) return;
      if (changed && !_changed.isClosed) _changed.add(null);
      _governor?.poke();
    } catch (error) {
      _failure = error;
      if (!_changed.isClosed) _changed.add(null);
    } finally {
      _polling = false;
    }
  }

  void _noteDownloaded(RangeSet now) {
    for (final range in now.ranges) {
      _everDownloaded = _everDownloaded.add(range);
    }
  }

  void updateAvailability(RangeSet next) {
    if (_disposed || _migratingToRam || _evicting > 0 || _failure != null) {
      return;
    }
    if (_available == next) return;
    _available = next;
    _noteDownloaded(next);
    if (!_changed.isClosed) _changed.add(null);
  }

  /// Parked [waitFor] calls. One download window serves one place at a time,
  /// so only the newest reader steers it: a player that streams from byte 0
  /// and also reads the index at the file end would otherwise drag the window
  /// back and forth and starve the newcomer until the range server's timeout.
  final List<_Wait> _waiters = [];
  bool _movingWindow = false;

  Future<void> _steer(ByteRange demand, {required int generation}) async {
    final bounded = readWindow != null;
    if (bounded) _movingWindow = true;
    try {
      if (_disposed || generation != _seekGeneration) return;
      await backend!.changeWindow(jobId!, demand);
    } catch (error) {
      if (_disposed || generation != _seekGeneration) return;
      _failure = error;
      if (!_changed.isClosed) _changed.add(null);
    } finally {
      if (bounded) {
        _movingWindow = false;
        // Re-evaluate the newest waiter instead of queuing stale seeks.
        if (!_changed.isClosed) _changed.add(null);
      }
    }
  }
  int _waitOrder = 0;
  // Minimum reader order allowed to steer the download window after an
  // uncached seek, so a pre-seek reader can never reclaim the window while
  // the post-seek reader briefly leaves [_waiters] between chunks.
  int _steerFloorOrder = 0;

  /// Where the last seek landed. Until a read arrives near it (or 15 s pass),
  /// a read for missing bytes far from it is a leftover of the old position:
  /// the player's demuxer is parked on it and cannot run its seek until it
  /// returns, so it is refused instead of steering the window back.
  int? _hintOffset;
  final Stopwatch _hintAge = Stopwatch();
  static const _hintBehind = 48 * 1024 * 1024;
  static const _hintAhead = 64 * 1024 * 1024;
  static const _hintLife = Duration(seconds: 15);
  static const _reanchorDelta = 1024 * 1024;

  /// Start of the read just refused as superseded. ffmpeg reconnects at that same byte; refusing the
  /// reconnect too turned a one-time "end this read" into a hard EOF (bug_history 2026-11-11 P14).
  int? _refusedStart;

  /// When mpv issues an authoritative HTTP Range request at the real container
  /// cue offset after a seek, immediately supersede any speculative linear
  /// [seekHint] window so the speculative window never competes with or evicts
  /// the active mpv read offset.
  bool _acceptAuthoritativeSeekRead(ByteRange range) {
    final hint = _hintOffset;
    if (hint == null) return false;
    if (_hintAge.elapsed > _hintLife) {
      _hintOffset = null;
      _steerFloorOrder = 0;
      return false;
    }
    if (range.start >= hint - _hintBehind && range.start <= hint + _hintAhead) {
      _hintOffset = null;
      if (range.start < hint || (range.start - hint).abs() >= _reanchorDelta) {
        _seekGeneration++;
        _logicalOffset = range.start;
        _lastThroughOffset = null;
        _sinceThrough
          ..stop()
          ..reset();
        readWindow?.seek(range.start, held: _available.containsRange(range));
        if (_governor != null) {
          unawaited(_governor!.seekTo(range.start, authoritative: true));
        }
      }
      return true;
    }
    return false;
  }

  bool _superseded(ByteRange range) {
    if (_hintOffset == null) return false;
    if (_acceptAuthoritativeSeekRead(range)) return false;
    if (_hintOffset == null) return false;
    return !_available.containsRange(range);
  }

  // Time since a byte last arrived at the waiting reader's first missing byte, and what was restarted.
  final Stopwatch _idle = Stopwatch();
  final Stopwatch _sinceThrough = Stopwatch();
  int? _lastThroughOffset;
  int _progressMark = 0;
  int _restarts = 0;

  /// Makes a waiting reader's bytes arrive: after [readThroughDelay] with nothing arriving, a direct origin
  /// read-through from the first missing byte; after [stallTimeout], a restart; after the last restart, failure.
  Future<void> _unstick(ByteRange range, {required int generation}) async {
    if (_failure != null || _migratingToRam || (_diskFrozen && ram == null)) {
      return;
    }
    if (generation != _seekGeneration) return;
    final backend = this.backend;
    final id = jobId;
    if (backend == null || id == null) return;
    final size = totalBytes;
    if (size != null &&
        size > 0 &&
        _available.firstGapFrom(range.start).start >= size) {
      return;
    }
    // Progress is bytes arriving at the waiting reader's first missing byte: bytes landing elsewhere (the
    // download still filling the old position after a seek) must not keep resetting the stall clock.
    final downloaded = _available.firstGapFrom(range.start).start;
    if (downloaded != _progressMark) {
      _progressMark = downloaded;
      _idle
        ..reset()
        ..start();
      _restarts = 0;
      if (_watchdogStall != null) {
        _watchdogStall = null;
        if (!_changed.isClosed) _changed.add(null);
      }
      return;
    }
    final offset = _available.firstGapFrom(range.start).start.clamp(0, (size ?? 1) - 1);
    try {
      // The origin asked to wait (Retry-After): silence until then is expected,
      // and asking again early only extends the ban (log 2026-11-09 APP-10).
      final wait = _originWaitUntil;
      if (wait != null && DateTime.now().isBefore(wait)) {
        _idle
          ..reset()
          ..start();
        return;
      }
      if (_idle.elapsed >= stallTimeout) {
        if (_restarts >= _maxRestarts) {
          _failure = TransportFailure.httpUnreachable(
            cause:
                'no data from the origin for ${stallTimeout.inSeconds} s after $_restarts restarts '
                '(${backend.describe(id)})',
          );
          logger?.warn('stream stalled for good at $offset', error: _failure);
          if (!_changed.isClosed) _changed.add(null);
          return;
        }
        _restarts++;
        if (_watchdogStall == null) {
          _watchdogStall = TransportFailure.httpUnreachable(
            cause: 'no data from the origin for ${stallTimeout.inSeconds} s',
          );
          if (!_changed.isClosed) _changed.add(null);
        }
        _idle
          ..reset()
          ..start();
        final state = backend.describe(id);
        logger?.warn(
          'no bytes for ${stallTimeout.inSeconds} s at $offset, restart $_restarts/$_maxRestarts: $state',
        );
        timing?.mark('stall restart $_restarts at $offset');
        await backend.restart(id, offset);
        return;
      }
      final throughAdvanced =
          _lastThroughOffset != null && offset != _lastThroughOffset;
      final throughReady =
          !_sinceThrough.isRunning ||
          _sinceThrough.elapsed >= const Duration(seconds: 1) ||
          throughAdvanced;
      if (_idle.elapsed >= readThroughDelay && throughReady) {
        _lastThroughOffset = offset;
        _sinceThrough
          ..reset()
          ..start();
        await backend.readThrough(id, offset);
      }
    } catch (error) {
      if (_disposed || generation != _seekGeneration) return;
      if (error is TransportFailure && isPermanentAuthCause(error.cause)) {
        _failure = error;
      } else {
        _failure = error;
      }
      if (!_changed.isClosed) _changed.add(null);
    }
  }

  /// Completes on the next availability change, or after one [_tick] so the waiter can re-check its timers.
  Future<void> _changeOrTick() {
    final done = Completer<void>();
    final timer = Timer(_tick, () {
      if (!done.isCompleted) done.complete();
    });
    final sub = _changed.stream.listen(
      (_) {
        if (!done.isCompleted) done.complete();
      },
      onDone: () {
        // dispose() closed the change stream while this waiter was parked.
        if (!done.isCompleted) done.completeError(const SparseSourceDisposed());
      },
    );
    return done.future.whenComplete(() {
      timer.cancel();
      unawaited(sub.cancel());
    });
  }

  @override
  Future<void> waitFor(
    ByteRange range, {
    ByteRange? downloadRange,
    int? order,
  }) async {
    _check();
    if (_failure != null) throw _failure!;
    final knownSize = totalBytes;
    if (knownSize != null && knownSize > 0) {
      if (range.start >= knownSize) return;
      if (range.endInclusive >= knownSize) {
        range = ByteRange(range.start, knownSize - 1);
      }
    }
    _acceptAuthoritativeSeekRead(range);
    if (_available.containsRange(range)) return;
    final waitReader = Object();
    _governor?.readAt(waitReader, range.start);
    final me = _Wait(order ?? ++_waitOrder);
    if (readWindow != null && _waiters.length >= 8) {
      final oldest = _waiters.reduce((a, b) => a.order < b.order ? a : b);
      if (oldest.order >= me.order) {
        _governor?.readDone(waitReader);
        throw const SparseSourceSuperseded();
      }
      _waiters.remove(oldest);
      _changed.add(null);
    }
    if (_waiters.isEmpty) {
      _progressMark = _available.firstGapFrom(range.start).start;
      _idle
        ..reset()
        ..start();
    }
    _waiters.add(me);
    final waited = Stopwatch()..start();
    var steering = false;
    // The reconnect of a refused read passes once; decided at entry so later loop turns do not refuse it.
    final reconnect = range.start == _refusedStart;
    if (reconnect) _refusedStart = null;
    try {
      while (!_available.containsRange(range)) {
        if (_failure != null) throw _failure!;
        if (_disposed) throw const SparseSourceDisposed();
        if (!_waiters.contains(me)) throw const SparseSourceSuperseded();
        if (!reconnect && _superseded(range)) {
          _refusedStart = range.start;
          throw const SparseSourceSuperseded();
        }
        final newest = _waiters.reduce((a, b) => b.order > a.order ? b : a);
        final mine = identical(newest, me);
        if (!mine) steering = false;
        final seekGen = _seekGeneration;
        if (_steerFloorOrder > 0 &&
            _hintOffset == null &&
            _hintAge.elapsed > _hintLife) {
          _steerFloorOrder = 0;
        }
        final allowSteer = mine && me.order >= _steerFloorOrder;
        if (allowSteer &&
            !steering &&
            !_movingWindow &&
            backend != null &&
            jobId != null) {
          // A player range can run to EOF. Only demand the next chunk.
          steering = true;
          unawaited(_steer(readWindow == null ? downloadRange ?? range : range, generation: seekGen));
        }
        if (allowSteer) await _unstick(range, generation: seekGen);
        await _changeOrTick();
      }
      timing?.mark('read at ${range.start} waited ${waited.elapsedMilliseconds} ms');
    } finally {
      _governor?.readDone(waitReader);
      _waiters.remove(me);
      if (_waiters.isEmpty) {
        _idle.stop();
        _watchdogStall = null;
      }
      // The next-newest reader takes the window over.
      if (_waiters.isNotEmpty && !_changed.isClosed) _changed.add(null);
    }
  }

  void _noteLogicalOffset(int next) {
    if (next > _logicalOffset && next - _logicalOffset <= 4 * 1024 * 1024) {
      _logicalOffset = next;
    }
  }

  @override
  Stream<List<int>> read(ByteRange range) async* {
    final order = ++_waitOrder;
    await waitFor(
      ByteRange(
        range.start,
        (range.start + 256 * 1024 - 1).clamp(range.start, range.endInclusive),
      ),
      downloadRange: range,
      order: order,
    );
    final reader = _ReaderHandle(range.start);
    _readers.add(reader);
    _governor?.readAt(reader, range.start);
    try {
      var offset = range.start;
      while (offset <= range.endInclusive) {
        final end = (offset + 256 * 1024 - 1).clamp(offset, range.endInclusive);
        final chunk = ByteRange(offset, end);
        await waitFor(chunk, downloadRange: range, order: order);
        final step = await _withReadIo<_ReadStep>(() async {
          if (_disposed) throw const SparseSourceDisposed();
          if (_failure != null) throw _failure!;
          if (_migratingToRam) {
            return const _ReadStep(_ReadStepKind.waitMigration, <int>[]);
          }
          if (!_available.containsRange(chunk)) {
            return const _ReadStep(_ReadStepKind.refetch, <int>[]);
          }
          final store = ram;
          if (store != null) {
            final bytes = store.read(chunk.start, chunk.length);
            if (bytes.length != chunk.length) {
              return _ReadStep(_ReadStepKind.ramShort, bytes);
            }
            return _ReadStep(_ReadStepKind.ok, bytes);
          }
          try {
            if (_diskStore.existsSync()) {
              final bytes = await _diskStore.read(chunk.start, chunk.length);
              if (bytes.length != chunk.length) {
                return _ReadStep(_ReadStepKind.diskShort, bytes);
              }
              return _ReadStep(_ReadStepKind.ok, bytes);
            }
            final handle = reader.handle ??= await file.open();
            await handle.setPosition(chunk.start);
            final bytes = await handle.read(chunk.length);
            if (bytes.length != chunk.length) {
              return _ReadStep(_ReadStepKind.diskShort, bytes);
            }
            return _ReadStep(_ReadStepKind.ok, bytes);
          } on FileSystemException catch (error) {
            return _ReadStep(_ReadStepKind.diskError, const <int>[], error);
          }
        });

        switch (step.kind) {
          case _ReadStepKind.waitMigration:
            final gate = _migrationGate;
            if (gate != null) {
              await gate.future;
            } else {
              await _changeOrTick();
            }
            continue;
          case _ReadStepKind.refetch:
            continue;
          case _ReadStepKind.ramShort:
            // The store lost bytes that availability still lists. Waiting again would return at once and
            // read the same short result forever without ever yielding to the event loop (Windows freeze,
            // 2026-11-11): mark the rest gone, so the next wait fetches it anew.
            final missing = ByteRange(
              chunk.start + step.bytes.length,
              chunk.endInclusive,
            );
            logger?.warn(
              'RAM store is missing $missing that availability listed; fetching it again',
            );
            await _withExclusiveIo(() async {
              _available = subtractRange(_available, missing);
              _availabilityEpoch++;
            });
            if (backend != null && jobId != null) {
              await backend!.forget(jobId!, missing);
            }
            if (!_changed.isClosed) _changed.add(null);
            if (step.bytes.isNotEmpty) {
              yield step.bytes;
              offset += step.bytes.length;
              reader.offset = offset;
              _noteLogicalOffset(offset);
            }
            continue;
          case _ReadStepKind.diskShort:
          case _ReadStepKind.diskError:
            if (backend == null && onDiskFailure == null) {
              if (step.error != null) throw step.error!;
              throw StateError('short partial-file read for $chunk');
            }
            final missing = ByteRange(
              chunk.start + step.bytes.length,
              chunk.endInclusive,
            );
            logger?.warn(
              'Disk partial read missing $missing; recovering',
              error: step.error,
            );
            await _withExclusiveIo(() async {
              await reader.closeHandle();
              if (ram == null) {
                _available = subtractRange(_available, missing);
                _availabilityEpoch++;
              }
            });
            if (backend != null && jobId != null) {
              await backend!.forget(jobId!, missing);
            }
            if (!_changed.isClosed) _changed.add(null);
            if (step.bytes.isNotEmpty) {
              yield step.bytes;
              offset += step.bytes.length;
              reader.offset = offset;
              _noteLogicalOffset(offset);
              _governor?.readAt(reader, offset);
            }
            if (onDiskFailure != null) await onDiskFailure!();
            continue;
          case _ReadStepKind.ok:
            yield step.bytes;
            offset = end + 1;
            reader.offset = offset;
            _noteLogicalOffset(offset);
            _governor?.readAt(reader, offset);
        }
      }
    } finally {
      _readers.remove(reader);
      _governor?.readDone(reader);
      await reader.closeHandle();
    }
  }

  @override
  void releaseDemand(Object token) {}
  Future<void> seekHint(int offset) async {
    _check();
    final size = totalBytes;
    if (size == null || size <= 0) return;
    final start = offset.clamp(0, size - 1);
    final gen = ++_seekGeneration;
    _logicalOffset = start;
    _lastThroughOffset = null;
    _sinceThrough
      ..stop()
      ..reset();
    // A seek into bytes already held needs no new connection: the player's other reads (its read-ahead)
    // stay. Superseding them anyway ended playback early, the reconnect was superseded too (bug_history
    // 2026-11-08 G8b). Only a seek to missing bytes ends the reads it left behind.
    final held = _available.containsRange(ByteRange(start, (start + 1024 * 1024 - 1).clamp(start, size - 1)));
    _hintOffset = held ? null : start;
    if (!held) _steerFloorOrder = _waitOrder + 1;
    _hintAge
      ..reset()
      ..start();
    if (!_changed.isClosed) _changed.add(null);
    if (backend == null || jobId == null) return;
    readWindow?.seek(start, held: held);
    final demandBytes = readWindow == null ? 64 * 1024 * 1024 : 256 * 1024;
    final end = (start + demandBytes - 1).clamp(start, size - 1);
    if ((ram != null || (criticalPressure?.call() ?? false)) && _governor != null) {
      // Drain/release abandoned blocks BEFORE admitting a replacement window.
      await _governor!.seekTo(start);
      if (_disposed || gen != _seekGeneration) return;
      await backend!.changeWindow(jobId!, ByteRange(start, end));
      return;
    }
    // The window change goes first: the governor's evaluation can sit behind
    // a long status copy, and the seek must not wait for it.
    await Future.wait([
      (() async {
        if (_disposed || gen != _seekGeneration) return;
        await backend!.changeWindow(jobId!, ByteRange(start, end));
      })(),
      if (_governor != null) _governor!.seekTo(start),
    ]);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _migratingToRam = false;
    final gate = _migrationGate;
    _migrationGate = null;
    if (gate != null && !gate.isCompleted) gate.complete();
    _poller?.cancel();
    await _availabilityEvents?.cancel();
    await _governor?.dispose();
    await _changed.close();
    await _withExclusiveIo(() async {
      for (final reader in _readers.toList()) {
        await reader.closeHandle();
      }
    });
  }

  void _check() {
    if (_disposed) throw const SparseSourceDisposed();
  }

  bool _sameRanges(RangeSet a, RangeSet b) {
    final left = a.ranges.toList();
    final right = b.ranges.toList();
    if (left.length != right.length) return false;
    for (var i = 0; i < left.length; i++) {
      if (left[i].start != right[i].start ||
          left[i].endInclusive != right[i].endInclusive) {
        return false;
      }
    }
    return true;
  }
}

class _Wait {
  _Wait(this.order);
  final int order;
}

class _ReaderHandle {
  _ReaderHandle(this.offset);
  int offset;
  RandomAccessFile? handle;
  Future<void>? _closing;

  Future<void> closeHandle() {
    final current = handle;
    if (current == null) return _closing ?? Future<void>.value();
    handle = null;
    final closing = current.close();
    _closing = closing.whenComplete(() {
      if (identical(_closing, closing)) _closing = null;
    });
    return _closing!;
  }
}

enum _ReadStepKind { ok, refetch, waitMigration, ramShort, diskShort, diskError }

class _ReadStep {
  const _ReadStep(this.kind, this.bytes, [this.error]);
  final _ReadStepKind kind;
  final List<int> bytes;
  final FileSystemException? error;
}
