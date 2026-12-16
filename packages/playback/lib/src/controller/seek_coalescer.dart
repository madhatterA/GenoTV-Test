import 'dart:async';

/// Coalesces rapid scrub requests into one in-flight engine command plus the
/// newest pending target. The final request is always issued unless reset by
/// session/source replacement.
final class SeekCoalescer {
  SeekCoalescer({
    required this.issue,
    this.epsilon = const Duration(milliseconds: 250),
  });

  final Future<void> Function(Duration target) issue;
  final Duration epsilon;
  Duration? _inFlight;
  Duration? _pending;
  final _waiters = <Completer<void>>[];
  int _generation = 0;

  int get generation => _generation;

  /// Cancels pending seeks and invalidates any in-flight completion when the
  /// playback session/source is stopped, replaced, or disposed.
  void reset() {
    _generation++;
    _pending = null;
    _inFlight = null;
    final waiters = List<Completer<void>>.from(_waiters);
    _waiters.clear();
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  Future<void> request(Duration target) {
    final current = _inFlight;
    final pending = _pending;
    if ((current != null && _near(current, target)) ||
        (pending != null && _near(pending, target))) {
      return Future<void>.value();
    }
    _generation++;
    final completion = Completer<void>();
    _waiters.add(completion);
    if (current == null) {
      unawaited(_run(target, _generation));
    } else {
      _pending = target;
    }
    return completion.future;
  }

  bool _near(Duration a, Duration b) => (a - b).abs() <= epsilon;

  Future<void> _run(Duration target, int gen) async {
    _inFlight = target;
    Object? error;
    StackTrace? stack;
    try {
      await issue(target);
    } catch (e, s) {
      error = e;
      stack = s;
    }
    // Discard stale completion / pending queue if reset happened while in-flight.
    if (_inFlight == null && _pending == null && _waiters.isEmpty) {
      return;
    }
    _inFlight = null;
    final next = _pending;
    _pending = null;
    if (next != null) {
      await _run(next, _generation);
      return;
    }
    final waiters = List<Completer<void>>.from(_waiters);
    _waiters.clear();
    for (final waiter in waiters) {
      if (!waiter.isCompleted) {
        if (error != null) {
          waiter.completeError(error, stack!);
        } else {
          waiter.complete();
        }
      }
    }
  }
}
