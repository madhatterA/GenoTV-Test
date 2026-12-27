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
    expect(
      dir.listSync().where((e) => e.path.endsWith('.tmp')),
      isEmpty,
    ); // no temp left behind
    expect(File('${dir.path}/index.json').existsSync(), isTrue);
  });

  test('preloadKeys hydrates requested keys in one batch and skips misses', () async {
    final writer = make(1 << 20);
    await writer.write('home:trending', {'items': [1, 2, 3]});
    await writer.write('home:popular', {'items': [4, 5]});
    await writer.write('other:key', {'ignored': true});

    final reader = make(1 << 20);
    final preloaded = await reader.preloadKeys([
      'home:trending',
      'home:popular',
      'home:missing',
    ]);
    expect(preloaded.keys, unorderedEquals(['home:trending', 'home:popular']));
    expect(preloaded['home:trending']!.json, {'items': [1, 2, 3]});
    expect(preloaded['home:popular']!.json, {'items': [4, 5]});
    expect(
      DateTime.now().difference(preloaded['home:trending']!.savedAt).inSeconds,
      lessThan(5),
    );
  });

  test('corrupt index.json manifest recovers automatically by rebuilding', () async {
    final writer = make(1 << 20);
    await writer.write('home:trending', {'ok': 1});
    await writer.write('home:popular', {'ok': 2});

    final indexFile = File('${dir.path}/index.json');
    indexFile.writeAsStringSync('{not valid json!!!');

    final reader = make(1 << 20);
    final preloaded = await reader.preloadKeys(['home:trending', 'home:popular']);
    expect(preloaded.keys, unorderedEquals(['home:trending', 'home:popular']));
    expect(preloaded['home:trending']!.json, {'ok': 1});
    expect(preloaded['home:popular']!.json, {'ok': 2});
    expect(log.records.where((r) => r.level == LogLevel.warn), isNotEmpty);

    // Rebuilt manifest is valid on subsequent cold reader.
    final reader2 = make(1 << 20);
    final preloaded2 = await reader2.preloadKeys(['home:trending']);
    expect(preloaded2['home:trending']!.json, {'ok': 1});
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
