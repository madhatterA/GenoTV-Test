import 'package:media_kit/media_kit.dart' as mk;

/// Part 02 p03: do the real engine's stats properties carry values on a test
/// stream? Plays [clip] with each of [hwdecs] and reads them back after a
/// couple of seconds of playback.
Future<List<String>> probeStats(Uri clip, List<String> hwdecs) async {
  final lines = <String>[];
  for (final hwdec in hwdecs) {
    final player = mk.Player(
      configuration: const mk.PlayerConfiguration(vo: 'null'),
    );
    try {
      final native = player.platform as mk.NativePlayer;
      await native.waitForPlayerInitialization;
      for (final e in {'vid': 'auto', 'audio': 'no', 'hwdec': hwdec}.entries) {
        await native.setProperty(e.key, e.value);
      }
      await player.open(mk.Media(clip.toString()));
      await Future<void>.delayed(const Duration(milliseconds: 3000));
      final values = <String>[
        for (final p in const [
          'hwdec-current',
          'video-params/pixelformat',
          'video-params/hw-pixelformat',
          'video-bitrate',
          'time-pos',
        ])
          '$p=${await native.getProperty(p)}',
      ];
      lines.add('hwdec=$hwdec => ${values.join(' ')}');
    } finally {
      await player.dispose();
    }
  }
  return lines;
}
