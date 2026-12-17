import 'dart:async';
import 'dart:collection';

import 'package:core/core.dart';

import 'content_source_failure.dart';
import 'metadata_routes.dart';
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
///
/// Features (P09):
/// - 24h negative cache ([OmdbRatings.notFound]) in both memory and disk for
///   expected `"Not found"` / HTTP 404 misses, logged once per TTL at DEBUG.
/// - Coalesces duplicate in-flight IMDb lookups into one HTTP request.
/// - 0 retries on `"Not found"` / 404 / non-transient refusals; bounded retries
///   via [ResilientHttpScheduler] + [BoundedRetryPolicy] only for 5xx/timeouts.
class OmdbRatings {
  OmdbRatings({
    required this.http,
    required this.logger,
    Uri? baseUrl,
    this.disk,
    this.fetchJson,
    DateTime Function()? now,
    ResilientHttpScheduler? scheduler,
    BoundedRetryPolicy? retryPolicy,
  }) : baseUrl = baseUrl ?? Uri.parse('https://meta.genotv.net/omdb/'),
       _now = now ?? DateTime.now,
       _scheduler =
           scheduler ??
           ResilientHttpScheduler.metadata(
             policy: retryPolicy,
             now: now,
           );

  /// Sentinel returned and cached for 24h when OMDb reports a title as missing.
  static const TitleRatings notFound = TitleRatings();

  static const Duration positiveTtl = Duration(days: 7);
  static const Duration negativeTtl = Duration(hours: 24);
  static const Duration staleFallbackTtl = Duration(days: 30);
  static const int _maxMemoryEntries = 500;

  final ProviderHttp http;
  final Future<Object?> Function(Uri)? fetchJson;
  final AppLogger logger;
  final Uri baseUrl;

  /// Saved scores (CLIENT_CACHE_PLAN.md C3): 7 days fresh, an answer without
  /// any score or `"Not found"` 24h, a saved score is the fallback for 30 days.
  final JsonDiskCache? disk;

  final DateTime Function() _now;
  final ResilientHttpScheduler _scheduler;

  final LinkedHashMap<
    String,
    ({DateTime at, Duration ttl, TitleRatings ratings, bool isNotFound})
  >
  _memory = LinkedHashMap();
  final Map<String, Future<TitleRatings>> _inFlight = {};

  Future<TitleRatings> ratings(String imdbId) {
    final normalized = imdbId.trim();
    if (normalized.isEmpty) return Future<TitleRatings>.value(notFound);

    final mem = _memory[normalized];
    if (mem != null) {
      if (_now().difference(mem.at) < mem.ttl) {
        return Future<TitleRatings>.value(mem.ratings);
      }
      if (mem.isNotFound || mem.ratings.isEmpty) {
        _memory.remove(normalized);
      }
    }

    final existing = _inFlight[normalized];
    if (existing != null) return existing;

    final future = _resolve(normalized).whenComplete(() {
      _inFlight.remove(normalized);
    });
    _inFlight[normalized] = future;
    return future;
  }

  Future<TitleRatings> _resolve(String imdbId) async {
    final key = 'omdb/$imdbId';
    final saved = await disk?.read(key);
    TitleRatings? old;
    if (saved != null && saved.json is Map) {
      final m = saved.json as Map;
      final age = _now().difference(saved.savedAt);
      if (m['notFound'] == true) {
        if (age < negativeTtl) {
          _remember(imdbId, notFound, negativeTtl, isNotFound: true);
          return notFound;
        }
      } else {
        old = TitleRatings(
          imdb: m['imdb'] as String?,
          rottenTomatoes: m['rt'] as String?,
        );
        final ttl = old.isEmpty ? negativeTtl : positiveTtl;
        if (age < ttl) {
          _remember(imdbId, old, ttl, isNotFound: false);
          return old;
        }
        if (age > staleFallbackTtl) old = null;
      }
    }
    final fresh = await _lookup(imdbId, key);
    return fresh ?? (old != null && !old.isEmpty ? old : const TitleRatings());
  }

  /// Null when the lookup failed transiently (nothing is saved then).
  Future<TitleRatings?> _lookup(String imdbId, String key) async {
    final uri = baseUrl.replace(queryParameters: {'i': imdbId});
    final guard = MetadataRetryGuard();
    try {
      final json = await runZoned<Future<Object?>>(
        () => _scheduler.run<Object?>(
          host: uri.authority,
          isRetryable: (error) =>
              !guard.handledByRoute && isTransientMetadataError(error),
          retryAfterOf: metadataRetryAfter,
          task: (_) => fetchJson?.call(uri) ?? http.getJson(uri),
        ),
        zoneValues: <Object, Object?>{
          metadataRetryGuardZoneKey: guard,
          providerHttpNoInternalRetryZoneKey: true,
        },
      );
      if (json is! Map) {
        logger.warn('OMDb refused $imdbId: $json');
        return null;
      }
      if (json['Response'] == 'False') {
        final errorText = json['Error']?.toString() ?? '';
        if (_isNotFoundError(errorText)) {
          await _storeNotFound(imdbId, key, errorText);
          return notFound;
        }
        logger.warn('OMDb refused $imdbId: ${json['Error']}');
        return null;
      }
      final imdb = _value(json['imdbRating']);
      final rt = (json['Ratings'] as List? ?? const [])
          .whereType<Map>()
          .where((r) => r['Source'] == 'Rotten Tomatoes')
          .map((r) => _value(r['Value']))
          .firstOrNull;
      final ratings = TitleRatings(imdb: imdb, rottenTomatoes: rt);
      final ttl = ratings.isEmpty ? negativeTtl : positiveTtl;
      _remember(imdbId, ratings, ttl, isNotFound: false);
      await disk?.write(key, {'imdb': imdb, 'rt': rt});
      return ratings;
    } on ContentSourceFailure catch (error) {
      if (error.code == 'provider.not_found') {
        await _storeNotFound(imdbId, key, 'HTTP 404');
        return notFound;
      }
      logger.warn('OMDb lookup $imdbId failed: ${error.code}');
      return null;
    } on TimeoutException {
      logger.warn('OMDb lookup $imdbId failed: timeout');
      return null;
    }
  }

  Future<void> _storeNotFound(
    String imdbId,
    String key,
    String reason,
  ) async {
    logger.debug('OMDb not found $imdbId: $reason');
    _remember(imdbId, notFound, negativeTtl, isNotFound: true);
    await disk?.write(key, const {'imdb': null, 'rt': null, 'notFound': true});
  }

  void _remember(
    String imdbId,
    TitleRatings ratings,
    Duration ttl, {
    required bool isNotFound,
  }) {
    _memory.remove(imdbId);
    _memory[imdbId] = (
      at: _now(),
      ttl: ttl,
      ratings: ratings,
      isNotFound: isNotFound,
    );
    while (_memory.length > _maxMemoryEntries) {
      _memory.remove(_memory.keys.first);
    }
  }

  static bool _isNotFoundError(String error) {
    final lower = error.trim().toLowerCase();
    return lower.contains('not found') || lower.contains('incorrect imdb id');
  }

  static String? _value(Object? v) {
    final s = v?.toString().trim() ?? '';
    return s.isEmpty || s == 'N/A' ? null : s;
  }
}
