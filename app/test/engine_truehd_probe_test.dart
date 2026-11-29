import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;

import 'support/engine_truehd_probe.dart';

// Part 02 p02 probe on the desktop engine. Writes PROBE_OUT.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('TrueHD decode against the real engine', () async {
    final path = Platform.environment['PLAYBACK_LIBMPV'];
    if (path == null || !File(path).existsSync()) {
      throw StateError('PLAYBACK_LIBMPV must name the repo-built mpv library');
    }
    mk.MediaKit.ensureInitialized(libmpv: path);
    final dir = await Directory.systemTemp.createTemp('truehd-');
    addTearDown(() => dir.delete(recursive: true));
    final clip = File('${dir.path}/t.mkv');
    final gen = await Process.run('ffmpeg', [
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=440:duration=3:sample_rate=48000',
      '-ac',
      '6',
      '-c:a',
      'truehd',
      '-strict',
      '-2',
      '-y',
      clip.path,
    ]);
    expect(gen.exitCode, 0, reason: gen.stderr.toString());
    final lines = await probeTruehd(clip: clip.uri);
    File(
      Platform.environment['PROBE_OUT'] ??
          '${Directory.systemTemp.path}/engine_truehd_probe_probe.txt',
    ).writeAsStringSync('${lines.join('\n')}\n');
    expect(lines.first, startsWith('mpv-version'));
    // The engine decodes TrueHD/MLP (Part 02 engine rebuild 2026-10-29).
    expect(lines, contains('decoder-list has truehd = true'));
    expect(lines, contains('decoder-list has mlp = true'));
    expect(lines, contains('audio-out-params/samplerate = 48000'));
  });
}
