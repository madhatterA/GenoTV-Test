import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('logstore'));
  tearDown(() => dir.delete(recursive: true));

  File make(String name, String text, int ageMinutes) {
    final f = File('${dir.path}/$name')..writeAsStringSync(text);
    f.setLastModifiedSync(DateTime(2026, 1, 1).add(Duration(minutes: ageMinutes)));
    return f;
  }

  test('files are listed oldest first and only .log files count', () {
    make('b.log', 'x', 2);
    make('a.log', 'x', 1);
    make('other.txt', 'x', 0);
    expect(LogStore(dir).files().map((f) => f.uri.pathSegments.last), ['a.log', 'b.log']);
  });

  test('tail returns the last N lines across files, oldest first', () async {
    make('a.log', List.generate(300, (i) => 'a$i').join('\n'), 1);
    make('b.log', List.generate(300, (i) => 'b$i').join('\n'), 2);
    final tail = await LogStore(dir).tail(lines: 500);
    expect(tail.length, 500);
    expect(tail.first, 'a100');
    expect(tail.last, 'b299');
  });

  test('over the cap: the oldest files go first, the newest stay', () async {
    make('old.log', '0' * 400, 1);
    make('mid.log', '1' * 400, 2);
    make('new.log', '2' * 400, 3);
    final store = LogStore(dir, maxTotalBytes: 900);
    final removed = await store.trim();
    expect(removed, 400);
    expect(store.files().map((f) => f.uri.pathSegments.last), ['mid.log', 'new.log']);
  });

  test('under the cap nothing is touched', () async {
    make('a.log', 'x' * 100, 1);
    expect(await LogStore(dir, maxTotalBytes: 1000).trim(), 0);
    expect(LogStore(dir).files().length, 1);
  });

  test('one file over the cap keeps its newest lines, whole lines only', () async {
    final lines = List.generate(100, (i) => 'line-${i.toString().padLeft(3, '0')}');
    make('only.log', lines.join('\n'), 1);
    await LogStore(dir, maxTotalBytes: 200).trim();
    final kept = File('${dir.path}/only.log').readAsStringSync().split('\n');
    expect(kept.last, 'line-099');
    expect(kept.first, startsWith('line-'));
    expect(kept.length, lessThan(100));
    expect(File('${dir.path}/only.log').lengthSync(), lessThanOrEqualTo(200));
  });

  test('the default cap is 30 MB', () {
    expect(LogStore(dir).maxTotalBytes, 30 * 1024 * 1024);
  });

  test('clear deletes every log and nothing else', () async {
    make('a.log', 'x', 1);
    make('b.log', 'x', 2);
    make('keep.json', '{}', 3);
    await LogStore(dir).clear();
    expect(LogStore(dir).files(), isEmpty);
    expect(File('${dir.path}/keep.json').existsSync(), isTrue);
  });
}
