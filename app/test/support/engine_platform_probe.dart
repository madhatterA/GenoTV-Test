import 'dart:async';

import 'package:media_kit/media_kit.dart' as mk;

/// Part 02 p05: what the shipped libmpv offers for the platform pickers and a
/// decode-size cap. Audio devices are mpv's own list; the cap is tried with a
/// lavfi scale filter on [clip] (the only way 0.36 could shrink frames).
Future<List<String>> probePlatform(Uri clip) async {
  final player = mk.Player(
    configuration: const mk.PlayerConfiguration(
      vo: 'null',
      logLevel: mk.MPVLogLevel.v,
    ),
  );
  final logs = <String>[];
  final sub = player.stream.log.listen((l) {
    final t = l.text.trim();
    if (t.contains('No such filter') ||
        t.contains('not found or failed') ||
        t.contains('Creating filter') && t.contains('failed')) {
      logs.add(t);
    }
  });
  try {
    final native = player.platform as mk.NativePlayer;
    await native.waitForPlayerInitialization;
    final lines = <String>[
      'mpv-version = ${await native.getProperty('mpv-version')}',
      'audio-device-list = ${await native.getProperty('audio-device-list')}',
    ];
    for (final e in const {
      'vid': 'auto',
      'audio': 'no',
      'hwdec': 'no',
      'vf': 'lavfi=[scale=w=160:h=-2]',
    }.entries) {
      await native.setProperty(e.key, e.value);
    }
    await player.open(mk.Media(clip.toString()));
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    lines
      ..add('source width = ${await native.getProperty('video-params/w')}')
      ..add(
        'output width with vf scale=160 = ${await native.getProperty('video-out-params/w')}',
      )
      ..addAll(logs.take(3).map((l) => 'log: $l'));
    return lines;
  } finally {
    await sub.cancel();
    await player.dispose();
  }
}
