import 'dart:math' as math;

/// Positions delivered to the player, never bytes arriving from the network.
/// Read bursts are grouped into one-second samples. Seeks start a new sample.
final class HttpReadWindow {
  HttpReadWindow({required this.elapsed, required this.pressure});

  final Duration Function() elapsed;
  final bool Function() pressure;
  static const _chunk = 1024 * 1024;
  static const _initial = 4 * _chunk;
  final _rates = <({Duration at, int rate})>[];
  Duration? _start;
  Duration? _lastRewind;
  int _last = 0;
  int _bytes = 0;
  int _stop = 0;
  int _high = 0;

  void read(int position) {
    final now = elapsed();
    final delta = position - _last;
    _last = position;
    final age = now - (_start ?? now);
    if (_start == null || delta < 0 || delta > _chunk || age.inSeconds >= 3) {
      _start = now;
      _bytes = 0;
      return;
    }
    _bytes += delta;
    if (age.inSeconds < 1) return;
    final rate = _bytes * Duration.microsecondsPerSecond ~/ age.inMicroseconds;
    _expire(now);
    if (rate > 0) _rates.add((at: now, rate: rate));
    _start = now;
    _bytes = 0;
  }

  void _expire(Duration now) {
    _rates.removeWhere((sample) => (now - sample.at).inSeconds >= 5);
  }

  void seek(int position, {required bool held}) {
    if (held && position < _last) _lastRewind = elapsed();
    _last = position;
    _start = null;
    _stop = 0;
  }

  /// The exclusive end stays fixed while the reader drains the top half.
  /// A changed grant or target applies immediately, even while paused.
  int ahead(int head, int capacity, {required bool disk}) {
    _expire(elapsed());
    final peak = _rates.fold<int>(0, (v, s) => math.max(v, s.rate));
    final seconds = pressure()
        ? 4
        : disk
        ? 12
        : 6;
    final target = peak == 0
        ? _initial
        : ((peak * seconds + _chunk - 1) ~/ _chunk) * _chunk;
    final high = math.min(capacity, target);
    final remaining = _stop - head;
    if (_high != high || remaining > high || remaining * 2 < high) {
      _high = high;
      _stop = head + high;
    }
    return _stop - head;
  }

  /// Never trade forward coverage for history. Only a cached backward seek
  /// temporarily expands the rewind allowance.
  int history(int capacity, int base, int forward) {
    if (pressure()) return 0;
    final rewind = _lastRewind;
    final reused = rewind != null && (elapsed() - rewind).inSeconds < 30;
    final wanted = reused ? math.max(base, capacity ~/ 3) : base;
    return math.min(wanted, math.max(0, capacity - math.max(forward, _high)));
  }
}
