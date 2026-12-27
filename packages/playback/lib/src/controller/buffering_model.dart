import 'dart:async';
import 'dart:convert';

import 'package:contracts/contracts.dart';

/// Debounces noisy native buffering flags. A short assertion is required to
/// enter buffering; clearing it is slower so one cache update cannot flash the
/// spinner while playback is otherwise healthy.
final class BufferingDebouncer {
  BufferingDebouncer({
    required this.onChanged,
    this.enterDelay = const Duration(milliseconds: 200),
    this.exitDelay = const Duration(seconds: 2),
  });

  final void Function(bool buffering) onChanged;
  final Duration enterDelay;
  final Duration exitDelay;
  Timer? _timer;
  bool _value = false;
  bool _candidate = false;

  bool get value => _value;

  void update({required bool engineBuffering, required bool isPlaying}) {
    final desired = isPlaying && engineBuffering;
    if (desired == _value) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    if (desired == _candidate && _timer != null) return;
    _candidate = desired;
    _timer?.cancel();
    final delay = desired ? enterDelay : exitDelay;
    if (delay == Duration.zero) {
      _commit(desired);
      return;
    }
    _timer = Timer(delay, () => _commit(desired));
  }

  void _commit(bool value) {
    _timer = null;
    _value = value;
    onChanged(value);
  }

  void dispose() => _timer?.cancel();
}

/// Buffer state is derived from the engine's decoded cache only. The
/// downloader's byte availability lives on a separate source status in Part
/// 03 and is a different number; this file never sees it.
PlaybackState applyEngineBuffer(
  PlaybackState state, {
  required bool engineBuffering,
  required Duration buffer,
}) => applyBuffered(applyBuffering(state, engineBuffering), buffer);

PlaybackState applyBuffering(PlaybackState state, bool buffering) =>
    state.copyWith(isBuffering: state.isPlaying && buffering);

PlaybackState applyBuffered(
  PlaybackState state,
  Duration buffer, {
  Duration? demuxerCacheDuration,
}) {
  final ahead = effectiveAhead(
    position: state.position,
    engineBuffer: buffer,
    demuxerCacheDuration: demuxerCacheDuration,
  );
  final remaining = state.duration - state.position;
  final maximum = remaining.isNegative ? Duration.zero : remaining;
  final safe = ahead.isNegative ? Duration.zero : ahead;
  return state.copyWith(bufferedAhead: safe > maximum ? maximum : safe);
}

/// True when an mpv stringified flag property (`seeking`, etc.) is enabled.
bool mpvFlagTrue(String raw) {
  final value = raw.trim().toLowerCase();
  return value == 'yes' || value == 'true' || value == '1';
}

/// Parses mpv `demuxer-cache-duration` (seconds) into a [Duration], or null
/// when mpv has no value (empty/unavailable/negative).
Duration? demuxerCacheDurationFromMpv(String raw) {
  final seconds = double.tryParse(raw.trim());
  if (seconds == null || !seconds.isFinite || seconds < 0) return null;
  return Duration(microseconds: (seconds * Duration.microsecondsPerSecond).round());
}

/// Parses `cache-duration` (seconds) from mpv's `demuxer-cache-state` JSON.
Duration? demuxerCacheDurationFromState(String state) {
  if (state.isEmpty) return null;
  final Object? decoded;
  try {
    decoded = jsonDecode(state);
  } on FormatException {
    return null;
  }
  if (decoded is! Map) return null;
  final seconds = (decoded['cache-duration'] as num?)?.toDouble();
  if (seconds == null || !seconds.isFinite || seconds < 0) return null;
  return Duration(microseconds: (seconds * Duration.microsecondsPerSecond).round());
}

/// Forward buffered duration ahead of [position], combining media_kit's
/// absolute `buffer` (`demuxer-cache-time`) with mpv's `demuxer-cache-duration`
/// when available so post-seek cache progress is visible even before
/// `demuxer-cache-time` catches up.
Duration effectiveAhead({
  required Duration position,
  required Duration engineBuffer,
  Duration? demuxerCacheDuration,
}) {
  // media_kit's buffer is the absolute demuxer-cache position, not the
  // duration ahead of the play head.
  final bufferAhead = engineBuffer - position;
  if (demuxerCacheDuration == null) return bufferAhead;
  final nonNegativeBuffer =
      bufferAhead.isNegative ? Duration.zero : bufferAhead;
  return demuxerCacheDuration > nonNegativeBuffer
      ? demuxerCacheDuration
      : nonNegativeBuffer;
}

/// mpv `cache-buffering-state` (0-100, percent of the cache needed before
/// playback resumes) as 0..1; null when mpv gives no number.
double? bufferingProgressFromMpv(String raw) {
  final percent = double.tryParse(raw);
  return percent == null ? null : (percent / 100).clamp(0.0, 1.0);
}

/// What the cache gate asks the player to do.
enum CacheGateAction { none, pause, resume }

/// Pause/resume hysteresis for network-fed playback. Playback runs through ALL buffered data and pauses
/// only when it reaches the end of it (less than [pauseBelow] ahead); it resumes once [resumeAt] of
/// footage is buffered again (or the file's end is reached). Between the two it neither pauses nor resumes.
/// True when mpv's `demuxer-cache-state` says the cached range reaches the
/// end of the file (the demuxer hit EOF), whatever duration the container
/// header claims.
bool demuxerReachedEof(String state) =>
    RegExp(r'"eof(-cached)?"\s*:\s*true').hasMatch(state);

/// True when mpv's `demuxer-cache-state` indicates the forward demuxer buffer
/// is already full (either `fw-bytes` reached 85% of [maxForwardBytes], or the
/// cache reader went idle without underrun while positive footage is buffered).
/// Releases the cache gate on high-bitrate streams whose entire `demuxer-max-bytes`
/// holds less than `resumeAt` of duration (e.g. 6.4 MiB = 981 ms at 4K60).
bool demuxerCacheFull(
  String state,
  int maxForwardBytes, {
  Duration? ahead,
}) {
  if (state.isEmpty) return false;
  final Object? decoded;
  try {
    decoded = jsonDecode(state);
  } on FormatException {
    return false;
  }
  if (decoded is! Map) return false;
  final fwBytes = (decoded['fw-bytes'] as num?)?.toInt();
  if (maxForwardBytes > 0 &&
      fwBytes != null &&
      fwBytes >= (maxForwardBytes * 0.85).floor()) {
    return true;
  }
  final idle = decoded['idle'] == true;
  final underrun = decoded['underrun'] == true;
  if (idle && !underrun) {
    if (ahead != null) return ahead > Duration.zero;
    final cacheDuration = (decoded['cache-duration'] as num?)?.toDouble();
    if (cacheDuration != null) return cacheDuration > 0;
    if (fwBytes != null) return fwBytes > 0;
  }
  return false;
}

class CacheGate {
  CacheGate({
    Duration pauseBelow = const Duration(milliseconds: 250),
    this.resumeAt = const Duration(seconds: 30),
  }) : pauseBelow = _clampPauseBelow(pauseBelow, resumeAt);

  static Duration _clampPauseBelow(Duration pauseBelow, Duration resumeAt) {
    if (resumeAt <= Duration.zero) return Duration.zero;
    final nonNegative = pauseBelow < Duration.zero ? Duration.zero : pauseBelow;
    final maxPause = resumeAt ~/ 3;
    if (nonNegative > maxPause) return maxPause;
    if (nonNegative >= resumeAt) {
      return Duration(microseconds: resumeAt.inMicroseconds - 1);
    }
    return nonNegative;
  }

  final Duration pauseBelow;
  final Duration resumeAt;
  bool _holding = false;

  /// True while playback is paused for the cache.
  bool get holding => _holding;

  /// 0..1: how much of [resumeAt] is buffered.
  double progress(Duration ahead) {
    if (resumeAt <= Duration.zero) return 1;
    final value = ahead.inMicroseconds / resumeAt.inMicroseconds;
    return value < 0 ? 0 : (value > 1 ? 1 : value);
  }

  CacheGateAction update({
    required Duration ahead,
    required bool atEnd,
    required bool wantsPlay,
    bool cacheFull = false,
    bool seeking = false,
  }) {
    if (_holding) {
      if (!wantsPlay) {
        _holding = false;
        return CacheGateAction.none;
      }
      if (seeking) {
        _holding = false;
        return CacheGateAction.resume;
      }
      if (atEnd || cacheFull || ahead >= resumeAt) {
        _holding = false;
        return CacheGateAction.resume;
      }
      return CacheGateAction.none;
    }
    if (seeking) return CacheGateAction.none;
    if (wantsPlay && !atEnd && !cacheFull && ahead < pauseBelow) {
      _holding = true;
      return CacheGateAction.pause;
    }
    return CacheGateAction.none;
  }

  /// The viewer paused or the media changed: stop holding without resuming.
  void release() => _holding = false;
}
