import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:ui/ui.dart' show DownloadItem, DownloadKeep;

import 'stream_cache_key.dart';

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
        ),
      );
    } on Object catch (error, stack) {
      // One unreadable entry must not hide the rest.
      logger?.warn('Stored stream could not be read: ${row.cacheKey}', error: error, stack: stack);
    }
  }
  return items;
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
}) async {
  if (await streamSource.deleteCached(item.sourceKey) == null) return playingMessage;
  await library.delete(item.cacheKey);
  return null;
}

/// Deletes every stored stream that is not playing now. Returns [playingMessage] when some had to stay.
Future<String?> deleteAllDownloads({
  required StreamLibraryRepository library,
  required StreamSource streamSource,
  required String playingMessage,
}) async {
  var kept = 0;
  for (final row in await library.all()) {
    if (await streamSource.deleteCached(row.sourceKey) == null) {
      kept++;
    } else {
      await library.delete(row.cacheKey);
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
