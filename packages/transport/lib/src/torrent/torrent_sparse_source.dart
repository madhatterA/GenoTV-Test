import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../cache/cache_budget.dart';
import '../cache/cache_governor.dart';
import '../cache/fs_native.dart' show FsNative, FsNativeException;
import '../cache/storage_policy.dart' show isDiskFullErrno;
import '../server/sparse_source.dart';
import 'alert_router.dart';
import 'lt_ffi_session.dart';
import 'piece_mapper.dart';
import 'piece_scheduler.dart';

/// POSIX ENOMEM, what the in-memory store reports at its cap (generic category).
const int _enomem = 12;

/// Pieces asked of the swarm at once. The disk budget says how much may be kept,
/// not how much is requested: with the whole file wanted, rarest-first spreads the
/// bandwidth over the file and the play head waits (bug_history 2026-11-08, F6d).
const int torrentRequestWindowBytes = 64 * 1024 * 1024;

/// Bounded forward read-ahead cap for sparse sliding torrent disk windows
/// (`min(diskWindow * 0.75, 256 MiB)`).
const int torrentMaxForwardWindowBytes = 256 * 1024 * 1024;

/// Trailing back-window cap behind the play head (`min(diskWindow * 0.20, 128 MiB)`).
const int torrentMaxBackWindowBytes = 128 * 1024 * 1024;

/// Pinned container header / footer byte sizes (MP4 `moov` / MKV `Cues`).
const int torrentPinnedHeadBytes = 4 * 1024 * 1024;
const int torrentPinnedTailBytes = 2 * 1024 * 1024;

/// End (exclusive) of the wanted window: [windowPieces] from the first missing
/// piece at or after [headPiece], never past [budgetEnd]. It slides as pieces
/// arrive, so a file that fits still downloads whole, in play order.
@visibleForTesting
int requestBoundary({
  required int headPiece,
  required int budgetEnd,
  required bool Function(int piece) have,
  required int windowPieces,
}) {
  var first = headPiece;
  while (first < budgetEnd && have(first)) {
    first++;
  }
  return math.min(budgetEnd, first + windowPieces);
}

/// A torrent that lives in memory: its [key] in the native store registry and
/// the [ringBytes] it keeps around the play head.
class TorrentRam {
  const TorrentRam({required this.key, required this.ringBytes});
  final String key;
  final int ringBytes;
}

class TorrentSparseSource implements SparseSource, TransportStatsProvider {
  TorrentSparseSource({
    required this.file,
    required this.mapper,
    this.fileIndex = 0,
    Iterable<int> availablePieces = const <int>[],
  }) : _nativeTorrent = null,
       _pieces = availablePieces.toSet();
  TorrentSparseSource.fromNative({
    required LtTorrent torrent,
    required this.fileIndex,
    required this.mapper,
  }) : file = File(''),
       _nativeTorrent = torrent,
       _pieces = <int>{} {
    if (torrent.metadataReady) {
      _router.route(const TorrentAlert(TorrentAlertKind.metadataReceived));
    }
    _alertSubscription = torrent.session.alerts.listen(onAlert);
  }

  /// Schedules immediate top-priority deadlines (`priority 7`, `0, 50, 100 ms`)
  /// on the selected media file's leading container pieces (`0..2`) and lower-
  /// priority deferred deadlines (`priority 6`, `>= 1500 ms`) on speculative
  /// trailing metadata/cue pieces (`last ~1–2 MiB`) as soon as metadata is
  /// available, so piece 0 never starves behind tail pieces on disk torrents.
  void prioritizeContainerHeaders({
    bool includeTail = true,
    int headBytes = containerHeaderBytes,
    int tailBytes = containerTailBytes,
  }) {
    final native = _nativeTorrent;
    if (native == null ||
        _disposed ||
        _router.state == SourceState.failed ||
        !native.metadataReady) {
      return;
    }
    final ops = PieceScheduler.planContainerHeaders(
      mapper: mapper,
      available: available,
      headBytes: headBytes,
      tailBytes: tailBytes,
      includeTail: includeTail && !inRam,
    );
    try {
      for (final op in ops) {
        if (_evictedPieces.contains(op.piece)) continue;
        native.setPiecePriority(op.piece, op.priority);
        final ms = op.deadlineMs;
        if (ms != null) native.setPieceDeadline(op.piece, ms);
      }
    } on LtNativeException catch (error) {
      _fail(error);
    }
  }
  final File file;
  final PieceMapper mapper;
  final int fileIndex;
  final LtTorrent? _nativeTorrent;
  final Set<int> _pieces;
  final Set<int> _demandedPieces = <int>{};
  final PieceScheduler _scheduler = PieceScheduler();
  final AlertRouter _router = AlertRouter();
  final StreamController<void> _changes = StreamController<void>.broadcast();
  StreamSubscription<LtAlertEvent>? _alertSubscription;
  bool _disposed = false;
  CacheGovernor? _governor;
  AppLogger? _logger;
  FsNative? _fs;
  String? _filePath;
  bool _sparseMarked = false;
  bool _minimalRamRing = false;
  int? _pinnedTailFirstPiece;
  // Download-ahead room the cache limit leaves; null without a limit.
  int? _aheadBytes;
  // Ranges whose disk blocks were freed and not written since.
  // First piece not downloaded because it lies beyond the ahead window.
  int _dormantStart = 0;

  @visibleForTesting
  int? get currentAheadBytes => _aheadBytes;

  @visibleForTesting
  bool get sparseMarked => _sparseMarked;

  void _ensureSparse() {
    if (_sparseMarked || inRam) return;
    final path = _filePath;
    final fs = _fs;
    if (path == null || fs == null || !File(path).existsSync()) return;
    try {
      fs.setSparse(path);
      _sparseMarked = true;
    } on FsNativeException catch (error) {
      _logger?.debug('setSparse skipped for $path: $error');
    }
  }
  // Pieces forgotten by eviction (priority 0 until wanted again).
  final Set<int> _evictedPieces = <int>{};
  // Every byte this torrent has had since it opened, evicted or not: the
  // cache limit frees bytes behind the play head, but the download progressed.
  RangeSet _everDownloaded = RangeSet.empty();

  void _noteDownloaded() {
    for (final range in available.ranges) {
      _everDownloaded = _everDownloaded.add(range);
    }
  }

  @override
  int get totalBytes => mapper.fileLength;
  @override
  RangeSet get available {
    final native = _nativeTorrent;
    if (native != null) {
      if (_router.state == SourceState.failed) return RangeSet.empty();
      try {
        if (!native.metadataReady) return RangeSet.empty();
        final bits = native.pieceBitfield();
        return mapper.rangesForPieces(<int>[
          for (var i = 0; i < bits.length; i++)
            if (bits[i] != 0) i,
        ]);
      } on LtNativeException catch (error) {
        _fail(error);
        return RangeSet.empty();
      }
    }
    return mapper.rangesForPieces(_pieces);
  }

  void pieceFinished(int piece) {
    if (_pieces.add(piece)) _changes.add(null);
  }

  /// Keeps this stream inside [budget]'s limit: pieces beyond the ahead window
  /// are not downloaded, and pieces outside the window around the play head
  /// are forgotten and their disk blocks freed.
  ///
  /// With [ram] the torrent is stored in memory only (registered natively
  /// before it was added): the disk budget does not apply and [ram] bounds it.
  /// Without it, [ram] may still be passed as [ramFallback]: a full disk then
  /// moves the torrent to memory ([onMovedToRam] runs afterwards).
  Future<void> enableCacheLimit({
    required CacheBudget budget,
    required AppLogger logger,
    required String filePath,
    int? diskWindow,
    TorrentRam? ram,
    TorrentRam? ramFallback,
    Future<void> Function()? onDiskFull,
    Future<void> Function()? onMovedToRam,
    Future<void> Function(int stop)? onClosing,
    bool Function()? pressure,
    bool Function()? criticalPressure,
  }) async {
    final native = _nativeTorrent;
    if (native == null) return;
    _logger = logger;
    _fs = budget.fs;
    _filePath = filePath;
    _sparseMarked = false;
    _onDiskFull = onDiskFull;
    _onMovedToRam = onMovedToRam;
    _ramFallback = ram ?? ramFallback;
    _criticalPressure = criticalPressure;
    final fs = budget.fs;
    final effectiveDiskLimit = diskWindow == null
        ? budget.limit
        : math.min(budget.limit, diskWindow);
    final tailPinBytes = ram != null
        ? 0
        : math.min(torrentPinnedTailBytes, effectiveDiskLimit ~/ 8);
    _pinnedTailFirstPiece = tailPinBytes > 0 && totalBytes > tailPinBytes
        ? mapper.pieceForFileOffset(totalBytes - tailPinBytes)
        : null;
    if (ram == null) _ensureSparse();
    // libtorrent creates the file when the metadata arrives.
    Future<int> measure(String path, {int offset = 0, int? length}) async {
      if (!await File(path).exists()) return 0;
      _ensureSparse();
      return fs.allocatedBytes(path, offset: offset, length: length);
    }

    _dormantStart = mapper.lastPiece + 1;
    _minimalRamRing = ram != null && ram.ringBytes <= 4 * mapper.pieceLength;
    _governor = ram != null
        ? CacheGovernor(
            budget: budget,
            totalBytes: () => totalBytes,
            available: () => available,
            measuredUsed: _ramHeld,
            evictBatchBytes: _ramBatch(ram.ringBytes),
            evict: _evict,
            limitAhead: _limitAhead,
            logger: logger,
            ram: _ramLimits(ram.ringBytes),
            pressure: pressure,
            criticalPressure: criticalPressure,
          )
        : CacheGovernor(
            budget: budget,
            totalBytes: () => totalBytes,
            available: () => available,
            // libtorrent also writes pieces it has not completed, and the file
            // system may allocate blocks nobody wrote (APFS does, near the file
            // end): everything is checked against what is really allocated.
            occupied: () => RangeSet.empty().add(ByteRange(0, totalBytes - 1)),
            allocatedIn: (range) =>
                measure(filePath, offset: range.start, length: range.length),
            measuredUsed: () => measure(filePath),
            diskWindow: diskWindow,
            backWindowBytes: math.min(
              effectiveDiskLimit ~/ 5,
              torrentMaxBackWindowBytes,
            ),
            maxAheadBytes: math.min(
              (effectiveDiskLimit * 3) ~/ 4,
              torrentMaxForwardWindowBytes,
            ),
            pinnedHeadBytes: torrentPinnedHeadBytes,
            pinnedTailBytes: torrentPinnedTailBytes,
            enforceAllocatedCeiling: true,
            // Each eviction re-adds the torrent, so it runs in bounded steps.
            evictBatchBytes: math.max(
              mapper.pieceLength,
              math.min(64 * 1024 * 1024, effectiveDiskLimit ~/ 8),
            ),
            evict: _evict,
            limitAhead: _limitAhead,
            logger: logger,
            onClosing: onClosing,
            pressure: pressure,
            criticalPressure: criticalPressure,
          );
    // Install file and piece priorities together before the first payload.
    final ahead = await _governor!.aheadFor(totalBytes);
    _aheadBytes = ahead;
    final int boundary = math.min(
      mapper.lastPiece + 1,
      mapper.firstPiece +
          math.min(_windowPieces, math.max(1, ahead ~/ mapper.pieceLength)),
    );
    _logger?.info(
      'Torrent priorities: pieces ${mapper.firstPiece}-${mapper.lastPiece} of the file, '
      'wanted up to piece $boundary (ahead $ahead bytes, piece ${mapper.pieceLength} bytes)',
    );
    native.initializeDownload(fileIndex, mapper.firstPiece, boundary);
    _dormantStart = boundary;
    prioritizeContainerHeaders(
      includeTail: _pinnedTailFirstPiece != null,
      tailBytes: tailPinBytes > 0 ? tailPinBytes : containerTailBytes,
    );
    await _governor!.seekTo(0);
  }

  Future<void> Function()? _onMovedToRam;
  bool Function()? _criticalPressure;
  int _seekGeneration = 0;

  void onMemoryPressure(MemoryPressureLevel level) {
    if (_disposed) return;
    _governor?.reevaluate();
  }

  int get _windowPieces =>
      math.max(8, torrentRequestWindowBytes ~/ mapper.pieceLength);

  /// Every piece from the play head to the window end has arrived.
  bool _windowDone() {
    final native = _nativeTorrent;
    final governor = _governor;
    if (native == null || governor == null) return false;
    if (_dormantStart > mapper.lastPiece) return false;
    final have = native.pieceBitfield();
    final head = mapper.pieceForFileOffset(
      governor.playHead.clamp(0, totalBytes - 1).toInt(),
    );
    for (var piece = head; piece < _dormantStart; piece++) {
      if (have[piece] == 0) return false;
    }
    return true;
  }
  TorrentRam? _ramFallback;

  /// Bytes the in-memory store holds.
  int _ramHeld() {
    final held = _nativeTorrent!.session.ramBytes(_ramFallback!.key);
    return held < 0 ? 0 : held;
  }

  // Minimal 2-4 piece RAM rings release piece-by-piece behind the play head;
  // larger RAM rings keep a 20% rewind window and batch by a quarter ring.
  int _ramBatch(int ring) => ring <= 4 * mapper.pieceLength
      ? mapper.pieceLength
      : math.max(mapper.pieceLength, ring ~/ 4);
  RamLimits _ramLimits(int ring) => RamLimits(
    limit: ring,
    backWindow: ring <= 4 * mapper.pieceLength ? 0 : ring ~/ 5,
  );

  /// The torrent lives in memory (not just from a disk-full move).
  bool get inRam => _governor?.inRam ?? false;

  /// Where playback stopped (the resume pack is built around it).
  int get stopPosition => _governor?.stopPosition ?? 0;

  /// Disk full: the torrent moves to memory. Every piece is forgotten (the
  /// disk file is not trusted), the ones behind the play head stay
  /// unwanted, the rest is fetched again as playback needs it.
  Future<void> _moveToRam() async {
    final native = _nativeTorrent!;
    final governor = _governor!;
    final ram = _ramFallback!;
    _noteDownloaded();
    _minimalRamRing = ram.ringBytes <= 4 * mapper.pieceLength;
    _pinnedTailFirstPiece = null;
    native.moveToRam(ram.ringBytes);
    governor.enterRam(
      ram: _ramLimits(ram.ringBytes),
      used: _ramHeld,
      evictBatch: _ramBatch(ram.ringBytes),
    );
    final head = governor.playHead.clamp(0, totalBytes - 1).toInt();
    final keepFrom = math.max(
      mapper.firstPiece,
      mapper.pieceForFileOffset(
        math.max(0, head - ram.ringBytes ~/ 5).clamp(0, totalBytes - 1).toInt(),
      ),
    );
    for (var piece = mapper.firstPiece; piece < keepFrom; piece++) {
      native.setPiecePriority(piece, 0);
      _evictedPieces.add(piece);
    }
    _changes.add(null);
    await _onMovedToRam?.call();
    await governor.seekTo(head);
  }

  /// Pieces beyond `head + ahead` get priority 0 so the swarm stops filling
  /// the disk; they get it back as the head moves.
  Future<void> _limitAhead(int head, int aheadBytes) async {
    final native = _nativeTorrent!;
    _aheadBytes = aheadBytes;
    final int headPiece = mapper.pieceForFileOffset(
      head.clamp(0, totalBytes - 1).toInt(),
    );
    final have = native.pieceBitfield();
    bool missing(int piece) => have[piece] == 0;
    final int boundary;
    if (aheadBytes <= 0 || (_criticalPressure?.call() ?? false)) {
      boundary = headPiece;
    } else {
      boundary = requestBoundary(
        headPiece: headPiece,
        budgetEnd: math.min(
          mapper.lastPiece + 1,
          headPiece + math.max(1, aheadBytes ~/ mapper.pieceLength),
        ),
        have: (piece) => !missing(piece),
        windowPieces: _windowPieces,
      );
    }
    if (boundary < _dormantStart) {
      for (var piece = boundary; piece < _dormantStart; piece++) {
        final isPinnedTail =
            aheadBytes > 0 &&
            _pinnedTailFirstPiece != null &&
            piece >= _pinnedTailFirstPiece!;
        if (missing(piece) && !_demandedPieces.contains(piece) && !isPinnedTail) {
          native.setPiecePriority(piece, 0);
        }
      }
    } else if (boundary > _dormantStart) {
      // Only from the play head on: after a far seek forward, the pieces
      // between the old window and the head stay unwanted.
      for (var piece = math.max(_dormantStart, headPiece); piece < boundary; piece++) {
        if (missing(piece)) native.setPiecePriority(piece, 4);
      }
    }
    _dormantStart = boundary;
    // Evicted pieces that fall back into the window are wanted again.
    final wanted = _evictedPieces
        .where((piece) => piece >= headPiece && piece < boundary)
        .toList();
    for (final piece in wanted) {
      native.setPiecePriority(piece, 4);
      _evictedPieces.remove(piece);
    }
  }

  Future<void> _evict(List<ByteRange> ranges) async {
    final native = _nativeTorrent!;
    final pieces = <int>[
      for (final range in ranges)
        for (final piece in mapper.piecesForFileRange(range))
          if (mapper.fileRangeForPiece(piece).start >= range.start &&
              mapper.fileRangeForPiece(piece).endInclusive <=
                  range.endInclusive)
            piece,
    ];
    if (pieces.isEmpty) return;
    _noteDownloaded();
    native.evictPieces(pieces);
    for (final piece in pieces) {
      // Forgotten pieces are not re-downloaded until something asks again.
      if (piece < _dormantStart) native.setPiecePriority(piece, 0);
      _demandedPieces.remove(piece);
      _evictedPieces.add(piece);
    }
    _changes.add(null);
  }

  /// One on-demand read of libtorrent's live counters.
  @override
  Future<TransportStats> readStats() async {
    final native = _nativeTorrent;
    if (native == null) {
      throw UnsupportedError('this torrent source has no live engine');
    }
    final status = native.status;
    final stats = native.stats;
    final pieces = native.pieceBitfield();
    _noteDownloaded();
    return TransportStats(
      downloadBytesPerSecond: status.downloadRate.toDouble(),
      downloadedBytes: _everDownloaded.ranges.fold<int>(
        0,
        (sum, r) => sum + r.length,
      ),
      totalBytes: totalBytes,
      torrent: TorrentStats(
        uploadBytesPerSecond: stats.uploadRate.toDouble(),
        seeds: stats.seeds,
        peers: stats.peers,
        swarmSeeds: stats.swarmSeeds < 0 ? null : stats.swarmSeeds,
        swarmPeers: stats.swarmPeers < 0 ? null : stats.swarmPeers,
        piecesHave: [
          for (var i = mapper.firstPiece; i <= mapper.lastPiece; i++)
            if (pieces[i] != 0) i,
        ].length,
        piecesTotal: mapper.lastPiece - mapper.firstPiece + 1,
        pieceSize: native.pieceLength,
        availability: stats.distributedCopies,
        infoHash: native.infoHash,
      ),
    );
  }

  SourceStatus get currentStatus {
    final native = _nativeTorrent;
    var rate = 0;
    if (native != null && _router.state != SourceState.failed) {
      try {
        final status = native.status;
        rate = status.downloadRate;
        _router.updatePeers(status.peers);
        _router.checkStall();
      } on LtNativeException catch (error) {
        _fail(error);
      }
    }
    final ranges = available;
    final failure = _router.failure;
    final state = failure != null
        ? _router.state
        : ranges.ranges.isEmpty
        ? _router.state
        : SourceState.ready;
    return SourceStatus(
      state: state,
      available: ranges,
      totalBytes: totalBytes,
      bytesPerSecond: rate.toDouble(),
      peersOrConnections: _router.peers,
      failure: failure,
    );
  }

  Future<void> seekHint(int byteOffset) async {
    final native = _nativeTorrent;
    if (native == null || _router.state == SourceState.failed) return;
    final gen = ++_seekGeneration;
    try {
      final offset = byteOffset.clamp(0, totalBytes - 1);
      await _governor?.seekTo(offset);
      if (_disposed || gen != _seekGeneration || _router.state == SourceState.failed) {
        return;
      }
      final piece = mapper.pieceForFileOffset(offset);
      _router.waitAt(piece, have: native.pieceAvailable(piece));
      final critical = _criticalPressure?.call() ?? false;
      _scheduler
          .plan(
            playHead: offset,
            mapper: mapper,
            available: available,
            bitrateBytesPerSecond: native.status.downloadRate,
            maxLookAheadBytes: critical
                ? 0
                : math.min(
                    _aheadBytes ?? torrentRequestWindowBytes,
                    _windowPieces * mapper.pieceLength,
                  ),
            prioritizeContainerTail:
                offset == 0 && !critical && !inRam && _pinnedTailFirstPiece != null,
          )
          .apply(
            clear: native.clearPieceDeadlines,
            prioritize: (piece, priority) {
              final isSpeculativeTail =
                  !critical &&
                  !inRam &&
                  (_aheadBytes == null || _aheadBytes! > 0) &&
                  _pinnedTailFirstPiece != null &&
                  piece >= _pinnedTailFirstPiece! &&
                  priority >= 6;
              return native.setPiecePriority(
                piece,
                _evictedPieces.contains(piece) ||
                        (piece >= _dormantStart &&
                            priority < 7 &&
                            !isSpeculativeTail)
                    ? 0
                    : priority,
              );
            },
            deadline: native.setPieceDeadline,
            demandedPieces: _demandedPieces.where(
              (p) => !native.pieceAvailable(p),
            ),
          );
    } on LtNativeException catch (error) {
      _fail(error);
    }
  }

  @override
  Future<void> waitFor(ByteRange range) async {
    final reader = Object();
    final waitClock = Stopwatch()..start();
    _governor?.readAt(reader, range.start);
    try {
      await seekHint(range.start);
      _ensureLive();
      final native = _nativeTorrent;
      if (native != null) {
        var order = 0;
        for (final piece in mapper.piecesForFileRange(range)) {
          _evictedPieces.remove(piece);
          if (!native.pieceAvailable(piece)) {
            _demandedPieces.add(piece);
            native.setPiecePriority(piece, 7);
            native.setPieceDeadline(piece, demandDeadlineMs(order++));
          }
        }
        _logger?.debug(
          'Torrent reader waiting',
          data: {
            'range': '$range',
            'missingPieces': mapper
                .piecesForFileRange(range)
                .where((p) => !native.pieceAvailable(p))
                .take(16)
                .toList(),
            'demandedPieces': _demandedPieces.length,
            'deadlinesMs': [for (var i = 0; i < math.min(order, 8); i++) demandDeadlineMs(i)],
            'aheadBytes': _aheadBytes,
          },
        );
      }
      while (true) {
        _ensureLive();
        if (available.containsRange(range)) break;
        _router.checkStall();
        if (_router.state == SourceState.failed) throw _router.failure!;
        if (native == null) {
          await _nextChange();
        } else {
          await Future.any<void>([
            _nextChange(),
            Future<void>.delayed(torrentStallThreshold),
          ]);
        }
      }
      if (native != null) {
        _demandedPieces.removeWhere(native.pieceAvailable);
        if (waitClock.elapsedMilliseconds > 250) {
          final st = native.status;
          _logger?.debug(
            'Torrent reader served after wait',
            data: {
              'range': '$range',
              'waitMs': waitClock.elapsedMilliseconds,
              'rateBps': st.downloadRate,
              'peers': st.peers,
            },
          );
        }
      }
    } finally {
      _governor?.readDone(reader);
    }
  }

  // dispose() closes the change stream; a parked waiter then gets "No
  // element". Treat that as a wake-up: the caller's loop sees `_disposed`.
  Future<void> _nextChange() =>
      _changes.stream.first.then<void>((_) {}, onError: (Object _) {});

  /// A disposed source ends quietly. A torrent closed while this source is
  /// still open is a failure, shown through [currentStatus] and the range
  /// response, never a bare "Bad state" from the native handle.
  void _ensureLive() {
    if (_disposed) throw const SparseSourceDisposed();
    if (_router.state == SourceState.failed) throw _router.failure!;
    final native = _nativeTorrent;
    if (native == null || !native.isClosed) return;
    final failure = TransportFailure.engineUnavailable(
      cause: 'the torrent was closed while its stream was still open',
    );
    _router.failure ??= failure;
    _router.state = SourceState.failed;
    _changes.add(null);
    throw failure;
  }

  TransportFailure _fail(Object error) {
    if (_router.state == SourceState.failed && _router.failure != null) {
      return _router.failure!;
    }
    final failure = error is TransportFailure
        ? error
        : TransportFailure.engineUnavailable(cause: error);
    _router.failure = failure;
    _router.state = SourceState.failed;
    if (!_changes.isClosed) _changes.add(null);
    return failure;
  }

  Future<void> Function()? _onDiskFull;
  bool _recoveringDiskFull = false;

  /// libtorrent pauses a torrent on a file error. A full disk is not a
  /// failure: the torrent moves to memory and goes on (a torrent that cannot
  /// move is resumed after the cache drops to its floor).
  Future<void> _recoverDiskFull() async {
    if (_recoveringDiskFull) return;
    _recoveringDiskFull = true;
    try {
      await _onDiskFull!();
      if (!_disposed && _ramFallback != null) {
        await _moveToRam();
        _logger?.info('Storage: disk full -> torrent moved to memory');
      } else if (!_disposed) {
        _nativeTorrent!.clearError();
        _logger?.info('Storage: torrent resumed after the disk-full error');
      }
    } on Object catch (error, stack) {
      _logger?.error('Disk-full recovery failed', error: error, stack: stack);
      _router.route(TorrentAlert(TorrentAlertKind.fileError, error: error));
      _changes.add(null);
    } finally {
      _recoveringDiskFull = false;
    }
  }

  @visibleForTesting
  void onAlert(LtAlertEvent event) {
    if (event.torrent != 0 &&
        event.torrent != _nativeTorrent?.nativeHandle.address) {
      return;
    }
    // The memory cap of a torrent in memory (ENOMEM): libtorrent drops the
    // peer that sent the block and carries on, the stream is not affected.
    if (event.kind == 4 && inRam && event.errorCode == _enomem) {
      _logger?.warn('Storage: memory cap of the torrent reached, a peer was dropped');
      return;
    }
    if (event.kind == 4 &&
        _onDiskFull != null &&
        !inRam &&
        isDiskFullErrno(event.errorCode)) {
      unawaited(_recoverDiskFull());
      return;
    }
    final kind = switch (event.kind) {
      1 => TorrentAlertKind.metadataReceived,
      2 => TorrentAlertKind.pieceFinished,
      3 => TorrentAlertKind.torrentError,
      4 => TorrentAlertKind.fileError,
      5 => TorrentAlertKind.trackerError,
      6 => TorrentAlertKind.torrentFinished,
      7 => TorrentAlertKind.stateChanged,
      8 => TorrentAlertKind.peerDisconnected,
      _ => null,
    };
    if (kind == null || _disposed) return;
    _router.route(
      TorrentAlert(
        kind,
        piece: event.piece < 0 ? null : event.piece,
        peerCount: event.peers < 0 ? null : event.peers,
        error: event.errorCode == 0
            ? event.message
            : '${event.errorCode}: ${event.message}',
      ),
    );
    _changes.add(null);
    if (kind == TorrentAlertKind.metadataReceived) {
      prioritizeContainerHeaders(includeTail: !inRam);
    }
    if (kind == TorrentAlertKind.pieceFinished) {
      if (!inRam) _ensureSparse();
      // The window's last piece slides it on at once; poke() may skip it (200 ms throttle).
      if (_windowDone()) {
        _governor?.reevaluate();
      } else {
        _governor?.poke();
      }
    }
  }

  @override
  Stream<List<int>> read(ByteRange range) async* {
    if (_nativeTorrent != null) {
      final reader = Object();
      var offset = range.start;
      _governor?.readAt(reader, offset);
      try {
        while (offset <= range.endInclusive) {
          _ensureLive();
          final end = (offset + 256 * 1024 - 1).clamp(
            offset,
            range.endInclusive,
          );
          final chunk = ByteRange(offset, end);
          await waitFor(chunk);
          final bytes = Uint8List(chunk.length);
          final count = _nativeTorrent.read(fileIndex, offset, bytes);
          if (count != bytes.length) {
            throw StateError('short torrent read: $chunk');
          }
          yield bytes;
          final previousPiece = mapper.pieceForFileOffset(
            offset.clamp(0, totalBytes - 1).toInt(),
          );
          offset = end + 1;
          _governor?.readAt(reader, offset);
          if (_minimalRamRing &&
              offset < totalBytes &&
              mapper.pieceForFileOffset(offset.clamp(0, totalBytes - 1).toInt()) >
                  previousPiece) {
            // Minimal 2-4 piece RAM ring: release completed pieces behind the
            // play head as soon as playback finishes reading them.
            _governor?.reevaluate();
          }
        }
      } finally {
        _logger?.debug(
          'Torrent reader released',
          data: {'range': '$range', 'offset': offset},
        );
        _governor?.readDone(reader);
      }
      return;
    }
    final raf = await file.open();
    try {
      var offset = range.start;
      while (offset <= range.endInclusive) {
        final end = (offset + 256 * 1024 - 1).clamp(offset, range.endInclusive);
        final chunk = ByteRange(offset, end);
        await waitFor(chunk);
        await raf.setPosition(mapper.fileOffsetInTorrent + offset);
        final bytes = await raf.read(chunk.length);
        if (bytes.length != chunk.length) {
          throw StateError('short torrent read: $chunk');
        }
        yield bytes;
        offset = end + 1;
      }
    } finally {
      await raf.close();
    }
  }

  @override
  void releaseDemand(Object token) {}
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _alertSubscription?.cancel();
    await _changes.close();
    await _governor?.dispose();
  }
}
