import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:persistence/persistence.dart';
import 'package:platform_services/platform_services.dart';
import 'package:video_player/storage_mirror.dart';

/// NSUserDefaults stand-in: one string map that survives "purges".
final class _Defaults implements PlatformChannel {
  Map<String, String> stored = {};
  int writes = 0;

  @override
  Future<Object?> invoke(String method, [Object? arguments]) async {
    if (method == PlatformMethods.storageMirrorWrite) {
      stored = Map<String, String>.from((arguments! as Map)['entries'] as Map);
      writes++;
      return {'supported': true};
    }
    return {'entries': stored};
  }

  @override
  Stream<Object?> get events => const Stream.empty();

  @override
  Future<void> dispose() async {}
}

void main() {
  late Directory dir;
  late _Defaults defaults;
  late MemoryLogger logger;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('mirror_test_');
    defaults = _Defaults();
    logger = MemoryLogger();
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('after a Caches purge the settings, sessions and DB rows come back', () async {
    final db = openInMemoryDatabase();
    await db.customStatement("INSERT INTO favourites (media_id, added_at) VALUES ('m1', 5)");
    await db.customStatement(
      "INSERT INTO playback_progress (media_id, position_ms, duration_ms, updated_at, completed) VALUES ('m2', 10, 20, 30, 0)",
    );
    File('${dir.path}/settings.json').writeAsStringSync('{"a":1}');
    File('${dir.path}/.provider-session.json').writeAsStringSync('{"token":"t"}');
    final mirror = StorageMirror(channel: defaults, logger: logger);
    await mirror.snapshot(dir, db);
    expect(defaults.stored.keys, containsAll(['file:settings.json', 'file:.provider-session.json', 'db']));

    // The purge: files gone, database gone.
    for (final f in dir.listSync()) {
      f.deleteSync();
    }
    await db.close();
    final fresh = openInMemoryDatabase();
    final restored = StorageMirror(channel: defaults, logger: logger);
    await restored.restoreFiles(dir);
    await restored.restoreDb(fresh);
    expect(File('${dir.path}/settings.json').readAsStringSync(), '{"a":1}');
    expect(File('${dir.path}/.provider-session.json').readAsStringSync(), '{"token":"t"}');
    final fav = await fresh.customSelect('SELECT media_id FROM favourites').get();
    final prog = await fresh.customSelect('SELECT position_ms FROM playback_progress').get();
    expect(fav.single.data['media_id'], 'm1');
    expect(prog.single.data['position_ms'], 10);
    await fresh.close();
  });

  test('a snapshot over the cap is refused and reported, and the old mirror stays', () async {
    final db = openInMemoryDatabase();
    File('${dir.path}/settings.json').writeAsStringSync('{"a":1}');
    await StorageMirror(channel: defaults, logger: logger).snapshot(dir, db);
    final before = Map<String, String>.from(defaults.stored);
    File('${dir.path}/settings.json').writeAsStringSync('x' * 2000);
    final small = StorageMirror(channel: defaults, logger: logger, capBytes: 1000);
    await small.snapshot(dir, db);
    expect(defaults.stored, before);
    expect(logger.records.any((r) => r.message.contains('exceeds the 1000 cap')), isTrue);
    await db.close();
  });
}
