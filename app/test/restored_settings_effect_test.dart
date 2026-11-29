import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;
// ignore: implementation_imports
import 'package:playback/src/controller/media_kit_playback_controller.dart';
// ignore: implementation_imports
import 'package:playback/src/surface/surface_output.dart';
import 'package:video_player/player_settings.dart';

// Part 02 restore: the deinterlace and max-resolution settings change what the
// real engine does, not only a property value. Writes PROBE_OUT.
Future<Map<String, String>> _play(
  Uri clip,
  String id,
  Object value,
  List<String> props,
) async {
  final values = SettingsValues(MemorySettingsStore());
  await values.write(settingById(id), value);
  final player = mk.Player(
    configuration: const mk.PlayerConfiguration(vo: 'null'),
  );
  final backend = player.platform as mk.NativePlayer;
  final controller = MediaKitPlaybackController(
    logger: MemoryLogger(),
    player: player,
    output: SurfaceOutput(
      attach: () async => throw UnsupportedError('headless'),
      texture: () async {},
      logger: MemoryLogger(),
      onError: (error, stack) => fail('Unexpected surface error: $error'),
    ),
  );
  try {
    await backend.waitForPlayerInitialization;
    await backend.setProperty('hwdec', 'no');
    await backend.setProperty('audio', 'no');
    await backend.setProperty('vid', 'auto');
    await controller.open(
      clip,
      engineOptions: engineOptionsFor(
        values,
        scope: changedEngineSettings(values),
      ),
    );
    await controller.play();
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    return {for (final p in props) p: await backend.getProperty(p)};
  } finally {
    await controller.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  final out = <String>[];

  setUpAll(() async {
    mk.MediaKit.ensureInitialized(
      libmpv: Platform.environment['PLAYBACK_LIBMPV'],
    );
    dir = await Directory.systemTemp.createTemp('restored-');
  });
  tearDownAll(() async {
    File(Platform.environment['PROBE_OUT'] ?? '${dir.path}/out.txt')
        .writeAsStringSync('${out.join('\n')}\n');
    await dir.delete(recursive: true);
  });

  Future<File> gen(String name, List<String> args) async {
    final f = File('${dir.path}/$name');
    final r = await Process.run('ffmpeg', [
      '-v',
      'error',
      ...args,
      '-y',
      f.path,
    ]);
    expect(r.exitCode, 0, reason: r.stderr.toString());
    return f;
  }

  test('Deinterlace On doubles the frame rate of an interlaced clip', () async {
    final clip = await gen('i.mpg', [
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
    ]);
    final off = await _play(clip.uri, 'video.deinterlace', 'Off', [
      'vf',
      'deinterlace',
      'estimated-vf-fps',
    ]);
    final on = await _play(clip.uri, 'video.deinterlace', 'On', [
      'vf',
      'deinterlace',
      'estimated-vf-fps',
    ]);
    out.add('deinterlace Off: $off');
    out.add('deinterlace On: $on');
    expect(double.parse(off['estimated-vf-fps']!).round(), 25);
    expect(double.parse(on['estimated-vf-fps']!).round(), 50);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('Max resolution 480p shrinks a 720p clip, Auto does not', () async {
    final clip = await gen('hd.mp4', [
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=1280x720:rate=25',
      '-t',
      '4',
      '-c:v',
      'libx264',
      '-pix_fmt',
      'yuv420p',
    ]);
    const props = ['video-out-params/w', 'video-out-params/h'];
    final auto = await _play(
      clip.uri,
      'performance.maxDecoderResolution',
      'auto',
      props,
    );
    final cap = await _play(
      clip.uri,
      'performance.maxDecoderResolution',
      '480p',
      props,
    );
    final big = await _play(
      clip.uri,
      'performance.maxDecoderResolution',
      '2160p',
      props,
    );
    out.add('max res auto: $auto');
    out.add('max res 480p: $cap');
    out.add('max res 2160p (never upscales): $big');
    expect(auto, {'video-out-params/w': '1280', 'video-out-params/h': '720'});
    expect(cap, {'video-out-params/w': '854', 'video-out-params/h': '480'});
    expect(big, auto);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
