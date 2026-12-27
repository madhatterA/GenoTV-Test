import 'dart:async';

import 'package:core/core.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// The WARN line for a stall, or null. Pure, for the test.
String? frameStallMessage(
  Duration sinceLastFrame, {
  required bool scheduled,
  AppLifecycleState? state,
}) => scheduled && sinceLastFrame > const Duration(seconds: 2)
    ? 'no frame for ${sinceLastFrame.inMilliseconds} ms while one is scheduled (lifecycle=$state)'
    : null;

/// Action returned by [HwDecodeStallMonitor] when a high-bitrate 4K60 HEVC
/// hardware decoder hangs at `0:00` with data already buffered.
enum HwDecodeStallAction {
  none,
  fallbackToCopy,
  fallbackToSoftware,
  warnLowerResolution,
}

/// Decision emitted by [HwDecodeStallMonitor.observe]. Whenever a downgrade or
/// warning fires, [fallbackReason] is always non-null and explicit.
final class HwDecodeStallDecision {
  const HwDecodeStallDecision({
    required this.action,
    this.fallbackReason,
    this.targetHwdec,
  });

  static const none = HwDecodeStallDecision(action: HwDecodeStallAction.none);

  final HwDecodeStallAction action;
  final String? fallbackReason;
  final String? targetHwdec;
}

/// Pure, clock-injectable monitor for constrained Android hardware decoders
/// struggling at `0:00` on 4K60 HEVC (DV8.4 / HLG / 10-bit) streams even after
/// bytes are buffered (`demuxerCacheFull` / `bufferedAhead > 0`).
///
/// Lifecycle:
/// 1. First stall (`>= 4 s` at `0:00` with active hwdec + buffered bytes ready):
///    performs ONE bounded recovery switch (`mediacodec` -> `mediacodec-copy`,
///    or `mediacodec-copy` -> `no` software fallback) with an explicit
///    `fallbackReason`.
/// 2. If frames still fail to advance within `6 s` after recovery: emits
///    [HwDecodeStallAction.warnLowerResolution] so the player leaves the
///    infinite spinner state and surfaces a localized banner suggesting a
///    lower-resolution stream.
final class HwDecodeStallMonitor {
  HwDecodeStallMonitor({
    this.stallThreshold = const Duration(seconds: 4),
    this.recoveryTimeout = const Duration(seconds: 6),
  });

  final Duration stallThreshold;
  final Duration recoveryTimeout;

  DateTime? _stalledSince;
  DateTime? _recoveryStartedAt;
  bool _recoveryAttempted = false;
  bool _warned = false;
  String? _lastFallbackReason;

  bool get recoveryAttempted => _recoveryAttempted;
  bool get warned => _warned;
  String? get lastFallbackReason => _lastFallbackReason;

  static bool isHighBitrate4k60Hevc({
    int? width,
    int? height,
    double? fps,
    String? videoCodec,
  }) {
    final codec = (videoCodec ?? '').toLowerCase();
    final isHevc =
        codec.contains('hevc') ||
        codec.contains('h265') ||
        codec.contains('h.265');
    final is4k = (width ?? 0) >= 3840 || (height ?? 0) >= 2160;
    final isHighFps = (fps ?? 0) >= 50.0;
    return isHevc && is4k && isHighFps;
  }

  static bool isHardwareDecoder(String? hwdecCurrent) {
    if (hwdecCurrent == null) return false;
    final value = hwdecCurrent.trim().toLowerCase();
    return value.isNotEmpty && value != 'no' && value != 'none';
  }

  HwDecodeStallDecision observe({
    required DateTime now,
    required Duration position,
    required bool isPlaying,
    required bool dataReady,
    required String? hwdecCurrent,
    int? width,
    int? height,
    double? fps,
    String? videoCodec,
  }) {
    if (position > Duration.zero) {
      _stalledSince = null;
      _recoveryStartedAt = null;
      return HwDecodeStallDecision.none;
    }
    if (!isPlaying || !dataReady || _warned) {
      if (!isPlaying) _stalledSince = null;
      return HwDecodeStallDecision.none;
    }

    if (!_recoveryAttempted) {
      if (!isHardwareDecoder(hwdecCurrent)) {
        _stalledSince = null;
        return HwDecodeStallDecision.none;
      }
      _stalledSince ??= now;
      if (now.difference(_stalledSince!) < stallThreshold) {
        return HwDecodeStallDecision.none;
      }
      _recoveryAttempted = true;
      _recoveryStartedAt = now;
      final normalizedHwdec = hwdecCurrent!.trim().toLowerCase();
      final highLoad = isHighBitrate4k60Hevc(
        width: width,
        height: height,
        fps: fps,
        videoCodec: videoCodec,
      );
      final streamDesc = highLoad
          ? '4K60 HEVC stream'
          : '${width ?? '?'}x${height ?? '?'} ${videoCodec ?? 'video'} stream';
      if (normalizedHwdec == 'mediacodec' ||
          normalizedHwdec.startsWith('mediacodec') &&
              !normalizedHwdec.contains('copy')) {
        final reason =
            'Hardware decoder ($hwdecCurrent) stalled at 0:00 for '
            '${stallThreshold.inSeconds} s on $streamDesc; falling back to mediacodec-copy';
        _lastFallbackReason = reason;
        return HwDecodeStallDecision(
          action: HwDecodeStallAction.fallbackToCopy,
          fallbackReason: reason,
          targetHwdec: 'mediacodec-copy',
        );
      }
      final reason =
          'Hardware decoder ($hwdecCurrent) stalled at 0:00 for '
          '${stallThreshold.inSeconds} s on $streamDesc; falling back to software decode';
      _lastFallbackReason = reason;
      return HwDecodeStallDecision(
        action: HwDecodeStallAction.fallbackToSoftware,
        fallbackReason: reason,
        targetHwdec: 'no',
      );
    }

    _recoveryStartedAt ??= now;
    if (now.difference(_recoveryStartedAt!) >= recoveryTimeout) {
      _warned = true;
      final reason =
          'Decoder still stalled at 0:00 for ${recoveryTimeout.inSeconds} s after '
          'fallback (${_lastFallbackReason ?? 'hwdec fallback'}); lower-resolution stream recommended';
      _lastFallbackReason = reason;
      return HwDecodeStallDecision(
        action: HwDecodeStallAction.warnLowerResolution,
        fallbackReason: reason,
      );
    }
    return HwDecodeStallDecision.none;
  }

  void reset() {
    _stalledSince = null;
    _recoveryStartedAt = null;
    _recoveryAttempted = false;
    _warned = false;
    _lastFallbackReason = null;
  }
}

/// GENOTV_DEBUG_LOG only: lifecycle changes and frames that were scheduled but not drawn.
void logFramesAndLifecycle(AppLogger logger) {
  final log = logger.scoped('frames');
  final clock = Stopwatch()..start();
  var lastFrame = Duration.zero;
  var stalled = false;
  AppLifecycleListener(onStateChange: (s) => log.debug('lifecycle $s'));
  SchedulerBinding.instance.addPersistentFrameCallback((_) {
    final now = clock.elapsed;
    if (stalled) {
      log.debug('frames resumed after ${(now - lastFrame).inMilliseconds} ms');
    }
    stalled = false;
    lastFrame = now;
  });
  Timer.periodic(const Duration(seconds: 1), (_) {
    if (stalled) return;
    final message = frameStallMessage(
      clock.elapsed - lastFrame,
      scheduled: SchedulerBinding.instance.hasScheduledFrame,
      state: SchedulerBinding.instance.lifecycleState,
    );
    if (message != null) {
      stalled = true;
      log.warn(message);
    }
  });
}
