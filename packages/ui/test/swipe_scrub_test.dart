import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:ui/src/player/swipe_scrub.dart';

void main() {
  SwipeScrub make() => SwipeScrub(
    currentPosition: () => const Duration(minutes: 10),
    duration: () => const Duration(minutes: 20),
  );

  test('swipe right previews forward, release commits', () {
    final s = make();
    expect(s.add(const SiriTouch('started', 0, 0)), isNull);
    expect(s.add(const SiriTouch('move', 0.02, 0)), isNull); // dead zone
    expect(s.add(const SiriTouch('move', 0.25, 0)), SwipeScrubEvent.update);
    expect(s.preview, const Duration(minutes: 11));
    expect(s.add(const SiriTouch('ended', 0.25, 0)), SwipeScrubEvent.commit);
    expect(s.preview, const Duration(minutes: 11));
  });

  test('swipe left previews back and cancel drops the preview', () {
    final s = make();
    s.add(const SiriTouch('started', 0, 0));
    s.add(const SiriTouch('move', -1, 0));
    expect(s.preview, const Duration(minutes: 6));
    expect(s.add(const SiriTouch('cancelled', -1, 0)), SwipeScrubEvent.cancel);
    expect(s.preview, isNull);
  });

  test('a tap with no movement scrubs nothing', () {
    final s = make();
    s.add(const SiriTouch('started', 0, 0));
    expect(s.add(const SiriTouch('ended', 0, 0)), isNull);
  });
}
