import 'dart:async';
import 'dart:convert';
import '../pt_runtime.dart';
import 'package:http/http.dart' as http;
import '../stream_scraper.dart';
import '../models/stream_model.dart';
import 'tmdb_helper.dart';

/// Pure-Dart VidGod Stream Scraper for PlayTorrioHTTP.
///
/// Ported 1-to-1 from Vyla VidGod provider.
/// Leverages multi-worker clusters (Pulsar, Orion, Stellar) and cloud cache.
class VidGodScraper extends StreamScraper {
  @override
  String get name => 'PlayTorrioHTTP';

  static const _origin = 'https://vidgod.space';
  static const _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  static const _servers = [
    {
      'name': 'Pulsar',
      'base': 'https://vidnest-extractor.vividdubbing.workers.dev/api',
      'param': 'prime',
    },
    {
      'name': 'Orion',
      'base': 'https://404-vidnest.lofiserver.workers.dev/api',
      'param': 'gama',
    },
    {
      'name': 'Stellar',
      'base': 'https://404-vidnest.lofiserver.workers.dev/api',
      'param': 'sigma',
    },
  ];

  Future<Map<String, dynamic>?> _fetchFromWorker(
    http.Client client,
    Map<String, String> srv,
    String type,
    int tmdbId,
    int? season,
    int? episode,
  ) async {
    try {
      final base = srv['base']!;
      final param = srv['param']!;

      final endpoint = type == 'movie'
          ? '$base/movie/$tmdbId?server=$param'
          : '$base/tv/$tmdbId/${season ?? 1}/${episode ?? 1}?server=$param';

      final res = await client.get(
        Uri.parse(endpoint),
        headers: {
          'Accept': 'application/json',
          'Origin': _origin,
          'Referer': '$_origin/',
          'User-Agent': _ua,
        },
      ).timeout(const Duration(seconds: 8));

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        if (data is Map && data['streams'] is List && (data['streams'] as List).isNotEmpty) {
          return Map<String, dynamic>.from(data);
        }
      }
    } catch (e) { debugPrint('vidgod: ignored error: $e'); }
    return null;
  }

  @override
  Stream<StreamSource> scrapeStream({
    required String type,
    required String title,
    int? year,
    int? season,
    int? episode,
    String? imdbId,
  }) async* {
    final isTv = (type == 'tv' || type == 'series');
    final mediaType = isTv ? 'tv' : 'movie';

    try {
      final tmdbId = await TmdbHelper.resolveTmdbId(
        imdbId: imdbId,
        title: title,
        type: mediaType,
        year: year,
      );

      if (tmdbId == null) {
        if (kDebugMode) debugPrint('[VidGodScraper] Could not resolve TMDB ID for "$title"');
        return;
      }

      final client = http.Client();
      try {
        final futures = _servers.map((srv) async {
          final serverName = srv['name']!;

          final data = await _fetchFromWorker(client, srv, mediaType, tmdbId, season, episode);

          if (data != null) {
            return {
              'serverName': serverName,
              'streams': data['streams'],
            };
          }
          return null;
        });

        final results = await Future.wait(futures);

        for (final r in results) {
          if (r == null) continue;
          final serverName = r['serverName'] as String;
          final streamsList = r['streams'] as List;

          for (final item in streamsList) {
            if (item is! Map) continue;
            final streamUrl = item['url']?.toString();
            if (streamUrl == null || streamUrl.isEmpty) continue;

            final quality = item['quality']?.toString() ?? '1080p';

            final headers = {
              'User-Agent': _ua,
              'Referer': '$_origin/',
              'Origin': _origin,
            };

            yield StreamSource(
              name: 'PlayTorrioHTTP',
              addonName: 'PlayTorrioHTTP',
              title: 'VidGod · $serverName · $quality',
              description: 'VidGod Cloud Stream · $quality',
              url: streamUrl,
              headers: headers,
              behaviorHints: {
                'notWebReady': false,
                'proxyHeaders': {
                  'request': headers,
                },
              },
            );
          }
        }
      } finally {
        client.close();
      }
    } catch (e) {
      if (kDebugMode) debugPrint('[VidGodScraper] scrapeStream error: $e');
    }
  }
}
