import 'dart:async';

import 'package:media_kit/media_kit.dart' as mk;

/// Part 02 p01: what the shipped libmpv does for the removed video settings.
/// mpv's own log is the judge: `Set property: x="y" -> N` is its return code
/// (1 accepted, negative rejected), and a filter that is missing is logged
/// when the first frame is decoded. Same code on every OS (desktop unit test,
/// device integration test).
Future<List<String>> probeVideoEngine() async {
  final player = mk.Player(
    configuration: const mk.PlayerConfiguration(
      vo: 'null',
      logLevel: mk.MPVLogLevel.v,
    ),
  );
  final lines = <String>[];
  final tail = <String>[];
  final done = Completer<void>();
  final sub = player.stream.log.listen((l) {
    final t = l.text.trim();
    if (l.prefix == 'cplayer' && t.startsWith('Set property: ')) {
      tail.add(t);
    }
    if (t.contains('not found or failed') || t.contains('No such filter')) {
      lines.add('log: $t');
    }
    if (l.prefix == 'vf' && t.startsWith('[out]') && !done.isCompleted) {
      done.complete();
    }
  });
  try {
    final native = player.platform as mk.NativePlayer;
    await native.waitForPlayerInitialization;
    for (final p in ['mpv-version', 'ffmpeg-version']) {
      lines.add('$p = ${await native.getProperty(p)}');
    }
    for (final (name, value) in const [
      ('hwdec-device', 'auto'),
      ('inverse-tone-mapping', 'yes'),
      ('gpu-api', 'opengl'),
      ('gpu-api', 'vulkan'),
      ('gpu-api', 'metal'),
      ('gpu-api', 'd3d11'),
      ('vf', 'bwdif'),
      ('vf', 'yadif'),
      ('vf', 'lavfi=[bwdif]'),
      ('vf', 'lavfi=[yadif]'),
    ]) {
      tail.clear();
      await native.setProperty(name, value);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      lines.add('set $name=$value => ${tail.isEmpty ? 'no log' : tail.last}');
    }
    // deinterlace=yes on a tiny in-memory raw video: the filter chain is built
    // at the first decoded frame and mpv logs a missing yadif then.
    for (final e in const {
      'vf': '',
      'vid': 'auto',
      'demuxer': 'rawvideo',
      'demuxer-rawvideo-w': '16',
      'demuxer-rawvideo-h': '16',
      'demuxer-rawvideo-format': 'I420',
      'deinterlace': 'yes',
    }.entries) {
      await native.setProperty(e.key, e.value);
    }
    await player.open(mk.Media('memory://${'A' * 384}'));
    await done.future.timeout(
      const Duration(seconds: 8),
      onTimeout: () => lines.add('deinterlace probe: no decoded frame'),
    );
    return lines;
  } finally {
    await sub.cancel();
    await player.dispose();
  }
}
