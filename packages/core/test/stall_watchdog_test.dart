import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a blocked UI isolate is reported with the native call it began', () async {
    final dir = Directory.systemTemp.createTempSync('stall');
    final log = File('${dir.path}/run.log')..writeAsStringSync('first app line\n');
    await startStallWatchdog(log.path, limit: const Duration(milliseconds: 500));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    // Another writer (the app's logger) grows the file after the watchdog opened it: stall lines go after it.
    log.writeAsStringSync('later app line\n', mode: FileMode.append);
    markNative('aria2 addUri');
    sleep(const Duration(milliseconds: 1500)); // the blocking native call
    await Future<void>.delayed(const Duration(milliseconds: 600));
    final text = log.readAsStringSync();
    expect(text, contains('UI isolate blocked for'));
    expect(text, contains('last native call begun: aria2 addUri'));
    expect(text, contains('UI isolate ran again after'));
    final lines = text.split('\n');
    expect(lines[0], 'first app line');
    expect(lines[1], 'later app line');
    expect(lines[2], contains('WARN stall: UI isolate blocked'));
    dir.deleteSync(recursive: true);
  });
}
