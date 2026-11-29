import 'dart:async';

/// ffmpeg's `tcp:` read errors during open are often followed by its own
/// reconnect (`stream-lavf-o reconnect=1`), so they must not fail the open on
/// their own. While opening they are held; the open fails with the held
/// message only if no file was loaded when the open finishes. Real failures
/// (mpv's "Failed to open ...", a thrown open) are not `tcp:` lines and still
/// fail at once.
class OpenReadErrorGate {
  bool _opening = false;
  String? _held;

  void begin() {
    _opening = true;
    _held = null;
  }

  /// True when [message] was held and must not be reported as a failure now.
  bool hold(String message) {
    if (!_opening || !message.trim().startsWith('tcp:')) return false;
    _held = message;
    return true;
  }

  /// Ends the opening window; returns the held message if the open failed.
  String? end({required bool loaded}) {
    final held = _held;
    _opening = false;
    _held = null;
    return loaded ? null : held;
  }
}

/// After the open, an ffmpeg `tcp:` error is usually a reconnect attempt
/// (`stream-lavf-o reconnect=1`; ffmpeg logs "Will reconnect" right after) while
/// the already buffered video keeps playing. It fails playback only when the
/// position has not moved for [grace] while the player was meant to be playing.
class PlaybackReadErrorWatch {
  PlaybackReadErrorWatch({this.grace = const Duration(seconds: 15)});

  final Duration grace;
  Timer? _timer;

  /// Starts watching unless a watch is already running.
  void hold(
    String message, {
    required Duration Function() position,
    required bool Function() playing,
    required void Function(String message) fail,
  }) {
    if (_timer != null) return;
    final start = position();
    _timer = Timer(grace, () {
      _timer = null;
      final moved = position() - start;
      if (playing() && moved < const Duration(seconds: 2)) fail(message);
    });
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
  }
}
