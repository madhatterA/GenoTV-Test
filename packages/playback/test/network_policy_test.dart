import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:playback/src/controller/media_kit_playback_controller.dart';
import 'package:playback/src/controller/engine_cache_profile.dart';
import 'package:playback/src/surface/surface_output.dart';

class _Budget implements EngineCacheOwner {
  int grant = 8 * 1024 * 1024;
  int closes = 0;
  final routes = <bool>[];

  @override
  int reserve({required bool transport, required int requested}) {
    routes.add(transport);
    return grant;
  }

  @override
  void close() => closes++;
}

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
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'color=size=64x64:rate=24',
      '-t',
      '1',
      '-c:v',
      'mpeg4',
      '-y',
      clip.path,
    ]);
    expect(generated.exitCode, 0, reason: generated.stderr.toString());
  });

  tearDownAll(() => directory.delete(recursive: true));

  (MediaKitPlaybackController, mk.NativePlayer) headless([_Budget? budget]) {
    final player = mk.Player(
      configuration: const mk.PlayerConfiguration(vo: 'null'),
    );
    final controller = MediaKitPlaybackController(
      logger: MemoryLogger(),
      player: player,
      cacheOwner: budget == null ? null : () => budget,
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

  test(
    'a remote-style source gets 30 s and reconnect on network error',
    () async {
      final (controller, backend) = headless();
      try {
        await openFile(controller);
        expect(double.parse(await backend.getProperty('network-timeout')), 30);
        expect(
          await backend.getProperty('stream-lavf-o'),
          contains('reconnect_on_network_error=1'),
        );
        expect(await backend.getProperty('cache-on-disk'), 'no');
        expect(await backend.getProperty('cache'), 'no');
        expect(double.parse(await backend.getProperty('cache-secs')), 0);
        expect(
          double.parse(await backend.getProperty('demuxer-readahead-secs')),
          0,
        );
        final rejected = await controller.applyUserOptions({
          'cache-on-disk': 'yes',
          'options/demuxer-max-bytes': '536870912',
        });
        expect(rejected, hasLength(2));
        expect(await backend.getProperty('cache-on-disk'), 'no');
      } finally {
        await controller.dispose();
      }
    },
  );

  test(
    'a retained engine holds the same lease until its one disposal',
    () async {
      final budget = _Budget();
      final (controller, backend) = headless(budget);
      try {
        await openFile(controller);
        controller.resetForReuse();
        expect(budget.closes, 0);
        budget.grant = 4 * 1024 * 1024;
        await openFile(controller);
        final forward = int.parse(
          await backend.getProperty('demuxer-max-bytes'),
        );
        final back = int.parse(
          await backend.getProperty('demuxer-max-back-bytes'),
        );
        expect(forward + back, budget.grant);
        expect(budget.routes, [false, false]);
      } finally {
        await controller.dispose();
        await controller.dispose();
      }
      expect(budget.closes, 1);
    },
  );

  test(
    'denied queue fails before load and the lease is released on close',
    () async {
      final budget = _Budget()..grant = 0;
      final (controller, backend) = headless(budget);
      try {
        await expectLater(openFile(controller), throwsA(anything));
        expect(controller.currentState.failure, isNotNull);
        expect(await backend.getProperty('path'), isEmpty);
        expect(budget.routes, [false]);
      } finally {
        await controller.dispose();
      }
      expect(budget.closes, 1);
    },
  );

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
      expect(
        await backend.getProperty('stream-lavf-o'),
        'reconnect_delay_max=0',
      );
      expect(await backend.getProperty('cache-on-disk'), 'no');
      expect(await backend.getProperty('cache'), 'yes');
      expect(await backend.getProperty('cache-pause'), 'no');
      await controller.setEngineOptions({
        'demuxer-max-bytes': '2097152',
        'demuxer-readahead-secs': '1',
        'cache-on-disk': 'yes',
      });
      expect(await backend.getProperty('cache-on-disk'), 'no');
      expect(
        int.parse(await backend.getProperty('demuxer-max-bytes')),
        2097152,
      );
      expect(
        double.parse(await backend.getProperty('demuxer-readahead-secs')),
        1,
      );
      await openFile(controller);
      expect(await backend.getProperty('cache'), 'no');
      expect(await backend.getProperty('cache-on-disk'), 'no');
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
