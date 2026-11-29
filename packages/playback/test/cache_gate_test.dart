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
    expect(step(g, 0.4), CacheGateAction.pause);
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
}
