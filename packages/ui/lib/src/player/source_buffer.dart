import 'package:contracts/contracts.dart';
import 'package:flutter/widgets.dart';

/// How far ahead of [position] the source has bytes on hand, as playback time. The Info panel's
/// "Downloaded" and the progress rail's buffered highlight both come from the transport's available
/// ranges through this one value; the engine's own (memory-capped) demuxer buffer only wins when it holds more —
/// except while the player is [buffering]: it is starved then, so only the bytes on hand at the play position
/// count (a stale demuxer figure must not show "30 s cached" at 0 %).
Duration bufferedAheadFromSource({
  required Duration position,
  required Duration duration,
  required SourceStatus? status,
  required Duration engineAhead,
  bool buffering = false,
}) {
  final total = status?.totalBytes;
  if (status == null ||
      total == null ||
      total <= 0 ||
      duration <= Duration.zero) {
    return engineAhead;
  }
  final fraction = (position.inMicroseconds / duration.inMicroseconds).clamp(
    0.0,
    1.0,
  );
  final offset = (fraction * total).floor().clamp(0, total - 1);
  final gap = status.available.firstGapFrom(offset);
  final endByte = gap.start.clamp(0, total);
  final ahead = Duration(
    microseconds:
        (endByte / total * duration.inMicroseconds).round() -
        position.inMicroseconds,
  );
  final best = buffering || ahead > engineAhead ? ahead : engineAhead;
  final remaining = duration - position;
  if (best.isNegative) return Duration.zero;
  return best > remaining ? remaining : best;
}

/// Normalizes the transport's downloaded byte ranges (`StreamHandle.available`,
/// i.e. [SourceStatus.available]) over [SourceStatus.totalBytes] into `[0, 1]`
/// fractional spans for painting downloaded segments on `ProgressRail`.
///
/// Kept strictly distinct from mpv's demuxer cache (`PlaybackState.bufferedAhead`)
/// per `planning/CONTRACTS.md`.
List<({double start, double end})> downloadedFractionsFromSource(
  SourceStatus? status,
) {
  final total = status?.totalBytes;
  if (status == null || total == null || total <= 0) {
    return const <({double start, double end})>[];
  }
  final result = <({double start, double end})>[];
  for (final range in status.available.ranges) {
    final start = (range.start / total).clamp(0.0, 1.0);
    final end = ((range.endInclusive + 1) / total).clamp(0.0, 1.0);
    if (end > start) {
      result.add((start: start, end: end));
    }
  }
  return List.unmodifiable(result);
}

/// The player's current [SourceStatus] for the progress rail.
class SourceBufferScope extends InheritedWidget {
  const SourceBufferScope({
    required this.status,
    required super.child,
    super.key,
  });

  final SourceStatus? status;

  static SourceStatus? of(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<SourceBufferScope>()
      ?.status;

  @override
  bool updateShouldNotify(SourceBufferScope old) => status != old.status;
}
