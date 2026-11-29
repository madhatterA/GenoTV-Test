import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  late MemoryLogger log;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('json_disk_cache_');
    log = MemoryLogger();
  });

  JsonDiskCache make(int max) => JsonDiskCache(dir, log, maxBytes: max);
  List<File> files() =>
      dir.listSync().whereType<File>().where((f) => f.path.endsWith('.gz')).toList();

  test('round trip with save time, miss for unknown key', () async {
    final cache = make(1 << 20);
    expect(await cache.read('a'), isNull);
    await cache.write('a', {
      'x': [1, 2],
    });
    final hit = (await cache.read('a'))!;
    expect(hit.json, {
      'x': [1, 2],
    });
    expect(DateTime.now().difference(hit.savedAt).inSeconds, lessThan(5));
  });

  test('limit removes the oldest first', () async {
    final probe = make(1 << 20);
    await probe.write('k0', 'x' * 400);
    final size = files().single.lengthSync();
    // room for two files; the third write must drop the oldest
    final cache = make(size * 2 + 10);
    final old = DateTime.now().subtract(const Duration(hours: 2));
    final f0 = files().single..setLastModifiedSync(old);
    expect(f0.existsSync(), isTrue);
    await cache.write('k1', 'y' * 400);
    await cache.write('k2', 'z' * 400);
    expect(await cache.read('k0'), isNull);
    expect(await cache.read('k1'), isNotNull);
    expect(await cache.read('k2'), isNotNull);
    expect(files().length, 2);
  });

  test('corrupt file is a miss, deleted, warned', () async {
    final cache = make(1 << 20);
    await cache.write('a', 1);
    files().single.writeAsBytesSync([1, 2, 3]);
    expect(await cache.read('a'), isNull);
    expect(files(), isEmpty);
    expect(log.records.where((r) => r.level == LogLevel.warn), isNotEmpty);
  });

  test('two writers of one key leave one valid file', () async {
    final cache = make(1 << 20);
    await Future.wait([cache.write('a', 'one'), cache.write('a', 'two')]);
    expect(['one', 'two'], contains((await cache.read('a'))!.json));
    expect(files().length, 1);
    expect(dir.listSync().length, 1); // no temp left behind
  });

  test('bytes counts the files; clear deletes them all and reports the size', () async {
    final cache = make(1 << 20);
    await cache.write('a', 'x' * 300);
    await cache.write('b', 'y' * 300);
    final size = files().fold<int>(0, (n, f) => n + f.lengthSync());
    expect(await cache.bytes(), size);
    expect(await cache.clear(), size);
    expect(files(), isEmpty);
    expect(await cache.bytes(), 0);
    expect(await cache.read('a'), isNull);
    await cache.write('c', 1); // still usable after Clear
    expect((await cache.read('c'))!.json, 1);
  });
}
