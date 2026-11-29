import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory directory;
  setUp(() => directory = Directory.systemTemp.createTempSync('p09-crash-'));
  tearDown(() => directory.deleteSync(recursive: true));

  test(
    'capture persists error and stack before yielding, restart consumes notice',
    () {
      final log = CrashLog(directory);
      expect(log.previousCrash, isFalse);
      log.capture(
        'dart',
        StateError('forced Dart crash'),
        StackTrace.fromString('forced.dart:42'),
      );
      expect(log.readLogs(), contains('forced Dart crash'));
      expect(log.readLogs(), contains('forced.dart:42'));
      expect(CrashLog(directory).previousCrash, isTrue);
      expect(CrashLog(directory).previousCrash, isFalse);
    },
  );

  test('rotation caps UTF-8 bytes including oversized individual records', () {
    final log = CrashLog(directory, maxBytes: 256);
    for (var i = 0; i < 8; i++) {
      log.capture(
        'dart',
        '$i ${List.filled(300, 'خرابی').join()}',
        StackTrace.fromString('stack'),
      );
    }
    for (final name in ['crash.log', 'crash.1.log']) {
      final file = File('${directory.path}/$name');
      expect(file.lengthSync(), lessThanOrEqualTo(256));
      expect(file.readAsStringSync(), contains('ERROR'));
    }
    expect(log.readLogs(), contains('7 '));
  });

  test(
    'native pending imports once with original stack and retains export',
    () {
      File('${directory.path}/native.pending')
          .writeAsStringSync('signal=6\nstack:\n0x1234\n');
      final log = CrashLog(directory);
      expect(log.previousCrash, isTrue);
      expect(log.readLogs(), contains('signal=6'));
      expect(log.readLogs(), contains('0x1234'));
      expect(File('${directory.path}/native.pending').existsSync(), isFalse);
      expect(CrashLog(directory).previousCrash, isFalse);
    },
  );

  test('empty native record does not invent a crash', () {
    File('${directory.path}/native.pending').writeAsStringSync('');
    expect(CrashLog(directory).previousCrash, isFalse);
  });

  test('failed native import preserves pending evidence', () {
    final pending = File('${directory.path}/native.pending')
      ..writeAsStringSync('signal=6\nstack:\n0x1234\n');
    Directory('${directory.path}/crash.log').createSync();
    expect(() => CrashLog(directory), throwsA(isA<FileSystemException>()));
    expect(pending.readAsStringSync(), contains('signal=6'));
  });
}
