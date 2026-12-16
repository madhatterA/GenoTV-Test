import 'dart:async';

/// True when an error/message represents a permanent HTTP 401/403 or access
/// authorization rejection that must fail visibly without blind retries.
bool isPermanentAuthMessage(String message) {
  final text = message.toLowerCase();
  return RegExp(r'(?:^|\b)(401|403)(?:\b|$)').hasMatch(text) ||
      text.contains('unauthorized') ||
      text.contains('forbidden') ||
      text.contains('authentication required') ||
      text.contains('access denied');
}

/// ffmpeg's `tcp:` read errors during open are often followed by its own
/// reconnect (`stream-lavf-o reconnect=1`), so they must not fail the open on
/// their own. While opening they are held; the open fails with the held
/// message only if no file was loaded when the open finishes. Real failures
/// (mpv's "Failed to open ...", a thrown open, or permanent 401/403 auth
/// errors) are never held.
class OpenReadErrorGate {
  bool _opening = false;
  String? _held;

  void begin() {
    _opening = true;
    _held = null;
  }

  /// True when [message] was held and must not be reported as a failure now.
  bool hold(String message) {
    if (!_opening ||
        isPermanentAuthMessage(message) ||
        !message.trim().startsWith('tcp:')) {
      return false;
    }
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

  bool get isActive => _timer != null;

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

/// Allows at most one bounded recovery attempt for a transient read failure,
/// resetting the budget only after [sustainedProgress] of continuous decoded
/// playback (never resetting on zero/stalled progress or permanent auth errors).
final class TransientReadRecovery {
  TransientReadRecovery({
    this.sustainedProgress = const Duration(seconds: 10),
    this.sustainedElapsed = Duration.zero,
    Duration Function()? elapsed,
  }) {
    final clock = Stopwatch()..start();
    _elapsed = elapsed ?? () => clock.elapsed;
  }

  final Duration sustainedProgress;
  final Duration sustainedElapsed;
  late final Duration Function() _elapsed;
  bool _available = true;
  int _attemptsUsed = 0;
  Duration? _anchorPosition;
  Duration? _anchorTime;

  bool get recoveryAvailable => _available;
  int get attemptsUsed => _attemptsUsed;

  /// Consumes the single bounded recovery allowance unless already spent or
  /// the failure is a permanent authorization rejection.
  bool tryConsume({required Duration atPosition, String? message}) {
    if (message != null && isPermanentAuthMessage(message)) return false;
    if (!_available) return false;
    _available = false;
    _attemptsUsed++;
    _anchorPosition = atPosition;
    _anchorTime = _elapsed();
    return true;
  }

  /// Tracks continuous playing, non-buffering progress after recovery and
  /// restores the one-recovery budget only once both media position and elapsed
  /// time meet the sustained threshold.
  bool observeDecodedProgress({
    required Duration position,
    required bool playing,
    required bool buffering,
  }) {
    if (_available) return false;
    if (!playing || buffering) {
      _anchorPosition = null;
      _anchorTime = null;
      return false;
    }
    final now = _elapsed();
    final anchorPos = _anchorPosition ??= position;
    final anchorAt = _anchorTime ??= now;
    if (position < anchorPos) {
      _anchorPosition = position;
      _anchorTime = now;
      return false;
    }
    if (position - anchorPos >= sustainedProgress &&
        now - anchorAt >= sustainedElapsed) {
      _available = true;
      _anchorPosition = null;
      _anchorTime = null;
      return true;
    }
    return false;
  }

  void reset() {
    _available = true;
    _anchorPosition = null;
    _anchorTime = null;
  }
}
