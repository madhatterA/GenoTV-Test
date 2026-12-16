import 'dart:async';

/// Cooperative cancellation handle for superseding in-flight requests.
final class RequestCancelToken {
  final Completer<void> _cancelled = Completer<void>();
  final List<void Function()> _listeners = <void Function()>[];

  bool get isCancelled => _cancelled.isCompleted;
  Future<void> get whenCancelled => _cancelled.future;

  /// Registers [listener] to run when cancelled (or immediately if already
  /// cancelled) and returns a callback to unregister it.
  void Function() onCancel(void Function() listener) {
    if (isCancelled) {
      listener();
      return () {};
    }
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }

  void cancel() {
    if (_cancelled.isCompleted) return;
    _cancelled.complete();
    final copy = List<void Function()>.of(_listeners);
    _listeners.clear();
    for (final listener in copy) {
      listener();
    }
  }
}

/// Thrown when an in-flight request is cancelled by a newer caller action.
final class RequestCancelledException implements Exception {
  const RequestCancelledException();

  @override
  String toString() => 'RequestCancelledException';
}
