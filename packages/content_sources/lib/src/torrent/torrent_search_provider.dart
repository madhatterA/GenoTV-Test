// Aggregation ported from PlayTorrioV3 lib/services/scraper/stream_scraper.dart
// (`scrapeAll`) and lib/pages/player/watch_screen.dart (seeder floor, sort),
// commit 39b736f. GPL-3.0; see root NOTICE.md.
import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import '../content_source_failure.dart';
import 'release_text.dart' as text;
import 'torrent_result.dart';

typedef TorrentSearch = Future<List<TorrentResult>> Function(MediaItem item);

class TorrentSearchProvider implements SourceProvider {
  TorrentSearchProvider({required this.searches, required this.logger});

  final List<TorrentSearch> searches;
  final AppLogger logger;

  @override
  String get id => 'torrents';

  @override
  String get displayName => 'Torrents';

  @override
  Future<MediaPage> browse(BrowseQuery query) async =>
      MediaPage(items: const [], hasMore: false);

  @override
  Future<MediaPage> search(String query, {int limit = 50}) async =>
      MediaPage(items: const [], hasMore: false);

  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async {
    final clock = Stopwatch()..start();
    if (item.title.trim().isEmpty) {
      logger.warn(
        'Resolve $id ${item.id}: provider.not_found in ${clock.elapsedMilliseconds} ms',
      );
      throw const ContentSourceFailure.notFound();
    }
    final outcomes = await Future.wait(
      searches.map((search) async {
        try {
          return (results: await search(item), error: null as Object?);
        } on Object catch (error, stack) {
          logger.warn('Torrent search failed', error: error, stack: stack);
          return (results: <TorrentResult>[], error: error);
        }
      }),
    );
    final failures = outcomes.where((o) => o.error != null).toList();
    final seen = <String>{};
    final merged = <TorrentResult>[
      for (final outcome in outcomes)
        for (final result in outcome.results)
          if (result.seeders >= 1 && seen.add(result.infoHash)) result,
    ];
    if (merged.isEmpty && failures.isNotEmpty) {
      final err = failures.first.error!;
      logger.warn(
        'Resolve $id ${item.id}: ${err is ProviderFailure ? err.code : err.runtimeType} in ${clock.elapsedMilliseconds} ms',
      );
      throw err;
    }
    // Stable sort: quality rank desc, then seeders desc.
    merged.sort((a, b) {
      final byQuality = text
          .qualityRank(b.releaseName)
          .compareTo(text.qualityRank(a.releaseName));
      return byQuality != 0 ? byQuality : b.seeders.compareTo(a.seeders);
    });
    final specs = [for (final result in merged) result.toSourceSpec(item)];
    logger.info(
      'Resolved $id ${item.id}: ${specs.length} streams in ${clock.elapsedMilliseconds} ms',
      data: <String, Object?>{
        'provider': id,
        'mediaId': item.id,
        'streams': specs.length,
        'durationMs': clock.elapsedMilliseconds,
        'outcome': specs.isEmpty ? 'not_found' : 'ok',
      },
    );
    return specs;
  }

  @override
  Future<void> dispose() async {}
}
