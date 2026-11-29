import 'dart:io';

import 'package:flutter/services.dart';

/// Puts the system UI back to a normal app's: visible bars and every orientation the plist allows (so the
/// viewer's rotation lock and Control Center behave as in any app). Called at start-up and each time the
/// player closes; only the player may hide system UI, and it never touches orientation.
Future<void> resetSystemChrome({
  Future<void> Function(SystemUiMode) setMode = SystemChrome.setEnabledSystemUIMode,
  Future<void> Function(List<DeviceOrientation>) setOrientations =
      SystemChrome.setPreferredOrientations,
  bool? mobile,
}) async {
  if (!(mobile ?? (Platform.isIOS || Platform.isAndroid))) return;
  await setMode(SystemUiMode.edgeToEdge);
  await setOrientations(DeviceOrientation.values);
}
