import 'package:core/core.dart';

import 'content_source_failure.dart';
import 'provider_http.dart';

/// IMDb and Rotten Tomatoes scores for one title; either may be null.
/// [tmdb] is the TMDB vote average, set only when OMDb has no score at all.
final class TitleRatings {
  const TitleRatings({this.imdb, this.rottenTomatoes, this.tmdb});

  /// e.g. `"8.8"`.
  final String? imdb;

  /// e.g. `"87%"`.
  final String? rottenTomatoes;

  /// e.g. `"7.0"`.
  final String? tmdb;

  bool get isEmpty => imdb == null && rottenTomatoes == null && tmdb == null;
}

/// OMDb lookup by IMDb id. No key in the app: [http] routes www.omdbapi.com
/// to the backup proxy, which adds it (BACKUP_PROXY.md, owner 2026-10-10).
/// On any failure it returns empty ratings and logs a warning.
class OmdbRatings {
  OmdbRatings({
    required this.http,
    required this.logger,
    Uri? baseUrl,
    this.disk,
    this.fetchJson,
  }) : baseUrl = baseUrl ?? Uri.parse('https://meta.genotv.net/omdb/');

  final ProviderHttp http;
  final Future<Object?> Function(Uri)? fetchJson;
  final AppLogger logger;
  final Uri baseUrl;

  /// Saved scores (CLIENT_CACHE_PLAN.md C3): 7 days fresh, an answer without
  /// any score 1 day, a saved score is the fallback for 30 days.
  final JsonDiskCache? disk;

  Future<TitleRatings> ratings(String imdbId) async {
    final key = 'omdb/$imdbId';
    final saved = await disk?.read(key);
    TitleRatings? old;
    if (saved != null && saved.json is Map) {
      final m = saved.json as Map;
      old = TitleRatings(
        imdb: m['imdb'] as String?,
        rottenTomatoes: m['rt'] as String?,
      );
      final age = DateTime.now().difference(saved.savedAt);
      if (age <
          (old.isEmpty ? const Duration(days: 1) : const Duration(days: 7))) {
        return old;
      }
      if (age > const Duration(days: 30)) old = null;
    }
    final fresh = await _lookup(imdbId, key);
    return fresh ?? (old != null && !old.isEmpty ? old : const TitleRatings());
  }

  /// Null when the lookup failed (nothing is saved then).
  Future<TitleRatings?> _lookup(String imdbId, String key) async {
    try {
      final uri = baseUrl.replace(queryParameters: {'i': imdbId});
      final json = await (fetchJson?.call(uri) ?? http.getJson(uri));
      if (json is! Map || json['Response'] == 'False') {
        logger.warn(
          'OMDb refused $imdbId: ${json is Map ? json['Error'] : json}',
        );
        return null;
      }
      final imdb = _value(json['imdbRating']);
      final rt = (json['Ratings'] as List? ?? const [])
          .whereType<Map>()
          .where((r) => r['Source'] == 'Rotten Tomatoes')
          .map((r) => _value(r['Value']))
          .firstOrNull;
      await disk?.write(key, {'imdb': imdb, 'rt': rt});
      return TitleRatings(imdb: imdb, rottenTomatoes: rt);
    } on ContentSourceFailure catch (error) {
      logger.warn('OMDb lookup $imdbId failed: ${error.code}');
      return null;
    }
  }

  static String? _value(Object? v) {
    final s = v?.toString().trim() ?? '';
    return s.isEmpty || s == 'N/A' ? null : s;
  }
}
