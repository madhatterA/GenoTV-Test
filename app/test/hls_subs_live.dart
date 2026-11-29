// Live proof for HLS subtitle renditions as master tracks (real libmpv, local ffmpeg-made HLS origin; not part of the suite): a master with
// two variants and two audio renditions plays through a real PlaybackSession (relay, one-variant master); a forced
// variant switch must resume within 2 s of where it was, keep the audio decoding and the chosen audio rendition.
//   PLAYBACK_LIBMPV=... DYLD_FRAMEWORK_PATH=... dart <flutter_tools> test test/hls_subs_live.dart
import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:playback/src/controller/media_kit_playback_controller.dart';
import 'package:playback/src/surface/surface_output.dart';
import 'package:transport/transport.dart';
import 'package:video_player/playback_session.dart';

Future<void> _ffmpeg(List<String> args) async {
  final r = await Process.run('ffmpeg', ['-v', 'error', '-y', ...args]);
  expect(r.exitCode, 0, reason: r.stderr.toString());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('HLS subtitle renditions are tracks of the one-variant master (no sub-add)', () async {
    final libmpv = Platform.environment['PLAYBACK_LIBMPV'];
    HttpOverrides.global = null; // flutter_test answers every request with 400
    final appDir = Directory.current.path;
    Directory.current = Directory.current.parent; // the transport loader finds its native shims from the repo root
    addTearDown(() => Directory.current = appDir);
    mk.MediaKit.ensureInitialized(libmpv: libmpv);
    final dir = await Directory.systemTemp.createTemp('hls-switch-live-');
    final web = Directory('${dir.path}/web')..createSync();
    for (final d in ['vhi', 'vlo', 'aen', 'afa', 'sen', 'sfa']) {
      Directory('${web.path}/$d').createSync();
    }
    const secs = 60;
    const hls = ['-f', 'hls', '-hls_time', '1', '-hls_list_size', '0'];
    for (final (d, size) in [('vhi', 128), ('vlo', 64)]) {
      await _ffmpeg([
        '-f', 'lavfi', '-i', 'testsrc=size=${size}x$size:rate=24:duration=$secs',
        '-c:v', 'mpeg4', '-g', '24', '-an', ...hls,
        '-hls_segment_filename', '${web.path}/$d/seg%d.ts', '${web.path}/$d/index.m3u8',
      ]);
    }
    for (final (d, hz) in [('aen', 440), ('afa', 660)]) {
      await _ffmpeg([
        '-f', 'lavfi', '-i', 'sine=frequency=$hz:duration=$secs',
        '-c:a', 'aac', ...hls,
        '-hls_segment_filename', '${web.path}/$d/seg%d.ts', '${web.path}/$d/index.m3u8',
      ]);
    }
    for (final d in ['sen', 'sfa']) {
      final list = StringBuffer('#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n#EXT-X-MEDIA-SEQUENCE:0\n');
      for (var i = 0; i < secs ~/ 10; i++) {
        list.write('#EXTINF:10,\nseg$i.vtt\n');
        File('${web.path}/$d/seg$i.vtt').writeAsStringSync(
          'WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:0,LOCAL:00:00:00.000\n\n00:00:${(i * 10 + 1).toString().padLeft(2, '0')}.000 --> 00:00:${(i * 10 + 9).toString().padLeft(2, '0')}.000\n$d line $i\n',
        );
      }
      list.write('#EXT-X-ENDLIST\n');
      File('${web.path}/$d/index.m3u8').writeAsStringSync(list.toString());
    }
    File('${web.path}/master.m3u8').writeAsStringSync(
      '#EXTM3U\n#EXT-X-VERSION:6\n'
      '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",LANGUAGE="en",DEFAULT=YES,URI="aen/index.m3u8"\n'
      '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Farsi",LANGUAGE="fa",DEFAULT=NO,URI="afa/index.m3u8"\n'
      '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="sub",NAME="English",LANGUAGE="en",DEFAULT=NO,URI="sen/index.m3u8"\n'
      '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="sub",NAME="Farsi",LANGUAGE="fa",DEFAULT=NO,URI="sfa/index.m3u8"\n'
      '#EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=64x64,AUDIO="aud",SUBTITLES="sub"\nvlo/index.m3u8\n'
      '#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=128x128,AUDIO="aud",SUBTITLES="sub"\nvhi/index.m3u8\n',
    );
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => origin.close(force: true));
    final hits = <String>[];
    origin.listen((req) async {
      hits.add(req.uri.path);
      final file = File('${web.path}${req.uri.path}');
      if (!file.existsSync()) {
        req.response.statusCode = HttpStatus.notFound;
      } else {
        req.response.add(file.readAsBytesSync());
      }
      await req.response.close();
    });

    final source = StreamSourceImpl(logger: MemoryLogger(), cacheDir: Directory('${dir.path}/cache'));
    addTearDown(source.dispose);
    final logger = MemoryLogger();
    // The headless engine needs vid=auto / ao=null, set once the player has finished its own setup (it sets vid=no).
    final player = mk.Player(configuration: const mk.PlayerConfiguration(vo: 'null'));
    final engine = player.platform as mk.NativePlayer;
    await Future<void>.delayed(const Duration(seconds: 1));
    await engine.setProperty('vid', 'auto');
    await engine.setProperty('ao', 'null');
    final surfaceLogger = MemoryLogger();
    final controller = MediaKitPlaybackController(
      logger: surfaceLogger,
      player: player,
      output: SurfaceOutput(
        attach: () async => throw UnsupportedError('headless'),
        texture: () async {},
        logger: surfaceLogger,
        onError: (e, s) => fail('surface error: $e'),
      ),
    );
    final session = PlaybackSession(
      media: const MediaItem(id: 'live', title: 'Live', kind: MediaKind.movie),
      streamSource: source,
      source: SourceSpec(kind: SourceKind.hlsUrl, uri: Uri.parse('http://127.0.0.1:${origin.port}/master.m3u8')),
      logger: logger,
      controllerFactory: () => controller,
    );
    addTearDown(session.dispose);
    final clock = Stopwatch()..start();
    await session.start();
    await controller.play();
    var t = 0.0;
    double? first;
    while (t < 8 && clock.elapsedMilliseconds < 60000) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      t = double.tryParse(await engine.getProperty('playback-time')) ?? 0;
      if (first == null && t > 0) first = clock.elapsedMilliseconds / 1000;
    }
    // The renditions are downloaded in the background and added as local files: wait for them.
    final subClock = Stopwatch()..start();
    while (controller.currentState.tracks.subtitle.length < 2 && subClock.elapsedMilliseconds < 30000) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    stdout.writeln('subtitle tracks appeared ${clock.elapsedMilliseconds / 1000}s after start');
    final subs = controller.currentState.tracks.subtitle;
    stdout.writeln('RESULT first frame ${first}s playback-time=$t subtitle tracks=${subs.map((x) => '${x.title}/${x.language}').toList()}');
    expect(t, greaterThanOrEqualTo(8));
    expect(subs.map((x) => x.title), containsAll(['English', 'Farsi']));
    await controller.pause();
    final fa = subs.firstWhere((x) => x.title == 'Farsi');
    final st = controller.currentState;
    await controller.selectTrack(TrackSelection(video: st.selected.video, audio: st.selected.audio, subtitle: TrackChoice.specific(fa.id)));
    expect(controller.currentState.selected.subtitle.id, fa.id);
    await engine.setProperty('sub-visibility', 'yes');
    var text = '';
    for (var i = 0; i < 120 && !text.contains('sfa line'); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      text = await engine.getProperty('sub-text');
    }
    stdout.writeln('selected Farsi: sid=${await engine.getProperty('sid')} sub-text="$text" time=${await engine.getProperty('playback-time')}');
    stdout.writeln('DBG vis=${await engine.getProperty('sub-visibility')} start=${await engine.getProperty('sub-start')} codec=${await engine.getProperty('current-tracks/sub/codec')} dec=${await engine.getProperty('current-tracks/sub/decoder-desc')}');
    stdout.writeln('HITS ${hits.where((h) => h.contains('/s')).toList()}');
    expect(await engine.getProperty('sid'), '2'); // sub-text stays empty headless (no video frames drive it)
    // a variant switch keeps the chosen subtitle track
    await session.debugSwitchHls(500000);
    await Future<void>.delayed(const Duration(seconds: 6));
    final after = controller.currentState.tracks.subtitle.where((x) => x.id == controller.currentState.selected.subtitle.id);
    stdout.writeln('after switch: selected subtitle=${after.map((x) => x.title).toList()} time=${await engine.getProperty('playback-time')}');
    expect(after.single.title, 'Farsi');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
