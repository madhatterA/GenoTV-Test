import 'dart:async';
import 'dart:math' as math;

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import 'cache_budget.dart';
import 'http_playback_budget.dart';
import 'http_read_window.dart';
import 'range_ops.dart';

/// Limits of a stream that lives in memory: no disk budget applies, the
/// stream keeps [limit] bytes around its play head ([backWindow] of them
/// behind it).
class RamLimits {
  const RamLimits({required this.limit, required this.backWindow});
  final int limit;
  final int backWindow;
}

/// Keeps one open stream inside the cache limit. Driven by reader position
/// events (no timer of its own): it tells the transport to stop downloading
/// beyond the ahead window and evicts data outside the window around the
/// play head.
class CacheGovernor implements CacheClient {
  CacheGovernor({
    required this.budget,
    required this.totalBytes,
    required this.available,
    required this.evictBatchBytes,
    this.occupied,
    this.allocatedIn,
    this.measuredUsed,
    required this.evict,
    required this.limitAhead,
    required this._logger,
    RamLimits? ram,
    this.diskWindow,
    this.httpWindow,
    this.backWindowBytes,
    this.maxAheadBytes,
    this.pinnedHeadBytes,
    this.pinnedTailBytes,
    this.enforceAllocatedCeiling = false,
    this.onClosing,
    this.pressure,
    this.criticalPressure,
  }) : _ram = ram {
    // A stream in memory is not part of the disk budget.
    if (ram == null) budget.register(this);
  }

  final CacheBudget budget;
  final int? diskWindow;
  final HttpReadWindow? httpWindow;
  final int? backWindowBytes;
  final int? maxAheadBytes;
  final int? pinnedHeadBytes;
  final int? pinnedTailBytes;
  final bool enforceAllocatedCeiling;
  final int? Function() totalBytes;
  final RangeSet Function() available;
  final bool Function()? pressure;
  final bool Function()? criticalPressure;

  /// Everything that may hold disk bytes, when that is more than [available]
  /// (a torrent also writes pieces it has not completed). Defaults to
  /// [available].
  RangeSet Function()? occupied;

  /// Disk bytes really allocated inside a range, when the transport can tell.
  FutureOr<int> Function(ByteRange range)? allocatedIn;

  /// Disk bytes the whole stream really occupies (memory bytes in RAM mode),
  /// when the transport can tell.
  FutureOr<int> Function()? measuredUsed;

  /// Evict nothing until at least this many bytes are outside the window.
  int evictBatchBytes;

  /// Called once when the stream closes, before closed streams are trimmed,
  /// with where playback stopped (the resume pack is built around it).
  final Future<void> Function(int stop)? onClosing;

  RamLimits? _ram;
  bool get inRam => _ram != null;

  /// The stream now lives in memory (its disk file is gone): from here on the
  /// disk budget does not apply and [ram] bounds it.
  void enterRam({
    required RamLimits ram,
    required FutureOr<int> Function() used,
    required int evictBatch,
  }) {
    _ram = ram;
    budget.unregister(this);
    occupied = null;
    allocatedIn = null;
    measuredUsed = used;
    evictBatchBytes = evictBatch;
    _snapshot = null;
    _rerun = false;
    _anchor = _head;
    _anchorSustained = false;
  }

  int get _limit {
    final ram = _ram;
    if (ram != null) return ram.limit;
    if (_keepFull) {
      final total = totalBytes();
      return total != null && total > budget.limit ? total : budget.limit;
    }
    return math.min(budget.limit, diskWindow ?? budget.limit);
  }
  int get _backWindow =>
      _ram?.backWindow ??
      (backWindowBytes == null
          ? _limit ~/ 4
          : math.min(backWindowBytes!, _limit ~/ 4));

  /// Bytes the stream may download ahead of the play head (a file that fits
  /// the limit is fetched whole).
  Future<int> aheadFor(int? total) async {
    final ram = _ram;
    if (ram == null) {
      if (_keepFull && total != null && total > 0) return total;
      final shared = await budget.aheadFor(this, total: total);
      if (maxAheadBytes != null) {
        if (total != null && total <= _limit && shared >= total) return total;
        final windowRoom = math.max(0, _limit - _backWindow - evictBatchBytes);
        return math.min(shared, math.min(windowRoom, maxAheadBytes!));
      }
      return diskWindow == null ? shared : math.min(shared, httpWindowAhead(_limit, total));
    }
    if (total != null && total <= ram.limit) return total;
    if (ram.backWindow == 0) {
      return math.max(evictBatchBytes, ram.limit - evictBatchBytes);
    }
    return math.max(0, ram.limit - ram.backWindow - evictBatchBytes);
  }

  /// The play head (reader position that moved the window last).
  int get playHead => _head;

  /// Where playback stopped: the sustained reader's position, or the last
  /// play head when no single reader read long enough (bounded range requests).
  int get stopPosition => _anchorSustained ? _anchor : _head;

  /// Frees the given ranges (disk and bookkeeping).
  final Future<void> Function(List<ByteRange> ranges) evict;

  /// Stops or resumes downloading so data ahead of [head] stays within
  /// [aheadBytes].
  final Future<void> Function(int head, int aheadBytes) limitAhead;
  final AppLogger _logger;

  static const int _step = 1024 * 1024;

  /// A read must have delivered this much before it counts as the playback
  /// position; shorter reads (index probes at the file end) do not move it.
  static const int _primaryAfter = 1024 * 1024;

  /// After a control-plane seek hint, a stream read that lands near the hint
  /// (e.g. an MKV Cue jump earlier than the linear byte estimate) re-anchors
  /// [_head] promptly once this much is delivered.
  static const int _seekReanchorAfter = 256 * 1024;
  static const int _seekReanchorBehind = 48 * 1024 * 1024;
  static const int _seekReanchorAhead = 64 * 1024 * 1024;

  /// Around each active reader, data that is never evicted.
  static const int _readerBehind = 1024 * 1024;
  static const int _readerAhead = 8 * 1024 * 1024;

  /// The first and last bytes of a file that window mode keeps (container index regions).
  static const int _pinned = 16 * 1024 * 1024;

  final Map<Object, ({int start, int pos, int gen})> _readers = {};
  int _head = 0;
  int _headGeneration = 0;
  int? _pendingSeekHead;

  /// Where playback really is: the file start until a reader has sustained a
  /// read, then that reader's position. Seek hints and short probes move
  /// [_head] but never this, and its window is never evicted.
  int _anchor = 0;
  bool _anchorSustained = false;
  int _evaluatedHead = -(1 << 60);
  bool _running = false;
  bool _rerun = false;
  bool _closed = false;
  bool _warnedOverCap = false;
  bool _keepFull = false;
  final Stopwatch _sinceEvaluation = Stopwatch()..start();

  /// When true on a disk-backed stream, disables the streaming playback window
  /// cap and sliding-window eviction so a kept download fetches the full file.
  bool get keepFull => _keepFull;

  void setKeepFull(bool value) {
    if (_keepFull == value) return;
    _keepFull = value;
    if (value) _warnedOverCap = false;
    _schedule();
  }
  Future<void>? _inflight;

  // Availability read once per evaluation (a torrent builds it from a bitfield).
  RangeSet? _snapshot;

  @override
  Future<int> get usedBytes async =>
      await measuredUsed?.call() ?? rangesLength(_snapshot ?? available());

  @override
  int get batchBytes => evictBatchBytes;

  /// A reader delivered bytes up to [position].
  void readAt(Object reader, int position) {
    final existing = _readers[reader];
    final start = existing?.start ?? position;
    final gen = existing?.gen ?? _headGeneration;
    _readers[reader] = (start: start, pos: position, gen: gen);
    final delivered = position - start;
    final pendingSeek = _pendingSeekHead;
    if (pendingSeek != null) {
      // While a control-plane seek is pending, only reads near the target (or
      // readers started after the seek) may update [_head] or [_anchor]; a
      // dying pre-seek reader must never drag the window back to the old offset.
      final nearSeek =
          position >= pendingSeek - _seekReanchorBehind &&
          position <= pendingSeek + _seekReanchorAhead;
      final postSeekReader = gen == _headGeneration;
      if (delivered >= _seekReanchorAfter && nearSeek) {
        if ((position - _head).abs() >= _step) {
          _head = position;
          _headGeneration++;
          httpWindow?.seek(position, held: false);
          httpWindow?.read(position);
        }
        _pendingSeekHead = null;
      } else if (postSeekReader && delivered >= _primaryAfter) {
        _head = position;
        _pendingSeekHead = null;
        httpWindow?.read(position);
      }
      if (delivered >= _readerAhead && (nearSeek || postSeekReader)) {
        _anchor = position;
        _anchorSustained = true;
      }
    } else {
      if (delivered >= _primaryAfter) {
        _head = position;
        httpWindow?.read(position);
      }
      // Sustained reading (not an index probe at the file end) is real playback.
      if (delivered >= _readerAhead) {
        _anchor = position;
        _anchorSustained = true;
      }
    }
    if ((_head - _evaluatedHead).abs() >= _step) _schedule();
  }

  void readDone(Object reader) => _readers.remove(reader);

  /// Playback moved to [offset] (control-plane seek or authoritative post-seek
  /// range read). When [authoritative] is true, any speculative pending seek
  /// window is immediately superseded.
  Future<void> seekTo(int offset, {bool authoritative = false}) async {
    _head = offset;
    _headGeneration++;
    _pendingSeekHead = authoritative ? null : offset;
    if (httpWindow != null && inRam) {
      // The old anchor must not pin an abandoned seek window. Readers
      // still using that position keep their own pins.
      _anchor = offset;
      _anchorSustained = false;
    } else if (authoritative && !_anchorSustained) {
      _anchor = offset;
    }
    _schedule();
    await _inflight;
  }

  /// Something else changed (new data arrived): look again, at most every
  /// 200 ms so a fast swarm does not keep the isolate busy.
  void poke() {
    if (_sinceEvaluation.elapsedMilliseconds < 200) return;
    _schedule();
  }

  @override
  void reevaluate() => _schedule();

  void _schedule() {
    if (_closed) return;
    if (_running) {
      _rerun = true;
      return;
    }
    _running = true;
    _inflight = _run();
  }

  Future<void> _run() async {
    try {
      do {
        _rerun = false;
        _evaluatedHead = _head;
        await _evaluate();
      } while (_rerun && !_closed);
    } catch (error, stack) {
      _logger.error(
        'Cache limit enforcement failed (maintenance only; streaming continues)',
        error: error,
        stack: stack,
      );
    } finally {
      _running = false;
    }
  }

  RangeSet _chunks(RangeSet ranges, {required bool expand}) {
    final chunk = evictBatchBytes;
    final extra = chunk - 1;
    var result = RangeSet.empty();
    for (final range in ranges.ranges) {
      final start = (range.start + (expand ? 0 : extra)) ~/ chunk * chunk;
      final end = (range.endInclusive + 1 + (expand ? extra : 0)) ~/ chunk * chunk;
      if (end > start) result = result.add(ByteRange(start, end - 1));
    }
    return result;
  }

  Future<void> _evaluate() async {
    final total = totalBytes();
    if (total == null || total <= 0) return;
    _sinceEvaluation.reset();
    final underPressure = pressure?.call() ?? false;
    final critical = criticalPressure?.call() ?? false;
    final effectivePressure = underPressure || critical;
    final held = _snapshot = (occupied ?? available)();
    final wholeChunks = inRam && httpWindow != null;
    final snapshot = wholeChunks ? _chunks(held, expand: true) : held;
    final capacity = critical ? 0 : await aheadFor(total);
    final head = _head;
    final headGen = _headGeneration;
    final ahead = critical
        ? 0
        : capacity >= total
        ? capacity
        : httpWindow?.ahead(head, capacity, disk: !inRam) ?? capacity;
    if (_keepFull && _ram == null) {
      // Kept full-file download: ignore playback window cap and never evict.
      // Pause only on critical memory pressure so the origin stops piling up RAM.
      _snapshot = null;
      if (_closed || headGen != _headGeneration) return;
      await limitAhead(head, critical ? 0 : total);
      return;
    }
    if (!effectivePressure && ahead >= total) {
      // The whole file fits: download it all, evict nothing.
      _snapshot = null;
      if (_ram == null) await budget.makeRoom();
      if (_closed || headGen != _headGeneration) return;
      await limitAhead(head, ahead);
      return;
    }
    if (ahead < total && !_warnedOverCap) {
      _warnedOverCap = true;
      _logger.warn(
        'Playing item ($total bytes) is larger than the cache limit '
        '($_limit); keeping only a window around the play head',
      );
    }
    final futureWindow = ByteRange(
      head.clamp(0, total - 1).toInt(),
      (head + math.max(1, ahead) - 1).clamp(0, total - 1).toInt(),
    );
    final projectedUsed =
        (_ram == null && diskWindow == null ? await budget.openUsed - await usedBytes : 0) +
        rangesLength(snapshot.add(futureWindow));
    // Always trim rewind before forward bytes when memory pressure is active.
    final history = effectivePressure
        ? 0
        : httpWindow?.history(
            math.max(0, _limit - evictBatchBytes),
            _backWindow,
            ahead,
          );
    final keepStart = math.max(0, head - (history ?? _backWindow));
    var outside = subtractRange(
      snapshot,
      ahead > 0
          ? ByteRange(keepStart, math.max(keepStart, head + ahead - 1))
          : ByteRange(
              keepStart,
              (head + _limit - 1).clamp(keepStart, total - 1),
            ),
    );
    if (effectivePressure) {
      // Explicitly reclaim rewind bytes behind [head] before considering forward bytes.
      final behindEnd = head - 1;
      if (behindEnd >= 0) {
        final rewindOnly = subtractRange(
          snapshot,
          ByteRange(head, total - 1),
        );
        for (final range in rewindOnly.ranges) {
          outside = outside.add(range);
        }
      }
    }
    final minimalRamRing = inRam && _ram!.backWindow == 0;
    final readerBehind = minimalRamRing ? 0 : _readerBehind;
    final readerAhead = minimalRamRing ? evictBatchBytes : _readerAhead;
    for (final reader in _readers.values) {
      outside = subtractRange(
        outside,
        ByteRange(
          math.max(0, reader.pos - readerBehind),
          reader.pos + readerAhead,
        ),
      );
    }
    if (!minimalRamRing) {
      outside = subtractRange(
        outside,
        ByteRange(
          math.max(0, _anchor - _readerBehind),
          _anchor + (_anchorSustained ? _readerAhead : 2 * _primaryAfter),
        ),
      );
    }
    // The ends of the file hold the container index: never evicted, or every index read refetches it.
    // (A tiny limit pins proportionally less, so the pins can never exceed it.)
    final pinnedHead = critical || minimalRamRing
        ? 0
        : math.min(pinnedHeadBytes ?? _pinned, _limit ~/ 8);
    final pinnedTail = critical || minimalRamRing
        ? 0
        : math.min(pinnedTailBytes ?? _pinned, _limit ~/ 8);
    if (pinnedHead > 0) {
      outside = subtractRange(
        outside,
        ByteRange(0, math.min(pinnedHead, total) - 1),
      );
    }
    if (pinnedTail > 0) {
      outside = subtractRange(
        outside,
        ByteRange(math.max(0, total - pinnedTail), total - 1),
      );
    }
    // The native drop primitive only frees complete chunks. Never forget
    // part of a protected chunk or lose track of a sparse boundary chunk.
    if (wholeChunks) outside = _chunks(outside, expand: false);
    _snapshot = null;
    final measure = allocatedIn;
    var outsideBytes = rangesLength(outside);
    if (measure != null) {
      outsideBytes = 0;
      for (final range in outside.ranges) {
        outsideBytes += await measure(range);
      }
    }
    if (_ram == null) await budget.makeRoom();
    final minBatch = effectivePressure || minimalRamRing
        ? math.min(evictBatchBytes, 1024 * 1024)
        : evictBatchBytes;
    var actualUsed = enforceAllocatedCeiling && _ram == null
        ? await usedBytes
        : -1;
    final ceilingPauseThreshold = (_limit * 9) ~/ 10;
    final ceilingEvictThreshold = (_limit * 8) ~/ 10;
    final atCeiling = actualUsed >= ceilingPauseThreshold;
    final shouldEvict =
        (outsideBytes >= minBatch &&
            (effectivePressure ||
                minimalRamRing ||
                projectedUsed >= _limit - evictBatchBytes ||
                actualUsed >= ceilingEvictThreshold)) ||
        (atCeiling && outsideBytes > 0);
    if (_closed || headGen != _headGeneration) return;
    if (shouldEvict) {
      _logger.info(
        'Cache limit: evicting $outsideBytes bytes '
        'outside the window at $head',
      );
      await evict(outside.ranges.toList());
      if (_closed || headGen != _headGeneration) return;
      if (enforceAllocatedCeiling && _ram == null) {
        actualUsed = await usedBytes;
      }
    }
    if (_closed || headGen != _headGeneration) return;
    // Enforce allocatedBytes <= diskWindow: pause prefetch near 90% until
    // rolling eviction + hole-punching frees blocks below the threshold.
    final effectiveAhead =
        enforceAllocatedCeiling &&
            _ram == null &&
            actualUsed >= ceilingPauseThreshold
        ? 0
        : ahead;
    // Drain/evict old blocks above before setting/admitting the new ahead limit.
    await limitAhead(head, effectiveAhead);
  }

  Future<void> dispose() async {
    _closed = true;
    budget.unregister(this);
    await _inflight;
    try {
      // The pack sidecar must exist before the trim below looks at this entry.
      if (_ram == null) await onClosing?.call(stopPosition);
    } on Object catch (error, stack) {
      _logger.error('Resume pack bookkeeping failed', error: error, stack: stack);
    }
    // Session end: trim the closed streams (this one included) to the limit.
    // A stream in memory has no say over the disk cache.
    try {
      if (_ram == null) await budget.makeRoom(force: true);
    } on Object catch (error, stack) {
      _logger.error('Cache trim at session end failed', error: error, stack: stack);
    }
  }
}
