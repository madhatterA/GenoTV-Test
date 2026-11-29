// Real Apple TV picture proof (ch03 p01): plays a LAN clip on the native surface and prints state.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:playback/playback.dart';
import 'package:ui/ui.dart';
import 'package:video_player/composition.dart';

const _clip = String.fromEnvironment('CLIP_URL');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final log = File('${Directory.systemTemp.path}/mpvlog.txt')..writeAsStringSync('');
  final app = await AppComposition.create(
    extraLogSink: (r) => log.writeAsStringSync('${r.level.name} ${r.scope} ${r.message}\n', mode: FileMode.append),
  );
  final controller = createPlaybackController(logger: app.logger);
  final out = File('${(await app.paths.cache).path}/devprobe.txt');
  out.writeAsStringSync('start\n');
  void line(String s) => out.writeAsStringSync('DEVPROBE $s\n', mode: FileMode.append, flush: true);
  runApp(
    MaterialApp(
      theme: AppTheme.dark(tv: true),
      home: PlayerScreen(controller: controller, videoSurface: createVideoSurface()),
    ),
  );
  Timer.periodic(const Duration(seconds: 2), (_) async {
    line('tick');
    final s = controller.currentState;
    String props = '';
    try {
      props = '${await (controller as dynamic).readProperties(['current-vo', 'hwdec-current', 'video-out-params/w', 'video-out-params/h', 'gpu-context'])}';
    } on Object catch (e) {
      props = 'props error $e';
    }
    line('pos=${s.position.inMilliseconds} playing=${s.isPlaying} failure=${s.failure} $props');
  });
  line('opening $_clip');
  await controller.open(Uri.parse(_clip));
  await controller.play();
}
