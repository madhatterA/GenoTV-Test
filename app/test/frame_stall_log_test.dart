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
}
