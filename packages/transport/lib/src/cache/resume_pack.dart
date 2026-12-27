import 'dart:convert';
import 'dart:math' as math;

import 'package:contracts/contracts.dart';

import 'range_ops.dart';

const int _mib = 1024 * 1024;

/// A closed title keeps this much of its file start, file end and the data
/// just behind where playback stopped when the rest of its cache is evicted.
const int packHeadBytes = 8 * _mib;
const int packTailBytes = 8 * _mib;
const int packBehindBytes = 4 * _mib;

/// A title is finished (never packed, evicted first) from this fraction on.
const double finishedFraction = 0.9;

/// Bytes kept after the stop position: a twentieth of the disk budget, 32 to 256 MiB.
int packAheadBytes(int diskBudget) =>
    (diskBudget ~/ 20).clamp(32 * _mib, 256 * _mib).toInt();

/// The ranges of a title of [total] bytes that its pack keeps: head, tail and
/// `[stop - 4 MiB, stop + ahead)`. Merged; when they cover the whole file the
/// pack is the whole file.
RangeSet packRanges({required int total, required int stop, required int ahead}) {
  if (total <= 0) return RangeSet.empty();
  final last = total - 1;
  int clamp(int v) => v.clamp(0, last).toInt();
  final at = clamp(stop);
  var keep = RangeSet.empty();
  keep = keep.add(ByteRange(0, clamp(packHeadBytes - 1)));
  keep = keep.add(ByteRange(clamp(total - packTailBytes), last));
  keep = keep.add(ByteRange(clamp(at - packBehindBytes), clamp(at + ahead - 1)));
  return keep;
}

/// [have] without the parts outside [keep].
RangeSet withinRanges(RangeSet have, RangeSet keep) {
  var result = RangeSet.empty();
  for (final window in keep.ranges) {
    for (final part in intersectRange(have, window).ranges) {
      result = result.add(part);
    }
  }
  return result;
}

/// [have] without the parts inside [keep].
RangeSet outsideRanges(RangeSet have, RangeSet keep) {
  var result = have;
  for (final window in keep.ranges) {
    result = subtractRange(result, window);
  }
  return result;
}

/// The `<hash>.pack` sidecar next to a title's `<hash>.resume`: where playback
/// stopped, written when the stream closes.
class PackInfo {
  const PackInfo({
    required this.key,
    required this.stop,
    required this.total,
    required this.finished,
    required this.packed,
    this.validator,
    this.pieceLength,
    this.fileOffset,
  });

  /// Pack for a title that just closed at [stop].
  factory PackInfo.closed({
    required String key,
    required int stop,
    required int total,
    String? validator,
    int? pieceLength,
    int? fileOffset,
  }) => PackInfo(
    key: key,
    stop: math.max(0, math.min(stop, total)),
    total: total,
    finished: stop >= total * finishedFraction,
    packed: false,
    validator: validator,
    pieceLength: pieceLength,
    fileOffset: fileOffset,
  );

  final String key;
  final int stop;
  final int total;
  final bool finished;
  final bool packed;

  /// Optional HTTP validator (`ETag` / `Last-Modified`) for size-scoped cache
  /// verification.
  final String? validator;

  /// Torrents only: the geometry that maps file bytes to pieces.
  final int? pieceLength;
  final int? fileOffset;

  /// Size-scoped identity so alternate mirrors with different byte sizes do
  /// not collide on one pack record.
  String get scopedKey => total > 0 ? '$key|size:$total' : key;

  PackInfo asPacked() => PackInfo(
    key: key,
    stop: stop,
    total: total,
    finished: finished,
    packed: true,
    validator: validator,
    pieceLength: pieceLength,
    fileOffset: fileOffset,
  );

  String toJson() => jsonEncode({
    'key': key,
    'stop': stop,
    'total': total,
    'finished': finished,
    'packed': packed,
    if (validator != null) 'validator': validator,
    if (pieceLength != null) 'pieceLength': pieceLength,
    if (fileOffset != null) 'fileOffset': fileOffset,
  });

  /// Null when [text] is not a pack record.
  static PackInfo? tryParse(String text) {
    try {
      final map = jsonDecode(text) as Map<String, dynamic>;
      return PackInfo(
        key: map['key'] as String,
        stop: map['stop'] as int,
        total: map['total'] as int,
        finished: map['finished'] as bool,
        packed: map['packed'] as bool,
        validator: map['validator'] as String?,
        pieceLength: map['pieceLength'] as int?,
        fileOffset: map['fileOffset'] as int?,
      );
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }
}
