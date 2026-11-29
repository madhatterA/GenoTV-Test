import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;

import 'support/engine_video_probe.dart';

// Part 02 p01 probe on the desktop engine. Writes PROBE_OUT.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('probe removed video features against the real engine', () async {
    final path = Platform.environment['PLAYBACK_LIBMPV'];
    if (path == null || !File(path).existsSync()) {
      throw StateError('PLAYBACK_LIBMPV must name the repo-built mpv library');
    }
    mk.MediaKit.ensureInitialized(libmpv: path);
    final lines = await probeVideoEngine();
    File(
      Platform.environment['PROBE_OUT'] ??
          '${Directory.systemTemp.path}/engine_video_probe_probe.txt',
    ).writeAsStringSync('${lines.join('\n')}\n');
    expect(lines.any((l) => l.startsWith('mpv-version')), isTrue);
    // The engine carries yadif/bwdif (Part 02 engine rebuild 2026-10-29).
    expect(lines, contains('set vf=bwdif => Set property: vf="bwdif" -> 1'));
    expect(lines, contains('set vf=yadif => Set property: vf="yadif" -> 1'));
  });
}
