import 'dart:async';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import '../cache/cache_budget.dart';
import '../cache/cache_governor.dart';
import '../cache/fs_native.dart';
import '../cache/range_ops.dart';
import '../open_timing.dart';
import '../server/sparse_source.dart';
import 'aria2_backend.dart';
import 'ffi/aria2_ffi_session.dart' show Aria2RamStore;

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
    this.readThroughDelay = const Duration(milliseconds: 300),
    this.stallTimeout = const Duration(seconds: 8),
  }) : _available = available ?? RangeSet.empty() {
    _noteDownloaded(_available);
  }
  final File file;

  /// The stream's bytes live in this memory store instead of [file] (no disk budget, or a full disk).
  Aria2RamStore? ram;
  @override
  int? totalBytes;
  final Aria2Backend? backend;
  final String? jobId;
  final AppLogger? logger;
  final OpenTiming? timing;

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

  /// The main download is paused (cache limit reached or a seek window).
  bool paused = false;

  /// Ranges were punched out of [file]: it is no longer a reusable prefix.
  bool hasEvicted = false;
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
          : budget.batchFor(16 * 1024 * 1024),
      evict: _evict,
      limitAhead: _limitAhead,
      logger: logger,
      onClosing: onClosing,
      ram: ramLimits,
    );
  }

  /// Memory evicts in 1 MiB steps (the store frees whole 1 MiB chunks).
  static const int ramEvictBatch = 1024 * 1024;

  /// Disk full: the backend has moved the download to [store]. Everything on disk is forgotten; the
  /// governor now bounds memory and fetches again from the play head.
  Future<void> moveToRam(Aria2RamStore store, RamLimits limits) async {
    ram = store;
    _available = RangeSet.empty();
    _governor?.enterRam(
      ram: limits,
      used: () => store.bytes,
      evictBatch: ramEvictBatch,
    );
    if (!_changed.isClosed) _changed.add(null);
    final governor = _governor;
    if (governor != null) {
      final size = totalBytes;
      await governor.seekTo(
        size == null || size <= 0 ? 0 : governor.playHead.clamp(0, size - 1),
      );
    }
  }

  Future<void> _limitAhead(int head, int aheadBytes) async {
    if (_disposed || backend == null || jobId == null) return;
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
      await backend!.changeWindow(
        jobId!,
        _available.containsRange(tail) ? whole : tail,
        updateAhead: true,
        copyAll: true,
      );
      return;
    }
    await backend!.changeWindow(
      jobId!,
      ByteRange(head, (head + aheadBytes - 1).clamp(head, size - 1)),
      updateAhead: true,
    );
  }

  Future<void> _evict(List<ByteRange> ranges) async {
    if (_disposed || backend == null || jobId == null) return;
    final store = ram;
    if (store == null && !hasEvicted) {
      // Persist before punching: a crash must not reopen aria2's stale bits.
      await File('${file.path}.evicted').writeAsString('1', flush: true);
      hasEvicted = true;
    }
    for (final range in ranges) {
      // Hide the range before punching so no reader starts on bytes about to
      // vanish. forget() is queued behind any status poll already running,
      // so a stale poll cannot bring the range back.
      await backend!.forget(jobId!, range);
      _available = subtractRange(_available, range);
      if (store != null) {
        store.drop(range.start, range.length);
      } else {
        _fs!.punchHole(file.path, range.start, range.length);
      }
      hasEvicted = true;
    }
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
    try {
      final status = await backend!.status(jobId!);
      final complete =
          totalBytes != null &&
          totalBytes! > 0 &&
          _available.containsRange(ByteRange(0, totalBytes! - 1));
      var changed = !complete && !_sameRanges(status.available, _available);
      if (!complete && status.available.ranges.isNotEmpty) {
        _available = status.available;
        _noteDownloaded(_available);
      }
      paused = status.paused;
      _originWaitUntil = status.waitUntil;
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
  int _waitOrder = 0;

  /// Where the last seek landed. Until a read arrives near it (or 15 s pass),
  /// a read for missing bytes far from it is a leftover of the old position:
  /// the player's demuxer is parked on it and cannot run its seek until it
  /// returns, so it is refused instead of steering the window back.
  int? _hintOffset;
  final Stopwatch _hintAge = Stopwatch();
  static const _hintBehind = 48 * 1024 * 1024;
  static const _hintAhead = 64 * 1024 * 1024;
  static const _hintLife = Duration(seconds: 15);

  /// Start of the read just refused as superseded. ffmpeg reconnects at that same byte; refusing the
  /// reconnect too turned a one-time "end this read" into a hard EOF (bug_history 2026-11-11 P14).
  int? _refusedStart;

  bool _superseded(ByteRange range) {
    final hint = _hintOffset;
    if (hint == null) return false;
    if (_hintAge.elapsed > _hintLife) {
      _hintOffset = null;
      return false;
    }
    if (range.start >= hint - _hintBehind && range.start <= hint + _hintAhead) {
      _hintOffset = null;
      return false;
    }
    return !_available.containsRange(range);
  }

  // Time since a byte last arrived at the waiting reader's first missing byte, and what was restarted.
  final Stopwatch _idle = Stopwatch();
  final Stopwatch _sinceThrough = Stopwatch();
  int _progressMark = 0;
  int _restarts = 0;

  /// Makes a waiting reader's bytes arrive: after [readThroughDelay] with nothing arriving, a direct origin
  /// read-through from the first missing byte; after [stallTimeout], a restart; after the last restart, failure.
  Future<void> _unstick(ByteRange range) async {
    if (_failure != null) return;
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
      if (_idle.elapsed >= readThroughDelay &&
          (!_sinceThrough.isRunning || _sinceThrough.elapsed >= const Duration(seconds: 1))) {
        _sinceThrough
          ..reset()
          ..start();
        await backend.readThrough(id, offset);
      }
    } catch (error) {
      if (_disposed) return;
      _failure = error;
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
    final knownSize = totalBytes;
    if (knownSize != null && knownSize > 0) {
      if (range.start >= knownSize) return;
      if (range.endInclusive >= knownSize) {
        range = ByteRange(range.start, knownSize - 1);
      }
    }
    if (_available.containsRange(range)) return;
    final me = _Wait(order ?? ++_waitOrder);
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
        if (!reconnect && _superseded(range)) {
          _refusedStart = range.start;
          throw const SparseSourceSuperseded();
        }
        final newest = _waiters.reduce((a, b) => b.order > a.order ? b : a);
        final mine = identical(newest, me);
        if (mine && !steering && backend != null && jobId != null) {
          unawaited(
            backend!.changeWindow(jobId!, downloadRange ?? range).catchError((
              Object error,
            ) {
              if (_disposed) return;
              _failure = error;
              if (!_changed.isClosed) _changed.add(null);
            }),
          );
        }
        steering = mine;
        if (mine) await _unstick(range);
        await _changeOrTick();
      }
      timing?.mark('read at ${range.start} waited ${waited.elapsedMilliseconds} ms');
    } finally {
      _waiters.remove(me);
      if (_waiters.isEmpty) {
        _idle.stop();
        _watchdogStall = null;
      }
      // The next-newest reader takes the window over.
      if (_waiters.isNotEmpty && !_changed.isClosed) _changed.add(null);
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
    final reader = Object();
    RandomAccessFile? handle;
    try {
      var offset = range.start;
      while (offset <= range.endInclusive) {
        final end = (offset + 256 * 1024 - 1).clamp(offset, range.endInclusive);
        final chunk = ByteRange(offset, end);
        await waitFor(chunk, downloadRange: range, order: order);
        final store = ram;
        final List<int> bytes;
        if (store != null) {
          bytes = store.read(chunk.start, chunk.length);
          if (bytes.length != chunk.length) {
            // The store lost bytes that availability still lists. Waiting again would return at once and
            // read the same short result forever without ever yielding to the event loop (Windows freeze,
            // 2026-11-11): mark the rest gone, so the next wait fetches it anew.
            final missing = ByteRange(chunk.start + bytes.length, chunk.endInclusive);
            logger?.warn('RAM store is missing $missing that availability listed; fetching it again');
            if (backend != null && jobId != null) await backend!.forget(jobId!, missing);
            _available = subtractRange(_available, missing);
            if (!_changed.isClosed) _changed.add(null);
            if (bytes.isNotEmpty) {
              yield bytes;
              offset += bytes.length;
            }
            continue;
          }
        } else {
          handle ??= await file.open();
          await handle.setPosition(chunk.start);
          bytes = await handle.read(chunk.length);
          if (bytes.length != chunk.length) {
            throw StateError('short partial-file read for $chunk');
          }
        }
        yield bytes;
        offset = end + 1;
        _governor?.readAt(reader, offset);
      }
    } finally {
      _governor?.readDone(reader);
      await handle?.close();
    }
  }

  @override
  void releaseDemand(Object token) {}
  Future<void> seekHint(int offset) async {
    _check();
    final size = totalBytes;
    if (size == null || size <= 0) return;
    final start = offset.clamp(0, size - 1);
    // A seek into bytes already held needs no new connection: the player's other reads (its read-ahead)
    // stay. Superseding them anyway ended playback early, the reconnect was superseded too (bug_history
    // 2026-11-08 G8b). Only a seek to missing bytes ends the reads it left behind.
    final held = _available.containsRange(ByteRange(start, (start + 1024 * 1024 - 1).clamp(start, size - 1)));
    _hintOffset = held ? null : start;
    _hintAge
      ..reset()
      ..start();
    if (!_changed.isClosed) _changed.add(null);
    if (backend == null || jobId == null) return;
    final end = (start + 64 * 1024 * 1024 - 1).clamp(start, size - 1);
    // The window change goes first: the governor's evaluation can sit behind
    // a long status copy, and the seek must not wait for it.
    await Future.wait([
      backend!.changeWindow(jobId!, ByteRange(start, end)),
      if (_governor != null) _governor!.seekTo(start),
    ]);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _poller?.cancel();
    await _availabilityEvents?.cancel();
    await _governor?.dispose();
    await _changed.close();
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
