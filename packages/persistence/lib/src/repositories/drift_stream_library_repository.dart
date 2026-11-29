import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:drift/drift.dart' show OrderingTerm, Value;

import '../database/app_database.dart';

/// The Downloads page's list. Like the other repositories, a drift error becomes a logged [PersistenceFailure]:
/// a failed write loses one row, a failed read lists nothing.
class DriftStreamLibraryRepository implements StreamLibraryRepository {
  DriftStreamLibraryRepository(this._db, AppLogger logger)
      : _logger = logger.scoped('persistence.stream_library');

  final AppDatabase _db;
  final AppLogger _logger;

  @override
  Future<void> upsert(StreamLibraryEntry entry) async {
    try {
      await _db.into(_db.streamLibrary).insertOnConflictUpdate(
            StreamLibraryCompanion.insert(
              cacheKey: entry.cacheKey,
              mediaId: entry.mediaId,
              title: entry.title,
              season: Value(entry.season),
              episode: Value(entry.episode),
              artworkUrl: Value(entry.artworkUrl),
              providerId: Value(entry.providerId),
              providerName: Value(entry.providerName),
              streamLabel: Value(entry.streamLabel),
              sourceKey: entry.sourceKey,
              updatedAt: entry.updatedAt.toUtc().millisecondsSinceEpoch,
            ),
          );
    } catch (e, stack) {
      _logger.failure(PersistenceFailure.writeFailed(cause: e, stack: stack));
    }
  }

  @override
  Future<void> delete(String cacheKey) async {
    try {
      await (_db.delete(_db.streamLibrary)..where((t) => t.cacheKey.equals(cacheKey))).go();
    } catch (e, stack) {
      _logger.failure(PersistenceFailure.writeFailed(cause: e, stack: stack));
    }
  }

  @override
  Future<List<StreamLibraryEntry>> all() async {
    try {
      final rows = await (_db.select(_db.streamLibrary)
            ..orderBy([(t) => OrderingTerm.desc(t.updatedAt)]))
          .get();
      return [
        for (final r in rows)
          StreamLibraryEntry(
            cacheKey: r.cacheKey,
            mediaId: r.mediaId,
            title: r.title,
            season: r.season,
            episode: r.episode,
            artworkUrl: r.artworkUrl,
            providerId: r.providerId,
            providerName: r.providerName,
            streamLabel: r.streamLabel,
            sourceKey: r.sourceKey,
            updatedAt: DateTime.fromMillisecondsSinceEpoch(r.updatedAt, isUtc: true),
          ),
      ];
    } catch (e, stack) {
      _logger.failure(PersistenceFailure.openFailed(cause: e, stack: stack));
      return const <StreamLibraryEntry>[];
    }
  }
}

StreamLibraryRepository createStreamLibraryRepository(AppDatabase db, AppLogger logger) =>
    DriftStreamLibraryRepository(db, logger);
