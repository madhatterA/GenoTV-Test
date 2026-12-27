import 'dart:math' as math;

import 'package:contracts/contracts.dart';

import 'piece_mapper.dart';

const int criticalWindowBytes = 5 * 1024 * 1024;
const int lookAheadWindowBytes = 30 * 1024 * 1024;

/// Leading container header bytes prioritized immediately on metadata arrival
/// (MP4 `ftyp`/`moov`, MKV EBML header & Tracks).
const int containerHeaderBytes = 2 * 1024 * 1024;

/// Trailing container metadata/cue bytes prioritized immediately on metadata
/// arrival (MP4 trailing `moov` atoms and MKV `SeekHead` + `Cues`).
const int containerTailBytes = 2 * 1024 * 1024;

/// Media time the look-ahead window covers once the bitrate is known.
const int lookAheadSeconds = 120;

/// Upper bound for a piece deadline. Deadlines are a scheduling hint, and the
/// native FFI parameter is Int32 -- an unclamped value computed from a very low
/// observed download rate overflows it and is rejected by the shim's `ms < 0`
/// guard (see bug_history.md). Two minutes is far beyond any useful ordering
/// horizon for playback and is safely inside Int32.
const int maxPieceDeadlineMs = 120 * 1000;

/// Deadline of the [index]-th demanded piece (0-based, in play order): 0, 200, 400 ... 1600 ms, so
/// libtorrent fetches them in order instead of treating all as equally urgent.
int demandDeadlineMs(int index) => math.min(index, 8) * 200;

/// Minimum number of leading pieces (`0..2`) kept at strict top priority on
/// initial magnet open so `piece 0` never starves behind speculative tail reads.
const int containerHeaderMinPieces = 3;

/// Immediate top-priority deadline for leading container header pieces
/// (`0, 50, 100, ...` ms, capped at 500 ms).
int containerHeaderDeadlineMs(int index) => math.min(index, 10) * 50;

/// Deferred deadline for speculative trailing container pieces (`1500, 1700, ...`
/// ms) so leading pieces `0..2` strictly win peer requests on initial open.
int containerTailDeadlineMs(int index) => 1500 + math.min(index, 10) * 200;

class PieceOperation {
  const PieceOperation({
    required this.piece,
    required this.priority,
    this.deadlineMs,
  });
  final int piece;
  final int priority;
  final int? deadlineMs;
}

class PieceSchedule {
  const PieceSchedule({
    required this.clearDeadlines,
    required this.demotePieces,
    required this.operations,
  });

  final bool clearDeadlines;
  final List<int> demotePieces;
  final List<PieceOperation> operations;

  void apply({
    required void Function() clear,
    required void Function(int piece, int priority) prioritize,
    required void Function(int piece, int deadlineMs) deadline,
    Iterable<int> demandedPieces = const [],
  }) {
    if (clearDeadlines) clear();
    for (final piece in demotePieces) {
      prioritize(piece, 4);
    }
    for (final operation in operations) {
      prioritize(operation.piece, operation.priority);
      final milliseconds = operation.deadlineMs;
      if (milliseconds != null) deadline(operation.piece, milliseconds);
    }
    // A probe can change the play head while another response still needs bytes.
    var order = 0;
    for (final piece in demandedPieces) {
      prioritize(piece, 7);
      deadline(piece, demandDeadlineMs(order++));
    }
  }
}

/// Pure deadline policy. Deadlines schedule work; they are not completion guarantees.
class PieceScheduler {
  final Map<int, PieceOperation> _active = <int, PieceOperation>{};
  int? _currentPiece;

  /// Builds startup container piece operations for the selected file:
  /// - Leading pieces (`0..2` / first ~2 MiB): strictly highest priority
  ///   (`priority: 7`, deadlines `0, 50, 100, ...` ms).
  /// - Speculative trailing pieces (last ~1–2 MiB for MP4 `moov` / MKV Cues):
  ///   demoted (`priority: 6`, deadlines `>= 1500` ms) on initial open so leading
  ///   pieces never starve behind tail pieces; tail pieces are promoted to
  ///   `priority: 7` only when playback actually demands bytes near EOF.
  static List<PieceOperation> planContainerHeaders({
    required PieceMapper mapper,
    required RangeSet available,
    int headBytes = containerHeaderBytes,
    int tailBytes = containerTailBytes,
    bool includeTail = true,
  }) {
    if (mapper.fileLength <= 0) return const <PieceOperation>[];
    final headPieces = <int>[];
    final tailPieces = <int>[];
    final seen = <int>{};
    void collectPiece(int piece, List<int> target) {
      if (piece < mapper.firstPiece || piece > mapper.lastPiece) return;
      if (!seen.add(piece)) return;
      if (available.containsRange(mapper.fileRangeForPiece(piece))) return;
      target.add(piece);
    }

    void collectRange(ByteRange range, List<int> target) {
      for (final piece in mapper.piecesForFileRange(range)) {
        collectPiece(piece, target);
      }
    }

    if (headBytes > 0) {
      final headEnd = math.min(mapper.fileLength - 1, headBytes - 1);
      collectRange(ByteRange(0, headEnd), headPieces);
      final minHeadLast = math.min(
        mapper.lastPiece,
        mapper.firstPiece + containerHeaderMinPieces - 1,
      );
      for (var piece = mapper.firstPiece; piece <= minHeadLast; piece++) {
        collectPiece(piece, headPieces);
      }
    }
    if (includeTail && tailBytes > 0) {
      final tailStart = math.max(0, mapper.fileLength - tailBytes);
      collectRange(ByteRange(tailStart, mapper.fileLength - 1), tailPieces);
    }
    return <PieceOperation>[
      for (var i = 0; i < headPieces.length; i++)
        PieceOperation(
          piece: headPieces[i],
          priority: 7,
          deadlineMs: containerHeaderDeadlineMs(i),
        ),
      for (var j = 0; j < tailPieces.length; j++)
        PieceOperation(
          piece: tailPieces[j],
          priority: 6,
          deadlineMs: containerTailDeadlineMs(j),
        ),
    ];
  }

  PieceSchedule plan({
    required int playHead,
    required PieceMapper mapper,
    required RangeSet available,
    int? bitrateBytesPerSecond,
    int? maxLookAheadBytes,
    bool prioritizeContainerTail = false,
    int containerTailWindowBytes = containerTailBytes,
  }) {
    final current = mapper.pieceForFileOffset(
      playHead.clamp(0, mapper.fileLength - 1),
    );
    final criticalPieces = (criticalWindowBytes / mapper.pieceLength).ceil();
    final rate = bitrateBytesPerSecond == null || bitrateBytesPerSecond <= 0
        ? 1 * 1024 * 1024
        : bitrateBytesPerSecond;
    // ~2 minutes of media ahead (never below the 30 MB floor); the cache
    // limit may leave less room ahead than that.
    final wanted = math.max(lookAheadWindowBytes, lookAheadSeconds * rate);
    final lookAheadBytes = maxLookAheadBytes == null
        ? wanted
        : math.min(wanted, maxLookAheadBytes);
    final lookAheadPieces = math.max(
      1,
      (lookAheadBytes / mapper.pieceLength).ceil(),
    );
    final desired = <int, PieceOperation>{};
    final windowEnd = (current + lookAheadPieces - 1).clamp(
      current,
      mapper.lastPiece,
    );
    for (var piece = current; piece <= windowEnd; piece++) {
      final range = mapper.fileRangeForPiece(piece);
      if (available.containsRange(range)) continue;
      final ahead = piece - current;
      if (ahead < criticalPieces) {
        desired[piece] = PieceOperation(
          piece: piece,
          priority: 7,
          deadlineMs: ((ahead + 1) * mapper.pieceLength * 1000 / rate)
              .round()
              .clamp(0, maxPieceDeadlineMs),
        );
      } else {
        desired[piece] = PieceOperation(piece: piece, priority: 6);
      }
    }
    if (prioritizeContainerTail && playHead == 0) {
      final headOps = planContainerHeaders(
        mapper: mapper,
        available: available,
        tailBytes: 0,
        includeTail: false,
      );
      for (final op in headOps) {
        desired[op.piece] = op;
      }
      if (containerTailWindowBytes > 0) {
        final tailOps = planContainerHeaders(
          mapper: mapper,
          available: available,
          headBytes: 0,
          tailBytes: containerTailWindowBytes,
          includeTail: true,
        );
        for (final op in tailOps) {
          final existing = desired[op.piece];
          if (existing == null ||
              existing.priority < op.priority ||
              (existing.priority == op.priority && existing.deadlineMs == null)) {
            desired[op.piece] = op;
          }
        }
      }
    }
    final clearDeadlines =
        _currentPiece != null && (current - _currentPiece!).abs() > 1;
    final demote = _active.keys
        .where((piece) => !desired.containsKey(piece))
        .toList(growable: false);
    final operations = desired.entries
        .where((entry) => !_active.containsKey(entry.key))
        .map((entry) => entry.value)
        .toList(growable: false);
    _active
      ..clear()
      ..addAll(desired);
    _currentPiece = current;
    return PieceSchedule(
      clearDeadlines: clearDeadlines,
      demotePieces: demote,
      operations: operations,
    );
  }
}
