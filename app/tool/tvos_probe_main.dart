// tvOS probe (Part 04 ch03 p00): run with `flutter-tvos run -t tool/tvos_probe_main.dart`.
// Prints one `PROBE` line per check: OS detection, every plugin answering, app paths.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:platform_services/platform_services.dart';

// ignore: avoid_print
void _p(String s) => print('PROBE $s');

Future<void> _check(String name, Future<Object?> Function() body) async {
  try {
    _p('$name ok ${await body()}');
  } catch (e) {
    _p('$name FAIL $e');
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox());
  _p('dart Platform.operatingSystem=${Platform.operatingSystem} isIOS=${Platform.isIOS}');
  final platform = MethodPlatformChannel();
  await _check('platform_services version', () => platform.invoke(PlatformMethods.version));
  Map<Object?, Object?>? probe;
  await _check('platform_services probe', () async {
    probe = await platform.invoke(PlatformMethods.probe) as Map<Object?, Object?>;
    return (probe!['diagnostics'] as Map)['os'];
  });
  final isTv = (probe?['diagnostics'] as Map?)?['isTv'] == 'true';
  _p('platform=${(probe?['diagnostics'] as Map?)?['os']} formFactor=${isTv ? 'tv' : 'not-tv'}');
  await _check('playback', () => const MethodChannel('playback').invokeMethod('getPlatformVersion'));
  await _check('video_surface', () => const MethodChannel('video_surface').invokeMethod('screenEdr'));
  await _check('transport aria2 symbol', () async => DynamicLibrary.process().lookup('transport_aria2_create').address != 0);
  await _check('transport libtorrent symbol', () async => DynamicLibrary.process().lookup('transport_lt_session_create').address != 0);
  await _check('cast remux symbol', () async => DynamicLibrary.open('cast_remux.framework/cast_remux').lookup('remux_create').address != 0);
  await _check('media_kit libmpv', () async {
    MediaKit.ensureInitialized();
    final player = Player();
    await player.dispose();
    return 'Player created';
  });
  final logger = ConsoleLogger(sink: (_) {});
  final paths = AppPaths(logger: logger);
  for (final entry in {
    'support': () => paths.support,
    'cache': () => paths.cache,
    'logs': () => paths.logs,
    'torrentState': () => paths.torrentState,
  }.entries) {
    await _check('path ${entry.key}', () async {
      final dir = await entry.value();
      return '${dir.path} exists=${dir.existsSync()}';
    });
  }
  _p('done');
}
