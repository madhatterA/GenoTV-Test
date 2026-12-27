/// Tracks whether the opening screen is still making progress. Feed it a signature of everything that can
/// move (bytes on hand, buffering percent, source state); when the signature has not changed for [limit],
/// [stalled] turns true.
class OpeningWatchdog {
  OpeningWatchdog({this.limit = const Duration(seconds: 30)});

  final Duration limit;
  String? _signature;
  DateTime? _changedAt;

  /// Records [signature] seen at [now].
  void observe(String signature, DateTime now) {
    if (signature != _signature || _changedAt == null) {
      _signature = signature;
      _changedAt = now;
    }
  }

  bool stalled(DateTime now) =>
      _changedAt != null && now.difference(_changedAt!) >= limit;

  /// True when the opening screen has buffered data ready (e.g.
  /// `demuxerCacheFull` or positive buffered bytes) and an active hardware
  /// decoder, yet playback time remains at `0:00` for at least [threshold].
  bool stalledAtZeroWithHwdec({
    required DateTime now,
    required Duration position,
    required bool dataReady,
    required String? hwdecCurrent,
    Duration threshold = const Duration(seconds: 4),
  }) {
    if (position > Duration.zero || !dataReady) return false;
    final hw = (hwdecCurrent ?? '').trim().toLowerCase();
    if (hw.isEmpty || hw == 'no' || hw == 'none') return false;
    return _changedAt != null && now.difference(_changedAt!) >= threshold;
  }

  void reset() {
    _signature = null;
    _changedAt = null;
  }
}
