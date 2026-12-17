import 'dart:async';
import 'dart:io';

import 'file_log_sink.dart';
import 'log_record.dart';
import 'stall_watchdog.dart';

/// How this binary was compiled. A debug build runs Dart in JIT with asserts:
/// its memory and frame numbers say nothing about the app (log 2026-11-09).
const String buildMode = bool.fromEnvironment('dart.vm.product')
    ? 'release'
    : bool.fromEnvironment('dart.vm.profile')
    ? 'profile'
    : 'debug';

/// Build flag `--dart-define=GENOTV_DEBUG_LOG=true`: every logger at debug,
/// mpv at verbose, and a full log file per run. Off = behaviour unchanged.
const genotvDebugLog = bool.fromEnvironment('GENOTV_DEBUG_LOG');

/// The viewer's Settings -> Verbose logging switch, mirrored here so engine-level code (mpv's log level)
/// can follow it in release builds. Set by the app composition; read when a player is created.
bool verboseLoggingRuntime = false;

/// True when debug detail is wanted: the build flag or the viewer's switch.
bool get debugLoggingOn => genotvDebugLog || verboseLoggingRuntime;

/// Default version fallback matching `version:` in `app/pubspec.yaml`
/// (single source of truth).
const String defaultGenotvAppVersion = '0.4.5+22';

const String _rawGenotvAppVersion = String.fromEnvironment(
  'GENOTV_APP_VERSION',
  defaultValue: '0.4.5+22',
);

/// Version + build shown in the log file name; override with
/// `--dart-define=GENOTV_APP_VERSION=...` (pubspec `version`).
/// Empty defines fall back to [defaultGenotvAppVersion].
const String genotvAppVersion = _rawGenotvAppVersion == ''
    ? defaultGenotvAppVersion
    : _rawGenotvAppVersion;

/// Default per-file byte cap for debug log runs (independently bounded).
const int defaultDebugLogMaxBytes = 10 * 1024 * 1024;

/// A sink writing one `genotv_<version>_<yyyyMMdd-HHmmss>.log` per run into
/// [directory], debug included, with a header line first.
RotatingFileLogSink debugFileLogSink(
  Directory directory, {
  required String device,
  DateTime? now,
  int maxBytes = defaultDebugLogMaxBytes,
}) {
  final t = (now ?? DateTime.now());
  String two(int v) => v.toString().padLeft(2, '0');
  final stamp =
      '${t.year}${two(t.month)}${two(t.day)}-${two(t.hour)}${two(t.minute)}${two(t.second)}';
  final fileName = 'genotv_${genotvAppVersion}_$stamp.log';
  final sink = RotatingFileLogSink(maxBytes: maxBytes, fileName: fileName);
  try {
    directory.createSync(recursive: true);
    sink.attach(directory, verbose: () => true);
  } on Object catch (error) {
    stderr.writeln('debug log directory unavailable: $error');
  }
  sink.write(LogRecord(
    level: LogLevel.info,
    scope: 'debuglog',
    message: 'app=$genotvAppVersion build=$buildMode GENOTV_DEBUG_LOG=true device=$device '
        'os=${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
    timestamp: t,
  ));
  // A blocked UI isolate writes nothing: the watchdog writes for it.
  unawaited(
    startStallWatchdog(
      '${directory.path}${Platform.pathSeparator}$fileName',
      maxBytes: maxBytes,
    ).catchError((Object _) {}),
  );
  return sink;
}
