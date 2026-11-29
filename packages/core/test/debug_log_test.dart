import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('debug file sink writes genotv_<version>_<stamp>.log with header and debug lines', () async {
    final dir = Directory.systemTemp.createTempSync('genotv_log');
    addTearDown(() => dir.deleteSync(recursive: true));
    final sink = debugFileLogSink(dir, device: 'TestBox abi=armeabi-v7a', now: DateTime(2026, 10, 12, 9, 8, 7));
    ConsoleLogger(sink: sink.write).scoped('x').debug('hello');
    await sink.flush();
    final files = dir.listSync().whereType<File>().toList();
    expect(files, hasLength(1));
    expect(files.single.uri.pathSegments.last, matches(r'^genotv_.+_20261012-090807\.log$'));
    final lines = files.single.readAsLinesSync();
    expect(lines.first, contains('TestBox abi=armeabi-v7a'));
    expect(lines.last, matches(r'^\S+ DEBUG app\.x: hello$'));
  });
}
