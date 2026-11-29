import 'package:flutter_test/flutter_test.dart';
import 'package:playback/src/controller/open_read_error_gate.dart';

void main() {
  const readError = 'tcp: ffurl_read returned 0xdfb9b0bb';

  test('a tcp read error while opening is held; a loaded file drops it', () {
    final gate = OpenReadErrorGate()..begin();
    expect(gate.hold(readError), isTrue);
    expect(gate.end(loaded: true), isNull);
  });

  test('a tcp read error while opening fails the open when nothing loaded', () {
    final gate = OpenReadErrorGate()..begin();
    gate.hold(readError);
    expect(gate.end(loaded: false), readError);
  });

  test('other errors are never held', () {
    final gate = OpenReadErrorGate()..begin();
    expect(gate.hold('Failed to open https://example.org/a.mp4.'), isFalse);
    expect(gate.hold('Could not open codec.'), isFalse);
  });

  test('outside an open, tcp errors are not held', () {
    final gate = OpenReadErrorGate();
    expect(gate.hold(readError), isFalse);
    gate
      ..begin()
      ..end(loaded: true);
    expect(gate.hold(readError), isFalse);
  });

  test('a new open forgets an old held error', () {
    final gate = OpenReadErrorGate()..begin();
    gate.hold(readError);
    gate.begin();
    expect(gate.end(loaded: false), isNull);
  });

  group('PlaybackReadErrorWatch (grace shortened to 100 ms)', () {
    const grace = Duration(milliseconds: 100);
    Future<void> wait(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

    test('playback that keeps moving after the error does not fail', () async {
      var pos = const Duration(seconds: 25);
      String? failed;
      PlaybackReadErrorWatch(grace: grace).hold(readError,
          position: () => pos, playing: () => true, fail: (m) => failed = m);
      pos += const Duration(seconds: 15);
      await wait(200);
      expect(failed, isNull);
    });

    test('playback that does not move fails with the error', () async {
      String? failed;
      PlaybackReadErrorWatch(grace: grace).hold(readError,
          position: () => const Duration(seconds: 25), playing: () => true, fail: (m) => failed = m);
      expect(failed, isNull);
      await wait(200);
      expect(failed, readError);
    });

    test('a paused player does not fail; cancel stops the watch', () async {
      var failed = 0;
      final watch = PlaybackReadErrorWatch(grace: grace);
      watch.hold(readError, position: () => Duration.zero, playing: () => false, fail: (_) => failed++);
      await wait(200);
      watch.hold(readError, position: () => Duration.zero, playing: () => true, fail: (_) => failed++);
      watch.cancel();
      await wait(200);
      expect(failed, 0);
    });
  });
}
