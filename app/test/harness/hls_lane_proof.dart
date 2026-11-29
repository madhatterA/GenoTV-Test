// Proof harness for p04 (not part of the suite: no _test suffix). A counting local server serves an HLS
// master (2 video variants, 2 audio renditions, 1 subtitle rendition, EXT-X-MAP, AES-128, 40 segments).
// The app opens it the normal way (StreamSourceImpl -> resolveHlsStart -> one-variant master) and real mpv plays 10 s and
// seeks once. Run from the repo root:
//   tool/orchestrator/flutter_test_mpv.sh app test/harness/hls_lane_proof.dart \
//     > evidence/fixes/aria2-ram/p04/hls_lane.log
// The AES key is never printed: request paths with "key" in them are logged as <key>.
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:playback/src/controller/media_kit_playback_controller.dart';
import 'package:playback/src/surface/surface_output.dart';
import 'package:transport/transport.dart';
import 'package:video_player/hls_start.dart';

void say(String line) => stdout.writeln(line);

class _CountingSocket extends Stream<Socket> implements ServerSocket {
  _CountingSocket(this.inner, this.onAccept);
  final ServerSocket inner;
  final void Function() onAccept;

  @override
  StreamSubscription<Socket> listen(
    void Function(Socket)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => inner.listen(
    (s) {
      onAccept();
      onData?.call(s);
    },
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  int get port => inner.port;
  @override
  InternetAddress get address => inner.address;
  @override
  Future<ServerSocket> close() => inner.close();
}

class _Stats {
  int connections = 0;
  int active = 0;
  int peak = 0;
  int requests = 0;
  int ranged = 0;
  final Map<String, int> kinds = {};
}

Future<void> ffmpeg(List<String> args) async {
  final r = await Process.run('ffmpeg', ['-v', 'error', '-y', ...args]);
  expect(r.exitCode, 0, reason: r.stderr.toString());
}

Future<(HttpServer, _Stats)> _origin(Directory root) async {
  final stats = _Stats();
  final socket = _CountingSocket(
    await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    () => stats.connections++,
  );
  final server = HttpServer.listenOn(socket);
  server.listen((req) async {
    stats.requests++;
    stats.active++;
    stats.peak = max(stats.peak, stats.active);
    final path = req.uri.path;
    final kind = path.contains('key')
        ? 'key'
        : path.endsWith('.m3u8')
        ? 'playlist'
        : path.endsWith('.vtt')
        ? 'subtitle'
        : path.endsWith('init.mp4')
        ? 'init'
        : 'segment';
    stats.kinds[kind] = (stats.kinds[kind] ?? 0) + 1;
    final file = File('${root.path}$path');
    final res = req.response;
    try {
      if (!file.existsSync()) {
        res.statusCode = HttpStatus.notFound;
      } else {
        final data = file.readAsBytesSync();
        final range = RegExp(r'bytes=(\d+)-(\d*)')
            .firstMatch(req.headers.value('range') ?? '');
        if (range != null) {
          stats.ranged++;
          final a = int.parse(range[1]!);
          final b = range[2]!.isEmpty
              ? data.length - 1
              : min(int.parse(range[2]!), data.length - 1);
          res.statusCode = HttpStatus.partialContent;
          res.headers.set('content-range', 'bytes $a-$b/${data.length}');
          res.contentLength = b - a + 1;
          res.add(Uint8List.sublistView(data, a, b + 1));
        } else {
          res.contentLength = data.length;
          res.add(data);
        }
      }
      await res.close();
    } on Object {
      // mpv hung up.
    } finally {
      stats.active--;
    }
  });
  return (server, stats);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('HLS through one lane connection', () async {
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
    final dir = await Directory.systemTemp.createTemp('hls-lane-proof-');
    addTearDown(() => dir.delete(recursive: true));
    final web = Directory('${dir.path}/web')..createSync();
    for (final d in ['vhi', 'vlo', 'aen', 'afa', 'sub']) {
      Directory('${web.path}/$d').createSync();
    }
    const secs = 40;
    // High variant: fMP4 (EXT-X-MAP). English audio: AES-128 (ffmpeg cannot encrypt fMP4). The key stays in a file, never printed.
    final key = Uint8List.fromList(
      List<int>.generate(16, (_) => Random.secure().nextInt(256)),
    );
    File('${web.path}/aen/key.bin').writeAsBytesSync(key);
    File('${dir.path}/keyinfo').writeAsStringSync(
      'key.bin\n${web.path}/aen/key.bin\n00000000000000000000000000000001\n',
    );
    const hls = ['-f', 'hls', '-hls_time', '1', '-hls_list_size', '0'];
    const video = [
      '-f', 'lavfi', '-c:v', 'mpeg4', '-g', '24', '-an', //
    ];
    await ffmpeg([
      '-f', 'lavfi', '-i', 'testsrc=size=128x128:rate=24:duration=$secs',
      '-c:v', 'mpeg4', '-g', '24', '-an', ...hls, //
      '-hls_segment_type', 'fmp4', '-hls_fmp4_init_filename', 'init.mp4',
      '-hls_segment_filename', '${web.path}/vhi/seg%d.m4s',
      '${web.path}/vhi/index.m3u8',
    ]);
    await ffmpeg([
      '-f', 'lavfi', '-i', 'testsrc=size=64x64:rate=24:duration=$secs',
      '-c:v', 'mpeg4', '-g', '24', '-an', ...hls, //
      '-hls_segment_filename', '${web.path}/vlo/seg%d.ts',
      '${web.path}/vlo/index.m3u8',
    ]);
    for (final (d, hz) in [('aen', 440), ('afa', 660)]) {
      await ffmpeg([
        '-f', 'lavfi', '-i', 'sine=frequency=$hz:duration=$secs',
        '-c:a', 'aac', ...hls, //
        if (d == 'aen') ...['-hls_key_info_file', '${dir.path}/keyinfo'],
        '-hls_segment_filename', '${web.path}/$d/seg%d.ts',
        '${web.path}/$d/index.m3u8',
      ]);
    }
    File('${web.path}/sub/s.vtt')
        .writeAsStringSync('WEBVTT\n\n00:00:00.000 --> 00:00:30.000\nhello\n');
    File('${web.path}/sub/index.m3u8').writeAsStringSync(
      '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:$secs\n'
      '#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:$secs.0,\n'
      's.vtt\n#EXT-X-ENDLIST\n',
    );
    File('${web.path}/master.m3u8').writeAsStringSync(
      '#EXTM3U\n#EXT-X-VERSION:6\n'
      '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",LANGUAGE="en",DEFAULT=YES,URI="aen/index.m3u8"\n'
      '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Farsi",LANGUAGE="fa",DEFAULT=NO,URI="afa/index.m3u8"\n'
      '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="sub",NAME="English",LANGUAGE="en",DEFAULT=YES,URI="sub/index.m3u8"\n'
      '#EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=64x64,AUDIO="aud",SUBTITLES="sub"\nvlo/index.m3u8\n'
      '#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=128x128,AUDIO="aud",SUBTITLES="sub"\nvhi/index.m3u8\n',
    );
    final (server, stats) = await _origin(web);
    addTearDown(() => server.close(force: true));

    final transportLogger = MemoryLogger();
    final source = StreamSourceImpl(
      logger: transportLogger,
      cacheDir: Directory('${dir.path}/cache'),
    );
    addTearDown(source.dispose);
    final handle = await source.open(
      SourceSpec(
        kind: SourceKind.hlsUrl,
        uri: Uri.parse('http://127.0.0.1:${server.port}/master.m3u8'),
      ),
    );
    final start = await resolveHlsStart(
      handle.playbackUri,
      tempDir: Directory('${dir.path}/edl'),
    );
    expect(start, isNotNull);
    say('hls_start: ${start!.note}');

    final player = mk.Player(
      configuration: const mk.PlayerConfiguration(
        vo: 'null',
        logLevel: mk.MPVLogLevel.v,
      ),
    );
    final backend = player.platform as mk.NativePlayer;
    await backend.setProperty('vid', 'auto');
    await backend.setProperty('ao', 'null');
    final opened = <String>{};
    final logSub = player.stream.log.listen((l) {
      for (final m in RegExp(r"Opening '([^']+)'").allMatches(l.text)) {
        opened.add(m[1]!.replaceFirst('crypto+', '')); // ffmpeg's AES wrapper
      }
    });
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

    Future<double> waitTime(double target, int seconds) async {
      final deadline = DateTime.now().add(Duration(seconds: seconds));
      var time = 0.0;
      while (time < target && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        time = double.tryParse(await backend.getProperty('playback-time')) ?? 0;
      }
      return time;
    }

    try {
      await controller.open(start.playUri);
      await controller.play();
      for (final sub in start.subtitles) {
        await controller.addExternalSubtitle(sub.uri, title: sub.name);
      }
      final first = await waitTime(0.01, 20);
      say('first frame: playback-time=$first');
      final ten = await waitTime(10, 30);
      say('played: playback-time=$ten');
      await controller.seek(const Duration(seconds: 25));
      final afterSeek = await waitTime(25.5, 20);
      say('after seek to 25: playback-time=$afterSeek');

      final count =
          int.tryParse(await backend.getProperty('track-list/count')) ?? 0;
      final types = <String, int>{};
      for (var i = 0; i < count; i++) {
        final type = await backend.getProperty('track-list/$i/type');
        types[type] = (types[type] ?? 0) + 1;
      }
      final loopback = 'http://127.0.0.1:${handle.playbackUri.port}/';
      final foreign = opened.where((u) => !u.startsWith(loopback)).toList();
      final originHost = 'http://127.0.0.1:${server.port}/';
      say('tracks: $types');
      say(
        'mpv opened ${opened.length} urls, not loopback proxy: ${foreign.length}'
        ' (origin-host urls: ${opened.where((u) => u.startsWith(originHost)).length})',
      );
      say(
        'origin: TCP connections accepted=${stats.connections}'
        ' requests=${stats.requests} peak in flight=${stats.peak}'
        ' ranged=${stats.ranged}',
      );
      say('origin requests by kind: ${stats.kinds}');
      say(
        'PROOF connections=${stats.connections} peak=${stats.peak}'
        ' firstFrame=${first > 0} tracks=$types',
      );
      expect(stats.connections, 1);
      expect(stats.peak, lessThanOrEqualTo(1));
      expect(
        first,
        greaterThan(0),
        reason: '${controller.currentState.failure}',
      );
      expect(ten, greaterThanOrEqualTo(10));
      expect(afterSeek, greaterThanOrEqualTo(25));
      expect(opened, isNotEmpty);
      expect(foreign, isEmpty);
      expect(types['video'], greaterThanOrEqualTo(1));
      expect(types['audio'], 2);
      expect(types['sub'], greaterThanOrEqualTo(1));
      expect(stats.kinds['key'], greaterThan(0));
      expect(stats.kinds['init'], greaterThan(0));
      expect(controller.currentState.failure, isNull);
    } finally {
      await logSub.cancel();
      await controller.dispose();
      await handle.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
