import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/frame_stall_log.dart';

void main() {
  test('only a scheduled frame that is more than 2 s late is a stall', () {
    expect(
      frameStallMessage(const Duration(seconds: 3), scheduled: true),
      contains('3000 ms'),
    );
    expect(frameStallMessage(const Duration(seconds: 1), scheduled: true), isNull);
    expect(frameStallMessage(const Duration(seconds: 10), scheduled: false), isNull);
    expect(
      frameStallMessage(
        const Duration(seconds: 3),
        scheduled: true,
        state: AppLifecycleState.hidden,
      ),
      contains('AppLifecycleState.hidden'),
    );
  });

  group('S23: HwDecodeStallMonitor 4K60 HEVC stall recovery', () {
    final t0 = DateTime(2026, 12, 18, 10, 0, 0);

    test('triggers single mediacodec-copy fallback at 4 s and warns after 6 s sustained stall', () {
      final monitor = HwDecodeStallMonitor();
      expect(
        monitor.observe(
          now: t0,
          position: Duration.zero,
          isPlaying: true,
          dataReady: true,
          hwdecCurrent: 'mediacodec',
          width: 3840,
          height: 2160,
          fps: 59.98,
          videoCodec: 'hevc',
        ).action,
        HwDecodeStallAction.none,
      );
      expect(
        monitor.observe(
          now: t0.add(const Duration(seconds: 3)),
          position: Duration.zero,
          isPlaying: true,
          dataReady: true,
          hwdecCurrent: 'mediacodec',
          width: 3840,
          height: 2160,
          fps: 59.98,
          videoCodec: 'hevc',
        ).action,
        HwDecodeStallAction.none,
      );
      final first = monitor.observe(
        now: t0.add(const Duration(seconds: 4)),
        position: Duration.zero,
        isPlaying: true,
        dataReady: true,
        hwdecCurrent: 'mediacodec',
        width: 3840,
        height: 2160,
        fps: 59.98,
        videoCodec: 'hevc',
      );
      expect(first.action, HwDecodeStallAction.fallbackToCopy);
      expect(first.targetHwdec, 'mediacodec-copy');
      expect(first.fallbackReason, isNotNull);
      expect(first.fallbackReason, contains('4K60 HEVC'));

      // 5 s after recovery: still waiting.
      expect(
        monitor.observe(
          now: t0.add(const Duration(seconds: 9)),
          position: Duration.zero,
          isPlaying: true,
          dataReady: true,
          hwdecCurrent: 'mediacodec-copy',
        ).action,
        HwDecodeStallAction.none,
      );

      // 6 s after recovery: sustained stall warning.
      final second = monitor.observe(
        now: t0.add(const Duration(seconds: 10)),
        position: Duration.zero,
        isPlaying: true,
        dataReady: true,
        hwdecCurrent: 'mediacodec-copy',
      );
      expect(second.action, HwDecodeStallAction.warnLowerResolution);
      expect(second.fallbackReason, isNotNull);

      // No repeat warning once warned.
      expect(
        monitor.observe(
          now: t0.add(const Duration(seconds: 20)),
          position: Duration.zero,
          isPlaying: true,
          dataReady: true,
          hwdecCurrent: 'mediacodec-copy',
        ).action,
        HwDecodeStallAction.none,
      );
    });

    test('advancing playback position clears stall state without warning', () {
      final monitor = HwDecodeStallMonitor();
      monitor.observe(
        now: t0,
        position: Duration.zero,
        isPlaying: true,
        dataReady: true,
        hwdecCurrent: 'mediacodec',
      );
      expect(
        monitor.observe(
          now: t0.add(const Duration(seconds: 4)),
          position: Duration.zero,
          isPlaying: true,
          dataReady: true,
          hwdecCurrent: 'mediacodec',
        ).action,
        HwDecodeStallAction.fallbackToCopy,
      );
      expect(
        monitor.observe(
          now: t0.add(const Duration(seconds: 6)),
          position: const Duration(milliseconds: 500),
          isPlaying: true,
          dataReady: true,
          hwdecCurrent: 'mediacodec-copy',
        ).action,
        HwDecodeStallAction.none,
      );
      expect(monitor.warned, isFalse);
    });
  });
}
