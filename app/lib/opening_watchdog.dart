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

  void reset() {
    _signature = null;
    _changedAt = null;
  }
}
