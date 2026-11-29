import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;

// Part 02 p01: does the shipped libmpv deinterlace, and does it change what
// the decoder chain outputs? A 50 fps interlaced clip is played with the
// filter in send_field mode: a working filter doubles the frame rate that
// reaches the video output (estimated-vf-fps ~100 vs container-fps 50).
Future<String> _run(File clip, Map<String, String> options) async {
  final player = mk.Player(
    configuration: const mk.PlayerConfiguration(
      vo: 'null',
      logLevel: mk.MPVLogLevel.v,
    ),
  );
  final logs = <String>[];
  final sub = player.stream.log.listen((l) {
    final t = l.text.trim();
    if (Platform.environment['ALL_LOGS'] != null) logs.add('${l.prefix}: $t');
    if (t.contains('Set property: vf') ||
        t.contains('Set property: deinterlace') ||
        t.contains('not found') ||
        t.contains('lavfi') ||
        t.contains('Cannot') ||
        t.contains('rror') ||
        t.contains('Creating filter') ||
        t.contains('Opening filter') ||
        (l.prefix == 'vf' && t.contains('yadif') || t.contains('bwdif'))) {
      logs.add('${l.prefix}: $t');
    }
  });
  final native = player.platform as mk.NativePlayer;
  await native.waitForPlayerInitialization;
  for (final e in {
    'hwdec': 'no',
    'audio': 'no',
    'vid': 'auto',
    ...options,
  }.entries) {
    await native.setProperty(e.key, e.value);
  }
  await player.open(mk.Media(clip.uri.toString()));
  var fps = '';
  for (var i = 0; i < 12; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 250));
    fps = await native.getProperty('estimated-vf-fps');
    if (fps.isNotEmpty && i > 5) break;
  }
  final container = await native.getProperty('container-fps');
  final pos = await native.getProperty('time-pos');
  final fmt = await native.getProperty('video-params/pixelformat');
  final vfList = await native.getProperty('vf');
  await sub.cancel();
  await player.dispose();
  return 'container-fps=$container estimated-vf-fps=$fps time-pos=$pos fmt=$fmt vf=$vfList | ${logs.where((l) => !l.contains('osc')).take(int.tryParse(Platform.environment['ALL_LOGS'] ?? '') ?? 8).join(' // ')}';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('deinterlace filter reaches the output of an interlaced clip', () async {
    mk.MediaKit.ensureInitialized(
      libmpv: Platform.environment['PLAYBACK_LIBMPV'],
    );
    final dir = await Directory.systemTemp.createTemp('deint-');
    addTearDown(() => dir.delete(recursive: true));
    final clip = File('${dir.path}/i.mpg');
    final gen = await Process.run('ffmpeg', [
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=320x240:rate=50',
      '-t',
      '4',
      '-vf',
      'interlace=scan=tff',
      '-flags',
      '+ilme+ildct',
      '-c:v',
      'mpeg2video',
      '-y',
      clip.path,
    ]);
    expect(gen.exitCode, 0, reason: gen.stderr.toString());
    final lines = <String>[];
    for (final (name, opts) in <(String, Map<String, String>)>[
      ('off', {'deinterlace': 'no'}),
      ('deinterlace=yes', {'deinterlace': 'yes'}),
      ('vf=bwdif:send_field', {'vf': 'bwdif=mode=send_field'}),
      ('vf=yadif:send_field', {'vf': 'yadif=mode=send_field'}),
      ('vf=lavfi bwdif send_field', {'vf': 'lavfi=[bwdif=mode=send_field]'}),
      ('vf=lavfi yadif send_field', {'vf': 'lavfi=[yadif=mode=send_field]'}),
      ('vf=bogusfilter', {'vf': 'bogusfilter'}),
    ]) {
      lines.add('$name => ${await _run(clip, opts)}');
    }
    File(Platform.environment['PROBE_OUT'] ?? '${dir.path}/out.txt')
        .writeAsStringSync('${lines.join('\n')}\n');
    // The filter reaches the output: send_field doubles the frame rate.
    expect(lines[0], contains('estimated-vf-fps=25'));
    expect(lines[2], contains('estimated-vf-fps=50'));
    expect(lines[3], contains('estimated-vf-fps=50'));
  }, timeout: const Timeout(Duration(minutes: 3)));
}
