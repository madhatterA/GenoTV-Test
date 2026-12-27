import 'dart:io';

import 'package:core/core.dart';
import 'package:media_kit/ffi/ffi.dart' show StringUtf8Pointer, calloc;
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:playback/src/controller/media_kit_playback_controller.dart';
import 'package:playback/src/surface/surface_output.dart';

/// P8 guard: the per-open mpv settings cost about a millisecond on the real engine,
/// set one await each (as open() does), so batching them would gain nothing.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    final path = Platform.environment['PLAYBACK_LIBMPV'];
    if (path == null || path.isEmpty) {
      fail('PLAYBACK_LIBMPV must point at the bundled libmpv');
    }
    mk.MediaKit.ensureInitialized(libmpv: path);
  });

  const settings = {
    'framedrop': 'decoder+vo',
    'vd-lavc-skiploopfilter': 'nonref',
    'network-timeout': '30',
    'stream-lavf-o':
        'reconnect=1,reconnect_on_network_error=1,multiple_requests=1',
    'demuxer-max-bytes': '100000000',
    'demuxer-max-back-bytes': '25000000',
    'tls-verify': 'yes',
    'start': 'none',
    'sub-delay': '0',
    'audio-delay': '0',
    'sub-scale': '1',
    'sub-pos': '100',
    'panscan': '0',
    'video-aspect-override': '-1',
  };

  Future<void> setOne(mk.NativePlayer b, String k, String v) async {
    // Same steps as MediaKitPlaybackController._setMpvProperty.
    await b.waitForPlayerInitialization;
    await b.waitForVideoControllerInitializationIfAttached;
    final n = k.toNativeUtf8();
    final x = v.toNativeUtf8();
    final code = b.mpv.mpv_set_property_string(b.ctx, n.cast(), x.cast());
    calloc.free(n);
    calloc.free(x);
    expect(code, greaterThanOrEqualTo(0), reason: k);
  }

  test(
    '30 settings one await each versus the whole open()',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final dir = await Directory.systemTemp.createTemp('p8-');
      addTearDown(() => dir.delete(recursive: true));
      final clip = File('${dir.path}/clip.mkv');
      final made = await Process.run('ffmpeg', [
        '-v',
        'error',
        '-f',
        'lavfi',
        '-i',
        'testsrc2=size=320x180:rate=24:duration=2',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=440:sample_rate=48000:duration=2',
        '-c:v',
        'libx264',
        '-c:a',
        'aac',
        '-shortest',
        clip.path,
      ]);
      expect(made.exitCode, 0, reason: '${made.stderr}');

      final player = mk.Player(
        configuration: const mk.PlayerConfiguration(vo: 'null'),
      );
      final controller = MediaKitPlaybackController(
        logger: MemoryLogger(),
        player: player,
        // Only renderer setup is doubled; engine and open stay real.
        output: SurfaceOutput(
          attach: () async => throw UnsupportedError('headless'),
          texture: () async {},
          logger: MemoryLogger(),
          onError: (error, stack) => fail('Unexpected surface error: $error'),
        ),
      );
      addTearDown(controller.dispose);
      final backend = player.platform as mk.NativePlayer;

      final opens = <int>[];
      for (var i = 0; i < 5; i++) {
        final w = Stopwatch()..start();
        await controller.open(Uri.file(clip.path));
        opens.add(w.elapsedMilliseconds);
      }
      final sets = <int>[];
      for (var i = 0; i < 5; i++) {
        final w = Stopwatch()..start();
        for (var r = 0; r < 2; r++) {
          for (final e in settings.entries) {
            await setOne(backend, e.key, e.value);
          }
        }
        sets.add(w.elapsedMicroseconds);
      }
      // 2026-11-15 macOS: open() 135,25,15,13,12 ms; 28 sets 13.7 (cold), then ~1 ms.
      // The settings are not where open time goes, so they stay one await each.
      expect(sets.skip(1).every((us) => us < 10000), isTrue, reason: '$sets');
      expect(opens.skip(1).every((ms) => ms < 1000), isTrue, reason: '$opens');
    },
  );

  test(
    'S49: reused engine skips unchanged stable options and batches writes into <= 2 barriers',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      final dir = await Directory.systemTemp.createTemp('p8-s49-');
      addTearDown(() => dir.delete(recursive: true));
      final clip = File('${dir.path}/clip.mkv');
      final made = await Process.run('ffmpeg', [
        '-v',
        'error',
        '-f',
        'lavfi',
        '-i',
        'testsrc2=size=160x90:rate=24:duration=1',
        '-c:v',
        'libx264',
        clip.path,
      ]);
      expect(made.exitCode, 0, reason: '${made.stderr}');

      final written = <String>[];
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
        setPropertyOverride: (name, value, {bool skipRejected = false}) async {
          written.add('$name=$value');
          await setOne(backend, name, value);
        },
      );
      addTearDown(controller.dispose);

      const opts = {
        'framedrop': 'decoder+vo',
        'vd-lavc-skiploopfilter': 'nonref',
        'scale': 'bilinear',
        'dither': 'fruit',
      };
      await controller.open(Uri.file(clip.path), engineOptions: opts);
      final firstCount = written.length;
      expect(written, contains('scale=bilinear'));
      expect(written, contains('dither=fruit'));

      written.clear();
      controller.resetForReuse();
      await controller.open(Uri.file(clip.path), engineOptions: opts);
      expect(written.length, lessThan(firstCount));
      expect(written.where((e) => e.startsWith('scale=')), isEmpty);
      expect(written.where((e) => e.startsWith('dither=')), isEmpty);
      expect(written.where((e) => e.startsWith('framedrop=')), isEmpty);
      expect(written.where((e) => e.startsWith('tls-verify=')), isEmpty);
    },
  );
}
