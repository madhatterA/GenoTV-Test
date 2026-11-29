import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  // mpv rejects demuxer-cache-dir at runtime (-3) and the controller treats a rejected option as fatal, which
  // broke every iOS video. The controller must never set it.
  test('the controller never sets demuxer-cache-dir', () {
    final source = File('lib/src/controller/media_kit_playback_controller.dart').readAsStringSync();
    expect(source, isNot(contains('demuxer-cache-dir')));
  });
}
