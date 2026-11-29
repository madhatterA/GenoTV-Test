import 'dart:convert';

import 'package:core/core.dart' show builtInMetaRoute;
import 'package:http/http.dart' as http;

import '../pt_runtime.dart';

class TmdbHelper {
  static final base = Uri.parse(builtInMetaRoute);

  /// App composition shares the checked metadata routes with the catalogue.
  static Future<Object?> Function(Uri)? metadataGet;

  static Future<http.Response> getMetadata(
    Uri uri, {
    Map<String, String>? headers,
  }) async {
    final get = metadataGet;
    if (get == null) return http.get(uri, headers: headers);
    return http.Response(
      jsonEncode(await get(uri)),
      200,
      headers: {'content-type': 'application/json'},
    );
  }

  static final Map<String, int> _cache = {};

  static String _cleanString(String value) =>
      value.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');

  static Future<int?> resolveTmdbId({
    String? imdbId,
    required String title,
    required String type,
    int? year,
  }) async {
    final cacheKey = '${imdbId ?? ''}|$title|$type|${year ?? ''}';
    final cached = _cache[cacheKey];
    if (cached != null) return cached;

    final id = (imdbId ?? '')
        .trim()
        .replaceFirst(
          RegExp(r'^(tmdb|movie|tv|imdb):', caseSensitive: false),
          '',
        )
        .split(':')
        .first;
    final numericId = int.tryParse(id);
    if (numericId != null && numericId > 0) return _cache[cacheKey] = numericId;

    final kind = type == 'tv' || type == 'series' ? 'tv' : 'movie';
    final cleanTitle = title.trim();
    for (final query in [
      if (id.startsWith('tt')) id,
      if (cleanTitle.isNotEmpty) cleanTitle,
    ]) {
      try {
        final uri = base.replace(
          path: '/api/search',
          queryParameters: {'q': query, 'mode': 'full', 'type': kind},
        );
        final response = await getMetadata(uri)
            .timeout(const Duration(seconds: 7));
        if (response.statusCode != 200) continue;
        final json = jsonDecode(response.body) as Map<String, dynamic>;
        final rows = (json['media'] as List? ?? const []).whereType<Map>();
        final matches = rows.where((row) => row['tmdb_id'] is int);
        if (query == id) {
          for (final row in matches) {
            if (row['imdb_id'] == id)
              return _cache[cacheKey] = row['tmdb_id'] as int;
          }
          continue;
        }
        final matchingTitle = matches.where(
          (row) =>
              _cleanString(row['title']?.toString() ?? '') ==
              _cleanString(cleanTitle),
        );
        final best =
            matchingTitle
                .where((row) => row['release_year'] == year)
                .firstOrNull ??
            matchingTitle.firstOrNull ??
            matches.firstOrNull;
        if (best != null) return _cache[cacheKey] = best['tmdb_id'] as int;
      } on Object catch (error) {
        debugPrint('tmdb_helper: GenoMeta lookup failed: $error');
      }
    }
    return null;
  }
}
