import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;

import 'support/engine_stats_probe.dart';

// Part 02 p03 probe on the desktop engine. Writes PROBE_OUT.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('stats properties carry real values on a test stream', () async {
    final path = Platform.environment['PLAYBACK_LIBMPV'];
    if (path == null || !File(path).existsSync()) {
      throw StateError('PLAYBACK_LIBMPV must name the repo-built mpv library');
    }
    mk.MediaKit.ensureInitialized(libmpv: path);
    final clip = File(
      '${Directory.current.path}/../test_media/android-core/long.mp4',
    );
    expect(clip.existsSync(), isTrue);
    final lines = await probeStats(clip.uri, ['no', 'videotoolbox-copy']);
    File(
      Platform.environment['PROBE_OUT'] ??
          '${Directory.systemTemp.path}/engine_stats_probe_probe.txt',
    ).writeAsStringSync('${lines.join('\n')}\n');
    expect(lines, hasLength(2));
    for (final line in lines) {
      // video-bitrate carries a real value on a file that declares one.
      expect(line, matches(RegExp(r'video-bitrate=\d+')));
      // Restore trigger: when the engine reports a hardware pixel format this
      // fails and the overlay row can come back (ENGINE_UNSUPPORTED.md).
      expect(line, contains('video-params/hw-pixelformat= '));
    }
  });
}
