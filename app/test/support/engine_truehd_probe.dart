import 'package:media_kit/media_kit.dart' as mk;

/// Part 02 p02: can the shipped libmpv decode Dolby TrueHD / MLP to PCM?
/// `decoder-list` is mpv's own list of decoders compiled into its FFmpeg.
/// With [clip] (a TrueHD file) it also plays it with a null audio output and
/// reads back what the audio chain produced.
Future<List<String>> probeTruehd({Uri? clip}) async {
  final player = mk.Player(
    configuration: const mk.PlayerConfiguration(vo: 'null'),
  );
  try {
    final native = player.platform as mk.NativePlayer;
    await native.waitForPlayerInitialization;
    final list = await native.getProperty('decoder-list');
    final lines = <String>[
      'mpv-version = ${await native.getProperty('mpv-version')}',
      'decoder-list length = ${list.length}, has aac (control) = ${list.contains('aac')}',
      'decoder-list has truehd = ${list.contains('"codec":"truehd"') || list.contains('truehd')}',
      'decoder-list has mlp = ${list.contains('"codec":"mlp"') || list.contains('mlp')}',
    ];
    if (clip != null) {
      await native.setProperty('ao', 'null');
      await native.setProperty('aid', 'auto');
      await player.open(mk.Media(clip.toString()));
      var fmt = '';
      for (var i = 0; i < 20 && fmt.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        fmt = await native.getProperty('audio-out-params/format');
      }
      lines
        ..add(
          'audio-codec-name = ${await native.getProperty('audio-codec-name')}',
        )
        ..add(
          'audio-params/format = ${await native.getProperty('audio-params/format')}',
        )
        ..add('audio-out-params/format = $fmt')
        ..add(
          'audio-out-params/samplerate = ${await native.getProperty('audio-out-params/samplerate')}',
        )
        ..add('time-pos = ${await native.getProperty('time-pos')}');
    }
    return lines;
  } finally {
    await player.dispose();
  }
}
