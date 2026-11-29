import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;

import 'support/engine_platform_probe.dart';

// Part 02 p05 probe on the desktop engine. Writes PROBE_OUT.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('platform pickers and decode-size cap on the real engine', () async {
    final path = Platform.environment['PLAYBACK_LIBMPV'];
    if (path == null || !File(path).existsSync()) {
      throw StateError('PLAYBACK_LIBMPV must name the repo-built mpv library');
    }
    mk.MediaKit.ensureInitialized(libmpv: path);
    final clip = File(
      '${Directory.current.path}/../test_media/android-core/long.mp4',
    );
    final lines = await probePlatform(clip.uri);
    File(
      Platform.environment['PROBE_OUT'] ??
          '${Directory.systemTemp.path}/engine_platform_probe_probe.txt',
    ).writeAsStringSync('${lines.join('\n')}\n');
    expect(lines.first, startsWith('mpv-version'));
    // The engine carries the scale filter (Part 02 engine rebuild 2026-10-29).
    expect(lines, contains('output width with vf scale=160 = 160'));
  });
}
