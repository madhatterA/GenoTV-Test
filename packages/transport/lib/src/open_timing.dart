import 'package:core/core.dart';

/// Milliseconds since a stream was opened, logged at info under the `open-timing` scope, so an exported log
/// shows where the time to the first picture goes.
class OpenTiming {
  OpenTiming(AppLogger logger) : _log = logger.scoped('open-timing');

  final AppLogger _log;
  final Stopwatch _clock = Stopwatch()..start();
  final Set<String> _seen = <String>{};

  void mark(String event) => _log.info('+${_clock.elapsedMilliseconds} ms $event');

  /// Only the first call for [event] logs.
  void markOnce(String event) {
    if (_seen.add(event)) mark(event);
  }
}
