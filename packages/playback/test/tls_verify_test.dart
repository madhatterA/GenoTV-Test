import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:playback/src/controller/media_kit_playback_controller.dart';

import 'package:playback/src/surface/surface_output.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    final path = Platform.environment['PLAYBACK_LIBMPV'];
    if (path == null || !File(path).existsSync()) {
      throw StateError(
        'PLAYBACK_LIBMPV must name the repo-built app mpv library',
      );
    }
    mk.MediaKit.ensureInitialized(libmpv: path);
  });

  test('open sets mpv tls-verify to no (network policy)', () async {
    final directory = await Directory.systemTemp.createTemp('tls-verify-');
    addTearDown(() => directory.delete(recursive: true));
    final clip = File('${directory.path}/clip.mp4');
    final generated = await Process.run('ffmpeg', [
      '-v', 'error', '-f', 'lavfi', '-i', 'color=size=64x64:rate=24', //
      '-t', '1', '-c:v', 'mpeg4', '-y', clip.path,
    ]);
    expect(generated.exitCode, 0, reason: generated.stderr.toString());
    final player = mk.Player(
      configuration: const mk.PlayerConfiguration(vo: 'null'),
    );
    final controller = MediaKitPlaybackController(
      logger: MemoryLogger(),
      player: player,
      output: SurfaceOutput(
        attach: () async => throw UnsupportedError('headless property test'),
        texture: () async {},
        logger: MemoryLogger(),
        onError: (error, stack) => fail('Unexpected surface error: $error'),
      ),
    );
    try {
      await controller.open(clip.uri);
      expect(
        await (player.platform as mk.NativePlayer).getProperty('tls-verify'),
        'no',
      );
    } finally {
      await controller.dispose();
    }
  });
}
