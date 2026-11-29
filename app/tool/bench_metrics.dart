/// Small, testable measurement primitives used only by the performance harness.
final class BenchmarkClock {
  BenchmarkClock() : _stopwatch = Stopwatch()..start();

  final Stopwatch _stopwatch;

  double get milliseconds => _stopwatch.elapsedMicroseconds / 1000;
}

final class BenchmarkBoundary {
  const BenchmarkBoundary._();

  static void requireOrdered({
    required String name,
    required double startMs,
    required double endMs,
  }) {
    if (endMs < startMs) {
      throw StateError('$name ended before it started');
    }
  }
}
