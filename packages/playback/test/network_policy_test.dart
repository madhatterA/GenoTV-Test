import 'dart:io';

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

  late Directory directory;
  late File clip;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('network-policy-');
    clip = File('${directory.path}/clip.mp4');
    final generated = await Process.run('ffmpeg', [
      '-v', 'error', '-f', 'lavfi', '-i', 'color=size=64x64:rate=24',
      '-t', '1', '-c:v', 'mpeg4', '-y', clip.path,
    ]);
    expect(generated.exitCode, 0, reason: generated.stderr.toString());
  });

  tearDownAll(() => directory.delete(recursive: true));

  (MediaKitPlaybackController, mk.NativePlayer) headless() {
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
    return (controller, player.platform as mk.NativePlayer);
  }

  Future<void> openFile(MediaKitPlaybackController c) =>
      c.open(Uri.file(clip.path));

  test('a remote-style source gets 30 s and reconnect on network error', () async {
    final (controller, backend) = headless();
    try {
      await openFile(controller);
      expect(double.parse(await backend.getProperty('network-timeout')), 30);
      expect(
        await backend.getProperty('stream-lavf-o'),
        contains('reconnect_on_network_error=1'),
      );
      final cacheDir = await backend.getProperty('cache-dir');
      expect(cacheDir, endsWith('/mpv-cache'));
      expect(Directory(cacheDir).existsSync(), isTrue);
    } finally {
      await controller.dispose();
    }
  });

  test('the loopback range server gets 600 s and no reconnect delay', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final bytes = await clip.readAsBytes();
    server.listen((request) async {
      request.response
        ..headers.contentType = ContentType('video', 'mp4')
        ..contentLength = bytes.length
        ..add(bytes);
      await request.response.close();
    });
    final (controller, backend) = headless();
    try {
      await controller.open(
        Uri.parse('http://127.0.0.1:${server.port}/clip.mp4'),
      );
      expect(double.parse(await backend.getProperty('network-timeout')), 600);
      expect(await backend.getProperty('stream-lavf-o'), 'reconnect_delay_max=0');
      await openFile(controller);
      expect(double.parse(await backend.getProperty('network-timeout')), 30);
      expect(
        await backend.getProperty('stream-lavf-o'),
        contains('reconnect_on_network_error=1'),
      );
    } finally {
      await controller.dispose();
      await server.close(force: true);
    }
  });
}
