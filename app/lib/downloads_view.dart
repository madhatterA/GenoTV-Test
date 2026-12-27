import 'dart:convert';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:ui/ui.dart' show DownloadItem, DownloadKeep;

import 'stream_cache_key.dart';

/// Reads the user's configured download retention policy from [values].
DownloadRetention downloadRetentionFor(SettingsValues values) =>
    DownloadRetention.fromSetting(
      values.read<String>(settingById('downloads.retention')),
    );

/// Persists completed kept download keys and their UTC completion timestamps
/// in [SettingsStore] so cache LRU eviction protects them and retention sweeps
/// delete only entries older than the user's configured retention period.
class KeptDownloadsStore {
  KeptDownloadsStore(this._store, {this._logger});

  static const String storageKey = 'downloads.kept.v1';

  final SettingsStore _store;
  final AppLogger? _logger;
  final Map<String, ({String cacheKey, DateTime completedAt})> _entries = {};

  /// Loads persisted entries from [_store]. Call once after `_store.load()`.
  void load() {
    _entries.clear();
    final raw = _store.read(storageKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      for (final entry in decoded.entries) {
        final value = entry.value;
        if (entry.key is! String || value is! Map) continue;
        final cacheKey = value['cacheKey'];
        final completedRaw = value['completedAt'];
        final completedAt = completedRaw is String
            ? DateTime.tryParse(completedRaw)?.toUtc()
            : null;
        if (cacheKey is String && completedAt != null) {
          _entries[entry.key as String] = (
            cacheKey: cacheKey,
            completedAt: completedAt,
          );
        }
      }
    } on FormatException catch (error, stack) {
      _logger?.warn(
        'Could not parse kept downloads store; resetting',
        error: error,
        stack: stack,
      );
    }
  }

  /// Source keys of completed kept downloads protected from cache eviction.
  Set<String> get keys => Set<String>.unmodifiable(_entries.keys);

  /// UTC completion timestamp of [sourceKey], or null if not marked completed.
  DateTime? completedAtOf(String sourceKey) => _entries[sourceKey]?.completedAt;

  Future<void> markCompleted(
    String sourceKey,
    String cacheKey, {
    DateTime? at,
  }) async {
    _entries[sourceKey] = (
      cacheKey: cacheKey,
      completedAt: (at ?? DateTime.now().toUtc()).toUtc(),
    );
    await _persist();
  }

  Future<void> remove(String sourceKey) async {
    if (_entries.remove(sourceKey) != null) {
      await _persist();
    }
  }

  Future<void> _persist() async {
    final encoded = <String, Map<String, String>>{
      for (final entry in _entries.entries)
        entry.key: {
          'cacheKey': entry.value.cacheKey,
          'completedAt': entry.value.completedAt.toIso8601String(),
        },
    };
    await _store.write(storageKey, jsonEncode(encoded));
  }
}

/// The Downloads page's rows: every remembered stream that still has bytes on disk, newest first.
Future<List<DownloadItem>> loadDownloads({
  required StreamLibraryRepository library,
  required StreamSource streamSource,
  AppLogger? logger,
}) async {
  final items = <DownloadItem>[];
  final keeping = streamSource.keeping;
  for (final row in await library.all()) {
    try {
      final kept = keeping[row.sourceKey];
      final stored = await streamSource.cachedBytes(row.sourceKey);
      // The kept download knows its progress before the saved coverage catches up.
      final bytes = kept == null
          ? stored
          : (have: kept.have > stored.have ? kept.have : stored.have, total: stored.total ?? kept.total);
      if (bytes.have <= 0 && kept == null) continue;
      items.add(
        DownloadItem(
          id: row.mediaId,
          title: row.title,
          kind: row.mediaId.startsWith('tmdb:movie:') ? MediaKind.movie : MediaKind.episode,
          season: row.season,
          episode: row.episode,
          artwork: row.artworkUrl == null ? null : Uri.tryParse(row.artworkUrl!),
          providerName: row.providerName,
          streamLabel: row.streamLabel,
          cacheKey: row.cacheKey,
          sourceKey: row.sourceKey,
          providerId: row.providerId,
          keep: kept == null
              ? DownloadKeep.none
              : kept.paused
              ? DownloadKeep.paused
              : DownloadKeep.downloading,
          have: bytes.have,
          total: bytes.total,
          bytesPerSecond: kept?.bytesPerSecond ?? 0,
          error: kept?.error,
        ),
      );
    } on Object catch (error, stack) {
      // One unreadable entry must not hide the rest.
      logger?.warn('Stored stream could not be read: ${row.cacheKey}', error: error, stack: stack);
    }
  }
  return items;
}

/// Detects downloaded files deleted externally (Finder, Explorer, file manager)
/// and clears their stale database/kept-download entries. Active kept downloads
/// and currently playing streams are left untouched. Returns removed row count.
Future<int> reconcileDownloads({
  required StreamLibraryRepository library,
  required StreamSource streamSource,
  KeptDownloadsStore? keptStore,
  AppLogger? logger,
}) async {
  var removed = 0;
  final keeping = streamSource.keeping;
  for (final row in await library.all()) {
    if (keeping.containsKey(row.sourceKey)) continue;
    try {
      final bytes = await streamSource.cachedBytes(row.sourceKey);
      if (bytes.have > 0) continue;
      if (await streamSource.deleteCached(row.sourceKey) == null) continue;
      await library.delete(row.cacheKey);
      await keptStore?.remove(row.sourceKey);
      removed++;
      logger?.info(
        'Reconciled missing download file: ${row.cacheKey} (${row.sourceKey})',
      );
    } on Object catch (error, stack) {
      logger?.warn(
        'Could not reconcile download ${row.cacheKey}',
        error: error,
        stack: stack,
      );
    }
  }
  return removed;
}

/// Deletes completed kept downloads older than [retention]. Skips deletion
/// completely when [retention] is [DownloadRetention.indefinite]. Returns the
/// number of expired downloads removed.
Future<int> sweepExpiredDownloads({
  required StreamLibraryRepository library,
  required StreamSource streamSource,
  required KeptDownloadsStore keptStore,
  required DownloadRetention retention,
  DateTime? now,
  AppLogger? logger,
}) async {
  if (retention.duration == null) return 0;
  var removed = 0;
  final keeping = streamSource.keeping;
  for (final row in await library.all()) {
    if (keeping.containsKey(row.sourceKey)) continue;
    try {
      DateTime? savedAt = keptStore.completedAtOf(row.sourceKey);
      if (savedAt == null) {
        final bytes = await streamSource.cachedBytes(row.sourceKey);
        if (bytes.total != null &&
            bytes.total! > 0 &&
            bytes.have >= bytes.total!) {
          savedAt = row.updatedAt;
        }
      }
      if (savedAt == null || !retention.isExpired(savedAt, now: now)) continue;
      if (await streamSource.deleteCached(row.sourceKey) == null) continue;
      await library.delete(row.cacheKey);
      await keptStore.remove(row.sourceKey);
      removed++;
      logger?.info(
        'Auto-deleted expired download (${retention.settingValue}): ${row.cacheKey}',
      );
    } on Object catch (error, stack) {
      logger?.warn(
        'Could not sweep expired download ${row.cacheKey}',
        error: error,
        stack: stack,
      );
    }
  }
  return removed;
}

final _episodeSuffix = RegExp(r':s\d+e\d+$');

/// The title a Downloads row opens: an episode opens its series.
MediaItem downloadTitle(DownloadItem item) => MediaItem(
  id: item.id.replaceFirst(_episodeSuffix, ''),
  title: item.title,
  kind: item.kind,
  artwork: item.artwork,
);

/// Deletes one stored stream: its bytes, partial files and saved state, then its Downloads row. Returns
/// [playingMessage] (and deletes nothing) when the stream is playing now.
Future<String?> deleteDownload({
  required DownloadItem item,
  required StreamLibraryRepository library,
  required StreamSource streamSource,
  required String playingMessage,
  KeptDownloadsStore? keptStore,
}) async {
  if (await streamSource.deleteCached(item.sourceKey) == null) return playingMessage;
  await library.delete(item.cacheKey);
  await keptStore?.remove(item.sourceKey);
  return null;
}

/// Deletes every stored stream that is not playing now. Returns [playingMessage] when some had to stay.
Future<String?> deleteAllDownloads({
  required StreamLibraryRepository library,
  required StreamSource streamSource,
  required String playingMessage,
  KeptDownloadsStore? keptStore,
}) async {
  var kept = 0;
  for (final row in await library.all()) {
    if (await streamSource.deleteCached(row.sourceKey) == null) {
      kept++;
    } else {
      await library.delete(row.cacheKey);
      await keptStore?.remove(row.sourceKey);
    }
  }
  return kept == 0 ? null : playingMessage;
}

/// The stream a Downloads row stands for, found again: [mediaOf] gives the title (an episode for a series
/// row), [provider] is asked for its streams and the one whose cache key matches the row is returned, so the
/// bytes already on disk are reused. Null when the provider no longer offers it.
Future<({MediaItem media, SourceSpec spec})?> resolveDownloadStream({
  required DownloadItem item,
  required SourceProvider provider,
  required Future<MediaItem> Function(DownloadItem item) mediaOf,
}) async {
  final providerId = item.providerId;
  if (providerId == null) return null;
  final media = await mediaOf(item);
  for (final spec in await provider.resolve(media)) {
    final keyed = withStreamCacheKey(spec, providerId, media);
    if ((keyed.cacheKey ?? deriveSourceKey(keyed)) == item.cacheKey) {
      return (media: media, spec: keyed);
    }
  }
  return null;
}
