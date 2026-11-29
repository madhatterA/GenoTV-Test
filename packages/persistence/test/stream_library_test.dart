import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:persistence/persistence.dart';
import 'package:persistence/src/database/app_database.dart';

void main() {
  late AppDatabase db;
  late StreamLibraryRepository repository;

  setUp(() {
    db = AppDatabase(DatabaseConnection(NativeDatabase.memory(), closeStreamsSynchronously: true));
    repository = createStreamLibraryRepository(db, MemoryLogger());
  });
  tearDown(() => db.close());

  StreamLibraryEntry entry(String key, int at, {String title = 'Movie'}) => StreamLibraryEntry(
    cacheKey: key,
    mediaId: 'tmdb:movie:1',
    title: title,
    season: 2,
    episode: 5,
    artworkUrl: 'https://image.tmdb.org/t/p/w780/b.jpg',
    providerId: 'source-a',
    providerName: 'Source A',
    streamLabel: '720p',
    sourceKey: 'httpUrl|key:$key',
    updatedAt: DateTime.fromMillisecondsSinceEpoch(at, isUtc: true),
  );

  test('a row round-trips with every field, newest first', () async {
    await repository.upsert(entry('a', 1000));
    await repository.upsert(entry('b', 2000));
    final all = await repository.all();
    expect(all.map((e) => e.cacheKey), ['b', 'a']);
    expect(all.last, entry('a', 1000));
  });

  test('the same cacheKey replaces its row', () async {
    await repository.upsert(entry('a', 1000));
    await repository.upsert(entry('a', 3000, title: 'Renamed'));
    final all = await repository.all();
    expect(all, hasLength(1));
    expect(all.single.title, 'Renamed');
    expect(all.single.updatedAt.millisecondsSinceEpoch, 3000);
  });

  test('delete removes only its row', () async {
    await repository.upsert(entry('a', 1000));
    await repository.upsert(entry('b', 2000));
    await repository.delete('a');
    await repository.delete('missing');
    expect((await repository.all()).map((e) => e.cacheKey), ['b']);
  });
}
