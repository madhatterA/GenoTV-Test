import 'package:flutter_test/flutter_test.dart';
import 'package:playback/src/controller/buffering_model.dart';

Duration _s(num s) => Duration(milliseconds: (s * 1000).round());

void main() {
  CacheGateAction step(
    CacheGate g,
    num ahead, {
    bool atEnd = false,
    bool wantsPlay = true,
  }) => g.update(ahead: _s(ahead), atEnd: atEnd, wantsPlay: wantsPlay);

  test('plays through all buffered data: no pause while anything is ahead', () {
    final g = CacheGate();
    for (final ahead in [29, 20, 10, 5, 2, 1.0]) {
      expect(step(g, ahead), CacheGateAction.none, reason: '$ahead s ahead');
    }
    expect(g.holding, isFalse);
  });

  test('pauses only when the buffered data runs out', () {
    final g = CacheGate();
    expect(step(g, 0.2), CacheGateAction.pause);
    expect(g.holding, isTrue);
  });

  test('stays paused until the full 30 s are buffered, then resumes once', () {
    final g = CacheGate()..update(ahead: _s(0), atEnd: false, wantsPlay: true);
    for (final ahead in [0.5, 5, 15, 29.9]) {
      expect(step(g, ahead), CacheGateAction.none);
      expect(g.holding, isTrue);
    }
    expect(step(g, 30), CacheGateAction.resume);
    expect(g.holding, isFalse);
    // and drops below 30 afterwards without pausing again
    expect(step(g, 12), CacheGateAction.none);
  });

  test('the end of the file ends the wait and never starts one', () {
    final g = CacheGate();
    expect(step(g, 0, atEnd: true), CacheGateAction.none);
    final h = CacheGate()..update(ahead: _s(0), atEnd: false, wantsPlay: true);
    expect(step(h, 3, atEnd: true), CacheGateAction.resume);
  });

  test('a viewer pause releases the hold; a paused viewer is never gated', () {
    final g = CacheGate()..update(ahead: _s(0), atEnd: false, wantsPlay: true);
    expect(step(g, 2, wantsPlay: false), CacheGateAction.none);
    expect(g.holding, isFalse);
    expect(step(CacheGate(), 0, wantsPlay: false), CacheGateAction.none);
  });

  test('progress is the share of the resume amount buffered', () {
    final g = CacheGate();
    expect(g.progress(_s(15)), 0.5);
    expect(g.progress(_s(45)), 1);
    expect(g.progress(_s(-3)), 0);
  });

  group('G12-web: CacheGate during hr-seek and demuxer-cache-duration', () {
    test('never pauses while mpv seeking == true even when ahead is zero', () {
      final g = CacheGate(
        pauseBelow: const Duration(milliseconds: 250),
        resumeAt: const Duration(seconds: 1),
      );
      expect(
        g.update(
          ahead: Duration.zero,
          atEnd: false,
          wantsPlay: true,
          seeking: true,
        ),
        CacheGateAction.none,
      );
      expect(g.holding, isFalse);

      // Once hr-seek completes with sufficient ahead, gate stays unpaused.
      expect(
        g.update(
          ahead: const Duration(milliseconds: 500),
          atEnd: false,
          wantsPlay: true,
          seeking: false,
        ),
        CacheGateAction.none,
      );
      expect(g.holding, isFalse);

      // Once hr-seek completes with genuine starvation, gate pauses normally.
      expect(
        g.update(
          ahead: const Duration(milliseconds: 100),
          atEnd: false,
          wantsPlay: true,
          seeking: false,
        ),
        CacheGateAction.pause,
      );
      expect(g.holding, isTrue);

      // An internal mpv seek while held releases the hold so hr-seek cannot deadlock.
      expect(
        g.update(
          ahead: Duration.zero,
          atEnd: false,
          wantsPlay: true,
          seeking: true,
        ),
        CacheGateAction.resume,
      );
      expect(g.holding, isFalse);
    });

    test('effectiveAhead incorporates demuxer-cache-duration after seek', () {
      // Right after seek, engineBuffer was reset to target (20s), while mpv
      // reports 1.5s of demuxer-cache-duration.
      expect(
        effectiveAhead(
          position: const Duration(seconds: 20),
          engineBuffer: const Duration(seconds: 20),
          demuxerCacheDuration: const Duration(milliseconds: 1500),
        ),
        const Duration(milliseconds: 1500),
      );
      // Without demuxer-cache-duration, falls back to engineBuffer - position.
      expect(
        effectiveAhead(
          position: const Duration(seconds: 20),
          engineBuffer: const Duration(seconds: 23),
        ),
        const Duration(seconds: 3),
      );
      expect(mpvFlagTrue('yes'), isTrue);
      expect(mpvFlagTrue('true'), isTrue);
      expect(mpvFlagTrue('no'), isFalse);
      expect(demuxerCacheDurationFromMpv('1.25'), const Duration(milliseconds: 1250));
      expect(demuxerCacheDurationFromMpv(''), isNull);
      expect(
        demuxerCacheDurationFromState('{"cache-duration": 2.5, "idle": false}'),
        const Duration(milliseconds: 2500),
      );
    });
  });
}
