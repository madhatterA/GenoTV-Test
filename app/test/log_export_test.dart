import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/log_export.dart';

void main() {
  late Directory dir;
  late LogStore store;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('exp');
    File('${dir.path}/a.log')
      ..writeAsStringSync('first\n')
      ..setLastModifiedSync(DateTime(2026, 1, 1));
    File('${dir.path}/b.log')
      ..writeAsStringSync('second\n')
      ..setLastModifiedSync(DateTime(2026, 1, 2));
    store = LogStore(dir);
  });
  tearDown(() => dir.delete(recursive: true));

  final when = DateTime(2026, 11, 2, 9, 5, 7);
  const info = 'os: test\nappVersion: 0.2.1+3';
  const expected = 'first\nsecond\n\n=== Device info ===\nos: test\nappVersion: 0.2.1+3\n';

  test('file name: genotv_log_<version>_<timestamp>.txt', () {
    expect(logFileName('0.2.1+3', when), 'genotv_log_0.2.1-3_20261102-090507.txt');
  });

  test('content: logs oldest first, then the device block', () async {
    expect(await logFileText(store, info), expected);
  });

  test('macOS/Linux save to the real Desktop, even from a sandbox container', () async {
    final home = await Directory.systemTemp.createTemp('home');
    addTearDown(() => home.delete(recursive: true));
    final container = '${home.path}/Library/Containers/com.x/Data';
    final path = await saveLogs(store, info, version: '0.2.1+3', now: when, os: 'macos', home: container);
    expect(path, '${home.path}/Desktop/genotv_log_0.2.1-3_20261102-090507.txt');
    expect(File(path).readAsStringSync(), expected);
  });

  test('iOS saves to the app Documents folder', () async {
    final docs = await Directory.systemTemp.createTemp('docs');
    addTearDown(() => docs.delete(recursive: true));
    final path = await saveLogs(store, info, version: '0.2.1+3', now: when, os: 'ios', documents: () async => docs);
    expect(path, '${docs.path}/genotv_log_0.2.1-3_20261102-090507.txt');
    expect(File(path).readAsStringSync(), expected);
  });

  test('Android hands name and text to the Downloads slot and returns its path', () async {
    String? gotName;
    String? gotText;
    final path = await saveLogs(
      store,
      info,
      version: '0.2.1+3',
      now: when,
      os: 'android',
      saveToDownloads: (name, text) async {
        gotName = name;
        gotText = text;
        return 'Download/$name';
      },
    );
    expect(gotName, 'genotv_log_0.2.1-3_20261102-090507.txt');
    expect(gotText, expected);
    expect(path, 'Download/$gotName');
  });

  test('realHome leaves a normal home alone', () {
    expect(realHome('/Users/fixture_user'), '/Users/fixture_user');
    expect(realHome('/Users/fixture_user/Library/Containers/x/Data'), '/Users/fixture_user');
  });

  test('logPlaceName uses the file browser words per OS', () {
    expect(logPlaceName('/var/x/a.txt', os: 'ios'), 'Files \u2192 On My iPhone \u2192 GenoTV');
    expect(logPlaceName('/storage/emulated/0/Download/a.txt', os: 'android'), 'Downloads/a.txt');
    expect(logPlaceName('/Users/fixture_user2/Desktop/a.txt', os: 'macos'), '/Users/fixture_user2/Desktop/a.txt');
  });
}
