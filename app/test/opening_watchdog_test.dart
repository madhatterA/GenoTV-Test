import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/opening_watchdog.dart';

void main() {
  final t0 = DateTime(2026, 1, 1);

  test('stalls only after 30 s without any change', () {
    final w = OpeningWatchdog()..observe('a', t0);
    expect(w.stalled(t0.add(const Duration(seconds: 29))), isFalse);
    expect(w.stalled(t0.add(const Duration(seconds: 30))), isTrue);
  });

  test('any change in the signature restarts the 30 s', () {
    final w = OpeningWatchdog()..observe('a', t0);
    w.observe('b', t0.add(const Duration(seconds: 20)));
    expect(w.stalled(t0.add(const Duration(seconds: 49))), isFalse);
    expect(w.stalled(t0.add(const Duration(seconds: 50))), isTrue);
  });

  test('same signature does not restart; reset clears', () {
    final w = OpeningWatchdog()..observe('a', t0);
    w.observe('a', t0.add(const Duration(seconds: 25)));
    expect(w.stalled(t0.add(const Duration(seconds: 31))), isTrue);
    w.reset();
    expect(w.stalled(t0.add(const Duration(minutes: 5))), isFalse);
  });
}
