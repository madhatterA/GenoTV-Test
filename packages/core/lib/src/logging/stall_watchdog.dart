import 'dart:async';
import 'dart:io';
import 'dart:isolate';

SendPort? _watchdog;

/// Names the synchronous native call (mpv, aria2, libtorrent) the UI isolate
/// is about to make, so a stall can be pinned on it. A no-op until
/// [startStallWatchdog] ran.
void markNative(String call) => _watchdog?.send(call);

/// Starts a background isolate that appends a `stall` line to [logPath] when
/// the UI isolate misses its heartbeat for more than [limit], naming the last
/// native call it began. A blocked UI isolate cannot log for itself (Windows
/// froze for 7 minutes with a silent log, 2026-11-09 APP-02).
Future<void> startStallWatchdog(
  String logPath, {
  Duration limit = const Duration(seconds: 2),
  int maxBytes = 10 * 1024 * 1024,
}) async {
  if (_watchdog != null) return;
  final ready = ReceivePort();
  await Isolate.spawn(_watch, (
    ready.sendPort,
    logPath,
    limit.inMilliseconds,
    maxBytes,
  ), debugName: 'stall-watchdog');
  final port = await ready.first as SendPort;
  _watchdog = port;
  Timer.periodic(
    const Duration(milliseconds: 250),
    (_) => port.send(null),
  );
}

void _watch((SendPort, String, int, int) args) {
  final (reply, logPath, limitMs, maxBytes) = args;
  final inbox = ReceivePort();
  reply.send(inbox.sendPort);
  RandomAccessFile? out;
  try {
    out = File(logPath).openSync(mode: FileMode.append);
  } on Object {
    out = null;
  }
  void write(String message) {
    final handle = out;
    if (handle == null || maxBytes <= 0) return;
    try {
      // Windows' append mode positions at the end only once, at open; the app's logger keeps growing the file.
      final len = handle.lengthSync();
      if (len >= maxBytes) return;
      final line = '${DateTime.now().toIso8601String()} WARN stall: $message\n';
      if (len + line.length > maxBytes) return;
      handle
        ..setPositionSync(len)
        ..writeStringSync(line)
        ..flushSync();
    } on Object {
      // Log write failure in the watchdog must never crash the isolate or playback.
    }
  }

  var lastBeat = DateTime.now();
  var call = 'none';
  var callAt = DateTime.now();
  var reported = 0;
  inbox.listen((message) {
    final now = DateTime.now();
    if (reported > 0) {
      write(
        'UI isolate ran again after ${now.difference(lastBeat).inMilliseconds} ms (last native call: $call)',
      );
      reported = 0;
    }
    lastBeat = now;
    if (message is String) {
      call = message;
      callAt = now;
    }
  });
  Timer.periodic(const Duration(milliseconds: 250), (_) {
    final blocked = DateTime.now().difference(lastBeat).inMilliseconds;
    // First report after the limit, then every 10 s while still blocked.
    if (blocked < limitMs + reported * 10000) return;
    reported++;
    write(
      'UI isolate blocked for $blocked ms; last native call begun: $call '
      '(${DateTime.now().difference(callAt).inMilliseconds} ms ago)',
    );
  });
}
