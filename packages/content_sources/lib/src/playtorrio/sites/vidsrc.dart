import '../pt_runtime.dart';
import 'dart:convert';
import 'package:http/http.dart' as http;
import '../stream_scraper.dart';
import '../models/stream_model.dart';
import 'tmdb_helper.dart';

/// VidSrc / VSEmbed VOD Extractor ported 1:1 from Flyx (vidsrc.ts).
class VidSrcScraper extends StreamScraper {
  @override
  String get name => 'PlayTorrioHTTP';

  static const _apiBase = 'https://data.vidsrcme.ru';
  static const _embedBase = 'https://vidsrc.me';
  static const _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  static const _headers = {
    'User-Agent': _ua,
    'Referer': 'https://cloudorchestranova.com/',
    'Accept': 'application/json',
  };

  static const _requestTimeout = Duration(seconds: 4);

  /// Safely decodes a JSON object response, returning null for HTML error
  /// pages or malformed bodies instead of throwing [FormatException].
  static Map<String, dynamic>? tryDecodeJsonObject(String body) {
    final trimmed = body.trimLeft();
    if (trimmed.isEmpty || !trimmed.startsWith('{')) return null;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry('$k', v));
      }
      return null;
    } on FormatException {
      return null;
    }
  }

  @override
  Future<List<StreamSource>> scrape({
    required String type,
    required String title,
    int? year,
    int? season,
    int? episode,
    String? imdbId,
  }) async {
    final sources = <StreamSource>[];
    final mediaType = (type == 'series' || type == 'tv') ? 'tv' : 'movie';
    final tmdbId = await TmdbHelper.resolveTmdbId(imdbId: imdbId, title: title, type: mediaType, year: year);
    debugPrint('[VidSrcScraper] Resolved tmdbId: $tmdbId for "$title" (year: $year, imdbId: $imdbId)');
    if (tmdbId == null) return sources;

    try {
      final isTv = (mediaType == 'tv');
      final params = <String, String>{
        'type': isTv ? 'tv' : 'movie',
        'tmdb': tmdbId.toString(),
        'stream_urls': '',
      };

      if (isTv) {
        if (season != null) params['season'] = season.toString();
        if (episode != null) params['episode'] = episode.toString();
      }

      final uri = Uri.parse('$_apiBase/api.php').replace(queryParameters: params);
      final response = await http.get(uri, headers: _headers).timeout(_requestTimeout);

      if (response.statusCode == 200) {
        final json = tryDecodeJsonObject(response.body);
        if (json != null && json['status_code']?.toString() == '200' && json['data'] is Map) {
          final rawStreamUrls = (json['data'] as Map)['stream_urls'];
          if (rawStreamUrls is List) {
            for (int i = 0; i < rawStreamUrls.length; i++) {
              final url = rawStreamUrls[i].toString().trim();
              if (url.isEmpty || !url.startsWith('http')) continue;
              final isHls = url.contains('.m3u8');

              sources.add(StreamSource(
                name: 'PlayTorrioHTTP',
                addonName: 'PlayTorrioHTTP',
                title: rawStreamUrls.length > 1 ? 'VidSrc ${i + 1}' : 'VidSrc',
                description: isHls ? 'VidSrc Direct HLS Stream' : 'VidSrc Direct Stream Source',
                url: url,
                headers: {
                  'User-Agent': _ua,
                  'Referer': 'https://cloudorchestranova.com/',
                },
              ));
            }
          }
        }
      }

      // Fallback: Query VidSrc Embed Page directly
      if (sources.isEmpty) {
        final embedUrl = isTv
            ? '$_embedBase/embed/tv/$tmdbId/${season ?? 1}/${episode ?? 1}'
            : '$_embedBase/embed/movie/$tmdbId';

        final embedRes = await http.get(Uri.parse(embedUrl), headers: {
          'User-Agent': _ua,
          'Referer': 'https://vidsrc.me/',
        }).timeout(_requestTimeout);

        if (embedRes.statusCode == 200) {
          final html = embedRes.body;
          final m3u8Matches = RegExp(r'https?:\/\/[^"\x27\s]+\.m3u8[^"\x27\s]*').allMatches(html);
          for (final m in m3u8Matches) {
            final url = m.group(0);
            if (url != null && url.startsWith('http')) {
              sources.add(StreamSource(
                name: 'PlayTorrioHTTP',
                addonName: 'PlayTorrioHTTP',
                title: 'VidSrc Direct',
                description: 'VidSrc Direct HLS Stream',
                url: url,
                headers: {
                  'User-Agent': _ua,
                  'Referer': 'https://vidsrc.me/',
                },
              ));
            }
          }
        }
      }
    } catch (e) {
      debugPrint('VidSrcScraper error: $e');
    }

    debugPrint('[VidSrcScraper] Found ${sources.length} active stream(s)');
    return sources;
  }
}
