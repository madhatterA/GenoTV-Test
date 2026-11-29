import 'dart:async';
import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:playback/src/controller/media_kit_playback_controller.dart';
import 'package:playback/src/surface/surface_output.dart';
import 'package:transport/transport.dart';

/// Serves [root] with Range support (what aria2 and the probe need).
Future<HttpServer> _serve(Directory root) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    final file = File('${root.path}${request.uri.path}');
    final response = request.response;
    final total = file.lengthSync();
    var start = 0;
    var end = total - 1;
    final range = RegExp(
      r'bytes=(\d*)-(\d*)',
    ).firstMatch(request.headers.value('range') ?? '');
    if (range != null) {
      if (range[1]!.isNotEmpty) start = int.parse(range[1]!);
      if (range[2]!.isNotEmpty) end = int.parse(range[2]!).clamp(0, total - 1);
      response.statusCode = HttpStatus.partialContent;
      response.headers.set('Content-Range', 'bytes $start-$end/$total');
    }
    response.headers.set('Accept-Ranges', 'bytes');
    response.contentLength = end - start + 1;
    if (request.method != 'HEAD') {
      await response.addStream(file.openRead(start, end + 1));
    }
    await response.close();
  });
  return server;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Minimal cache: a local HTTP clip reaches first frame from memory', () async {
    final libmpv = Platform.environment['PLAYBACK_LIBMPV'];
    if (libmpv == null || !File(libmpv).existsSync()) {
      throw StateError('PLAYBACK_LIBMPV must name the repo-built mpv library');
    }
    HttpOverrides.global = null; // flutter_test answers every request 400
    final appDir = Directory.current.path;
    // The transport loader finds the native shims relative to the repo root.
    Directory.current = Directory.current.parent;
    addTearDown(() => Directory.current = appDir);
    mk.MediaKit.ensureInitialized(libmpv: libmpv);
    final dir = await Directory.systemTemp.createTemp('http-ram-playback-');
    addTearDown(() => dir.delete(recursive: true));
    final web = Directory('${dir.path}/web')..createSync();
    final made = await Process.run('ffmpeg', [
      '-v', 'error', '-y', '-f', 'lavfi', '-i',
      'testsrc=size=64x64:rate=24:duration=6', '-c:v', 'mpeg4',
      '${web.path}/clip.mkv',
    ]);
    expect(made.exitCode, 0, reason: made.stderr.toString());
    final server = await _serve(web);
    addTearDown(() => server.close(force: true));
    final transportLogger = MemoryLogger();
    final source = StreamSourceImpl(
      logger: transportLogger,
      cacheDir: Directory('${dir.path}/cache'),
    );
    addTearDown(source.dispose);
    final handle = await source
        .open(
          SourceSpec(
            kind: SourceKind.httpUrl,
            uri: Uri.parse('http://127.0.0.1:${server.port}/clip.mkv'),
          ),
          options: const TransportOptions(cacheLimitBytes: 0),
        )
        .timeout(const Duration(seconds: 40));
    final player = mk.Player(
      configuration: const mk.PlayerConfiguration(vo: 'null'),
    );
    await (player.platform as mk.NativePlayer).setProperty('vid', 'auto');
    final logger = MemoryLogger();
    final controller = MediaKitPlaybackController(
      logger: logger,
      player: player,
      output: SurfaceOutput(
        attach: () async => throw UnsupportedError('headless'),
        texture: () async {},
        logger: logger,
        onError: (e, s) => fail('surface error: $e'),
      ),
    );
    try {
      expect(handle.playbackUri.host, '127.0.0.1');
      expect(handle.playbackUri.port, isNot(server.port));
      await controller.open(handle.playbackUri);
      await controller.play();
      final backend = player.platform as mk.NativePlayer;
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      var time = 0.0;
      while (time <= 0 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        time = double.tryParse(await backend.getProperty('playback-time')) ?? 0;
      }
      final storage = transportLogger.records
          .map((r) => r.message)
          .firstWhere((m) => m.contains('Storage: mode='), orElse: () => '');
      stdout.writeln('first frame: playback-time=$time');
      stdout.writeln('LOG $storage');
      expect(time, greaterThan(0), reason: 'failure=${controller.currentState.failure}');
      expect(storage, contains('kind=http'));
      expect(storage, contains('storage=ram'));
      expect(controller.currentState.failure, isNull);
    } finally {
      await controller.dispose();
      await handle.dispose();
    }
    final left = Directory('${dir.path}/cache')
        .listSync()
        .map((e) => e.path.split('/').last)
        .where((n) => n.contains('.partial') || n.contains('.ram') || n.endsWith('.aria2'));
    stdout.writeln('cache files left: ${left.toList()}');
    expect(left, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
