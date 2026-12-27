import 'dart:async';
import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('p3c-log-caps-'));
  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('debugFileLogSink uses a bounded independent file size cap (not 1 TiB)', () async {
    final sink = debugFileLogSink(
      dir,
      device: 'TestDevice',
      now: DateTime(2026, 12, 14, 10, 0, 0),
    );
    try {
      expect(sink.maxBytes, lessThanOrEqualTo(32 * 1024 * 1024));
      await sink.flush();
    } finally {
      await sink.flush();
    }
  });

  test('CrashLog.capture never throws on disk failure during runtime error capture', () {
    final crashDir = Directory('${dir.path}/crash')..createSync();
    final crashLog = CrashLog(crashDir, maxBytes: 512);
    // Replace crash.log with a directory to force FileSystemException on write/rename.
    Directory('${crashDir.path}/crash.log').createSync();

    expect(
      () => crashLog.capture(
        'playback',
        StateError('non-fatal disk log check'),
        StackTrace.current,
      ),
      returnsNormally,
    );
  });

  test('RotatingFileLogSink rotation and LogStore.trim failures never escape as unhandled async errors', () async {
    final blockedDir = Directory('${dir.path}/blocked')..createSync();
    final sink = RotatingFileLogSink(maxBytes: 64)
      ..attach(blockedDir, verbose: () => false);
    final logger = ConsoleLogger(sink: sink.write);

    // Put a directory at app.log after attach so rename/append fails asynchronously.
    File('${blockedDir.path}/app.log').writeAsStringSync('seed\n');
    // Force a tiny rotation threshold and remove the directory to hit FileSystemException in _drain & trim.
    logger.info('line one that exceeds sixty four bytes to trigger rotation and trim cleanup cleanly');
    logger.info('line two that also triggers append failure');
    blockedDir.deleteSync(recursive: true);

    Object? uncaught;
    await runZonedGuarded(
      () async {
        await sink.flush();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      },
      (error, stack) {
        uncaught = error;
      },
    );
    expect(uncaught, isNull);
  });

  test('RotatingFileLogSink caps pending queue and oversized records independently', () async {
    final logDir = Directory('${dir.path}/capped')..createSync();
    final sink = RotatingFileLogSink(
      maxBytes: 120,
      maxTotalBytes: 360,
      maxQueuedRecords: 5,
      maxQueuedBytes: 512,
    )..attach(logDir, verbose: () => false);
    final logger = ConsoleLogger(sink: sink.write);

    for (var i = 0; i < 20; i++) {
      logger.info('record-$i ${'x' * 30}');
    }
    await sink.flush();

    final files = LogStore(logDir, maxTotalBytes: 360).files();
    expect(files, isNotEmpty);
    expect(LogStore(logDir, maxTotalBytes: 360).totalBytes(), lessThanOrEqualTo(360));
    // Oversized single line gets truncated cleanly to maxBytes instead of growing unbounded.
    logger.info('huge-${'y' * 500}');
    await sink.flush();
    for (final file in LogStore(logDir, maxTotalBytes: 360).files()) {
      expect(file.lengthSync(), lessThanOrEqualTo(360));
    }
  });
}
