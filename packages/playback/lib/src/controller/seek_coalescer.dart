import 'dart:async';

/// Coalesces rapid scrub or skip requests into one in-flight engine command
/// plus the newest pending target. When [debounce] is positive, rapid requests
/// inside the debounce window update [previewTarget] immediately and dispatch
/// a single [issue] call once taps settle. The final request is always issued
/// unless reset by session/source replacement.
final class SeekCoalescer {
  SeekCoalescer({
    required this.issue,
    this.epsilon = const Duration(milliseconds: 250),
    this.debounce = Duration.zero,
  });

  final Future<void> Function(Duration target) issue;
  final Duration epsilon;
  final Duration debounce;
  Duration? _inFlight;
  Duration? _pending;
  Duration? _debouncedTarget;
  Timer? _debounceTimer;
  final _waiters = <Completer<void>>[];
  int _generation = 0;

  int get generation => _generation;

  /// Latest requested target while a debounce or in-flight seek is pending.
  Duration? get previewTarget => _debouncedTarget ?? _pending ?? _inFlight;

  /// Cancels pending seeks and invalidates any in-flight completion when the
  /// playback session/source is stopped, replaced, or disposed.
  void reset() {
    _generation++;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _debouncedTarget = null;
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
    final debounced = _debouncedTarget;
    if ((current != null && _near(current, target) && pending == null && debounced == null) ||
        (pending != null && _near(pending, target)) ||
        (debounced != null && _near(debounced, target))) {
      return Future<void>.value();
    }
    _generation++;
    final completion = Completer<void>();
    _waiters.add(completion);
    if (debounce > Duration.zero) {
      _debouncedTarget = target;
      _debounceTimer?.cancel();
      final gen = _generation;
      _debounceTimer = Timer(debounce, () => _flushDebounced(gen));
      return completion.future;
    }
    if (current == null) {
      unawaited(_run(target, _generation));
    } else {
      _pending = target;
    }
    return completion.future;
  }

  void _flushDebounced(int gen) {
    _debounceTimer = null;
    if (gen != _generation) return;
    final target = _debouncedTarget;
    _debouncedTarget = null;
    if (target == null) return;
    if (_inFlight == null) {
      unawaited(_run(target, gen));
    } else {
      _pending = target;
    }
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
    if (_inFlight == null &&
        _pending == null &&
        _debouncedTarget == null &&
        _waiters.isEmpty) {
      return;
    }
    _inFlight = null;
    final next = _pending;
    _pending = null;
    if (next != null) {
      await _run(next, _generation);
      return;
    }
    if (_debounceTimer?.isActive ?? false) {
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
