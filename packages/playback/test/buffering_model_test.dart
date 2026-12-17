import 'package:flutter_test/flutter_test.dart';
import 'package:playback/src/controller/buffering_model.dart';

void main() {
  group('CacheGate hysteresis', () {
    test('defaults pauseBelow to 250ms and clamps strictly below resumeAt', () {
      final defaultGate = CacheGate();
      expect(defaultGate.pauseBelow, const Duration(milliseconds: 250));

      // P10-eac3 regression: resumeAt == 1s with pauseBelow == 1s must clamp
      // pauseBelow <= resumeAt ~/ 3 so a 1ms dip never thrashes pause/resume.
      final clamped = CacheGate(
        pauseBelow: const Duration(seconds: 1),
        resumeAt: const Duration(seconds: 1),
      );
      expect(clamped.pauseBelow, lessThan(clamped.resumeAt));
      expect(
        clamped.pauseBelow,
        lessThanOrEqualTo(clamped.resumeAt ~/ 3),
      );

      // A 1ms dip below 1000ms does NOT trigger pause.
      expect(
        clamped.update(
          ahead: const Duration(milliseconds: 999),
          atEnd: false,
          wantsPlay: true,
        ),
        CacheGateAction.none,
      );
      expect(clamped.holding, isFalse);

      // Even 400ms ahead stays playing without thrashing.
      expect(
        clamped.update(
          ahead: const Duration(milliseconds: 400),
          atEnd: false,
          wantsPlay: true,
        ),
        CacheGateAction.none,
      );
      expect(clamped.holding, isFalse);

      // Dropping below pauseBelow pauses, and stays paused until resumeAt.
      expect(
        clamped.update(
          ahead: const Duration(milliseconds: 200),
          atEnd: false,
          wantsPlay: true,
        ),
        CacheGateAction.pause,
      );
      expect(clamped.holding, isTrue);
      expect(
        clamped.update(
          ahead: const Duration(milliseconds: 999),
          atEnd: false,
          wantsPlay: true,
        ),
        CacheGateAction.none,
      );
      expect(
        clamped.update(
          ahead: const Duration(seconds: 1),
          atEnd: false,
          wantsPlay: true,
        ),
        CacheGateAction.resume,
      );
      expect(clamped.holding, isFalse);
    });

    test('clamps pauseBelow for short resumeAt windows', () {
      final short = CacheGate(
        pauseBelow: const Duration(milliseconds: 250),
        resumeAt: const Duration(milliseconds: 300),
      );
      expect(short.pauseBelow, const Duration(milliseconds: 100));
    });
  });

  group('demuxerCacheFull and P32 4K60 release', () {
    test('detects full forward cache at >= 85% of demuxer-max-bytes', () {
      const maxForward = 6710886; // ~6.4 MiB
      expect(
        demuxerCacheFull(
          '{"fw-bytes": 5704253, "idle": false, "underrun": false}',
          maxForward,
        ),
        isTrue,
      );
      expect(
        demuxerCacheFull(
          '{"fw-bytes": 4000000, "idle": false, "underrun": false}',
          maxForward,
        ),
        isFalse,
      );
    });

    test('detects cache reader idle without underrun while ahead > 0', () {
      expect(
        demuxerCacheFull(
          '{"fw-bytes": 2000000, "idle": true, "underrun": false, "cache-duration": 0.981}',
          16 * 1024 * 1024,
          ahead: const Duration(milliseconds: 981),
        ),
        isTrue,
      );
      expect(
        demuxerCacheFull(
          '{"fw-bytes": 0, "idle": true, "underrun": false, "cache-duration": 0}',
          16 * 1024 * 1024,
          ahead: Duration.zero,
        ),
        isFalse,
      );
      expect(
        demuxerCacheFull(
          '{"fw-bytes": 2000000, "idle": true, "underrun": true}',
          16 * 1024 * 1024,
          ahead: const Duration(milliseconds: 500),
        ),
        isFalse,
      );
      expect(demuxerCacheFull('', 6710886), isFalse);
      expect(demuxerCacheFull('not-json', 6710886), isFalse);
    });

    test('CacheGate releases when cacheFull is true even if ahead < resumeAt', () {
      final gate = CacheGate(
        pauseBelow: const Duration(milliseconds: 250),
        resumeAt: const Duration(seconds: 1),
      );
      // Enter hold when starved.
      expect(
        gate.update(
          ahead: const Duration(milliseconds: 100),
          atEnd: false,
          wantsPlay: true,
        ),
        CacheGateAction.pause,
      );
      expect(gate.holding, isTrue);

      // 4K60 stream fills 6.4 MiB demuxer-max-bytes = 981ms (< 1.0s resumeAt).
      final full = demuxerCacheFull(
        '{"fw-bytes": 6710886, "idle": true, "underrun": false, "cache-duration": 0.981}',
        6710886,
        ahead: const Duration(milliseconds: 981),
      );
      expect(full, isTrue);
      expect(
        gate.update(
          ahead: const Duration(milliseconds: 981),
          atEnd: false,
          wantsPlay: true,
          cacheFull: full,
        ),
        CacheGateAction.resume,
      );
      expect(gate.holding, isFalse);

      // While cacheFull remains true, gate does not re-pause.
      expect(
        gate.update(
          ahead: const Duration(milliseconds: 200),
          atEnd: false,
          wantsPlay: true,
          cacheFull: true,
        ),
        CacheGateAction.none,
      );
      expect(gate.holding, isFalse);
    });
  });
}
