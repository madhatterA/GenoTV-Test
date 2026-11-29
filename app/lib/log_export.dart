import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

const _channel = MethodChannel('com.genotv.video_player/log');

/// `genotv_log_<version>_<yyyyMMdd-HHmmss>.txt`
String logFileName(String version, DateTime now) {
  String two(int v) => v.toString().padLeft(2, '0');
  final stamp =
      '${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}${two(now.second)}';
  return 'genotv_log_${version.replaceAll(RegExp(r'[^0-9A-Za-z._-]'), '-')}_$stamp.txt';
}

/// Where the owner finds a saved log, in the words of that OS's file browser; desktop shows the path.
String logPlaceName(String path, {String? os}) => switch (os ?? Platform.operatingSystem) {
  'ios' => 'Files \u2192 On My iPhone \u2192 GenoTV',
  'android' => 'Downloads/${path.split(RegExp(r'[/\\]')).last}',
  _ => path,
};

/// All log files oldest first, then the device info block (added now, so it is always current).
Future<String> logFileText(LogStore store, String deviceInfo) async {
  final text = StringBuffer();
  for (final file in store.files()) {
    text.write(await file.readAsString());
  }
  text.write('\n=== Device info ===\n$deviceInfo\n');
  return text.toString();
}

/// The real home folder: inside a macOS sandbox HOME is the app container, which hides the Desktop.
String realHome(String home) {
  final i = home.indexOf('/Library/Containers/');
  return i == -1 ? home : home.substring(0, i);
}

/// Saves the log, with its device info block, to a fixed place and returns where (a path or a label the
/// viewer can find): the public Downloads folder on Android, the app's Documents (shown in Files) on iOS
/// and tvOS, the Desktop on macOS, Windows and Linux. The platform parts are the injectable arguments;
/// each OS has exactly one branch here.
Future<String> saveLogs(
  LogStore store,
  String deviceInfo, {
  required String version,
  DateTime? now,
  String? os,
  Future<String> Function(String name, String text)? saveToDownloads,
  Future<Directory> Function()? documents,
  String? home,
}) async {
  final name = logFileName(version, now ?? DateTime.now());
  await store.trim();
  final text = await logFileText(store, deviceInfo);
  final system = os ?? Platform.operatingSystem;
  switch (system) {
    case 'android':
      return (saveToDownloads ?? _saveToAndroidDownloads)(name, text);
    case 'ios' || 'tvos':
      final dir = await (documents ?? getApplicationDocumentsDirectory)();
      return _write(dir.path, name, text);
    case 'windows':
      final profile = home ?? Platform.environment['USERPROFILE'] ?? '';
      return _write('$profile\\Desktop', name, text);
    default: // macos, linux
      final base = realHome(home ?? Platform.environment['HOME'] ?? '');
      return _write('$base/Desktop', name, text);
  }
}

Future<String> _write(String folder, String name, String text) async {
  final dir = Directory(folder);
  await dir.create(recursive: true);
  final file = File('${dir.path}${Platform.pathSeparator}$name');
  await file.writeAsString(text, flush: true);
  return file.path;
}

/// MediaStore Downloads (API 29+, no storage permission); older Android gets the app's own Download folder.
Future<String> _saveToAndroidDownloads(String name, String text) async {
  final path = await _channel.invokeMethod<String>('saveDownload', {
    'name': name,
    'text': text,
  });
  if (path == null) throw StateError('Android did not report where the log was saved');
  return path;
}
