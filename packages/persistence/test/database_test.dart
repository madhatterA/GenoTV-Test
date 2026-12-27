import 'dart:io';

import 'package:drift/drift.dart' show Uint8List, Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:persistence/src/database/app_database.dart';

void main() {
  late Directory tempDir;
  late AppDatabase database;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('persistence_db_test_');
    database = AppDatabase(NativeDatabase(File('${tempDir.path}/test.db')));
  });

  tearDown(() async {
    await database.close();
    tempDir.deleteSync(recursive: true);
  });

  test('opens in a temp directory and creates all five tables', () async {
    final tables = await database
        .customSelect(
          "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
        )
        .get();
    final names = tables.map((row) => row.data['name'] as String).toSet();

    expect(
      names,
      containsAll(<String>[
        'playback_progress',
        'favourites',
        'next_up',
        'download_records',
        'torrent_resume',
      ]),
    );
  });

  test('schemaVersion is 3', () {
    // Bumped from 1 in Chapter 04 Phase 03 (migrations-and-durability).
    expect(database.schemaVersion, 3);
  });

  test('a UTC timestamp written and read back is the same instant across a timezone change',
      () async {
    final local = DateTime(2024, 6, 15, 10, 30);
    final utcMs = local.toUtc().millisecondsSinceEpoch;

    await database
        .into(database.favourites)
        .insert(FavouritesCompanion.insert(mediaId: 'movie-1', addedAt: utcMs));
    final row = await (database.select(database.favourites)
          ..where((t) => t.mediaId.equals('movie-1')))
        .getSingle();

    final readBack = DateTime.fromMillisecondsSinceEpoch(row.addedAt, isUtc: true);
    expect(readBack.isUtc, isTrue);
    expect(readBack.millisecondsSinceEpoch, local.millisecondsSinceEpoch);
  });

  test('WAL is enabled', () async {
    final result = await database.customSelect('PRAGMA journal_mode').getSingle();
    expect((result.data['journal_mode'] as String).toLowerCase(), 'wal');
  });

  test('opening the same file twice from two connections does not deadlock within the busy '
      'timeout', () async {
    final path = '${tempDir.path}/shared.db';
    final dbA = AppDatabase(NativeDatabase(File(path)));
    final dbB = AppDatabase(NativeDatabase(File(path)));

    await dbA.customSelect('SELECT 1').getSingle();
    await dbB.customSelect('SELECT 1').getSingle();

    await dbA.close();
    await dbB.close();
  });

  test('runIdleMaintenance prunes only stale orphan cache rows and keeps user tables', () async {
    final now = DateTime.utc(2026, 12, 20);
    final oldMs = now.subtract(const Duration(days: 45)).millisecondsSinceEpoch;
    final freshMs = now.subtract(const Duration(days: 5)).millisecondsSinceEpoch;

    await database.into(database.favourites).insert(
          FavouritesCompanion.insert(mediaId: 'fav-1', addedAt: oldMs),
        );
    await database.into(database.playbackProgress).insert(
          PlaybackProgressCompanion.insert(
            mediaId: 'movie-1',
            positionMs: 1000,
            durationMs: 2000,
            updatedAt: oldMs,
            completed: false,
            lastPlayedSourceKey: const Value('active-source'),
          ),
        );
    await database.into(database.streamLibrary).insert(
          StreamLibraryCompanion.insert(
            cacheKey: 'cache-1',
            mediaId: 'movie-2',
            title: 'Referenced',
            sourceKey: 'library-source-deadbeef',
            updatedAt: oldMs,
          ),
        );
    await database.into(database.downloadRecords).insert(
          DownloadRecordsCompanion.insert(
            sourceKey: 'orphan-old',
            kind: 'http',
            lastUsedAt: oldMs,
          ),
        );
    await database.into(database.downloadRecords).insert(
          DownloadRecordsCompanion.insert(
            sourceKey: 'orphan-fresh',
            kind: 'http',
            lastUsedAt: freshMs,
          ),
        );
    await database.into(database.downloadRecords).insert(
          DownloadRecordsCompanion.insert(
            sourceKey: 'active-source',
            kind: 'http',
            lastUsedAt: oldMs,
          ),
        );
    await database.into(database.downloadRecords).insert(
          DownloadRecordsCompanion.insert(
            sourceKey: 'library-source-deadbeef',
            kind: 'http',
            lastUsedAt: oldMs,
          ),
        );
    await database.into(database.torrentResume).insert(
          TorrentResumeCompanion.insert(
            infoHash: '0123456789abcdef',
            data: Uint8List.fromList([1, 2, 3]),
            updatedAt: oldMs,
          ),
        );
    await database.into(database.torrentResume).insert(
          TorrentResumeCompanion.insert(
            infoHash: 'deadbeef',
            data: Uint8List.fromList([4, 5, 6]),
            updatedAt: oldMs,
          ),
        );

    final deleted = await runIdleMaintenance(database, now: () => now);
    expect(deleted, 2); // orphan-old + 0123456789abcdef

    final downloads = await database.select(database.downloadRecords).get();
    expect(
      downloads.map((r) => r.sourceKey).toSet(),
      {'orphan-fresh', 'active-source', 'library-source-deadbeef'},
    );
    final resumes = await database.select(database.torrentResume).get();
    expect(resumes.map((r) => r.infoHash).toList(), ['deadbeef']);
    expect(await database.select(database.favourites).get(), hasLength(1));
    expect(await database.select(database.playbackProgress).get(), hasLength(1));
  });
}
