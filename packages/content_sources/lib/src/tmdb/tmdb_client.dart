import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:core/core.dart'
    show
        AppLogger,
        BoundedRetryPolicy,
        JsonDiskCache,
        RequestCancelToken,
        RequestCancelledException,
        ResilientHttpScheduler,
        builtInMetaRoute,
        cataloguePath,
        createNativeHttpClient,
        parseRetryAfter,
        rebase;
import 'package:http/http.dart' as http_pkg;

import '../content_source_failure.dart';
import '../metadata_routes.dart';
import '../provider_http.dart';
import 'tmdb_records.dart';

/// GenoMeta catalogue client. Stored details use the v3 response format.
class TmdbClient {
  TmdbClient({
    required this.http,
    Uri? baseUrl,
    this.domain,
    this.locale,
    this.fetchJson,
    this.fetchConditionalJson,
    this.hideAdult,
    this.hideSoftcore,
    this.disk,
    this.logger,
    DateTime Function() clock = DateTime.now,
    ResilientHttpScheduler? scheduler,
    BoundedRetryPolicy? retryPolicy,
    http_pkg.Client? conditionalClient,
  }) : baseUrl = baseUrl ?? Uri.parse(builtInMetaRoute),
       _now = clock,
       _conditionalHttp = conditionalClient,
       _scheduler =
           scheduler ??
           ResilientHttpScheduler.metadata(policy: retryPolicy, now: clock);

  /// The user's Title API domain for TMDB, read on every request (phase 14).
  final Uri? Function()? domain;

  /// Active browse/discover locale (`en-US` when unset).
  final String Function()? locale;

  /// Parental control toggles (Phase 05 S14). Both default to `true` (safe).
  final bool Function()? hideAdult;
  final bool Function()? hideSoftcore;

  /// Saved answers that survive a restart (CLIENT_CACHE_PLAN.md C2).
  final JsonDiskCache? disk;
  final AppLogger? logger;

  final DateTime Function() _now;
  final ResilientHttpScheduler _scheduler;
  final _refreshing = <String>{};
  http_pkg.Client? _conditionalHttp;

  /// Same URL (query and language included) already in flight: one request.
  final _inFlight = <String, _InFlightRequest>{};

  /// Successful responses only, oldest first; errors and empty genres are
  /// never stored. Expired entries are kept briefly for stale-while-revalidate
  /// fallback on transient 503/network failures.
  final _cache =
      <
        String,
        ({DateTime at, Duration ttl, Map<String, dynamic> json, String? etag})
      >{};
  static const _etagField = '_etag';
  /// Preloaded disk snapshots hydrated at startup for frame-1 Home paint.
  final _preloaded = <String, ({DateTime savedAt, Map<String, dynamic> json})>{};
  /// Compact cold-launch search seed loaded from `top_titles_index.json`.
  final List<TmdbTitle> _prefixSeed = <TmdbTitle>[];
  static const _aggregateUnavailableCooldown = Duration(minutes: 10);
  final _aggregateUnavailableUntil = <String, DateTime>{};
  static const _seasonLegacyFallbackCooldown = Duration(minutes: 10);
  final _seasonLegacyFallbackUntil = <String, DateTime>{};
  static const _newerOptionalQueryParams = <String>{
    'include_softcore',
    'content_class',
    'released',
    'tag',
    'min_imdb',
  };
  static const _maxCached = 200;
  static const _listTtl = Duration(minutes: 10);
  static const _detailTtl = Duration(minutes: 10);
  static const _genresTtl = Duration(hours: 24);
  static const _staleMemoryKeep = Duration(days: 7);
  static final _detailPath = RegExp(
    r'^/(movie|tv)/\d+|^/api/title/(movie|tv)/\d+|^/(genre|configuration)',
  );

  /// Payloads at or above 32 KiB are decoded in a background isolate so large
  /// catalogue responses never jank the UI isolate (`S37`).
  static const int isolateDecodeThresholdBytes = 32768;

  /// Decodes a JSON response string, offloading payloads `>= 32 KiB` to
  /// [Isolate.run] while keeping smaller payloads synchronous.
  static Future<Object?> decodeJsonPayload(String body) async {
    try {
      if (body.length >= isolateDecodeThresholdBytes) {
        return await _decodeJsonInIsolate(body);
      }
      return jsonDecode(body);
    } catch (error) {
      throw ContentSourceFailure.invalidResponse(error);
    }
  }

  /// Canonical disk-cache keys for warm Home startup preloading (`S35`).
  static List<String> homeCacheKeys({
    String language = 'en-US',
    Iterable<String> savedMediaIds = const <String>[],
  }) {
    final keys = <String>[
      '/trending/movie/week?language=$language&page=1',
      '/trending/tv/week?language=$language&page=1',
      '/movie/popular?language=$language&page=1',
      '/tv/popular?language=$language&page=1',
    ];
    final titlePattern = RegExp(r'^tmdb:(movie|tv):(\d+)');
    final seen = <String>{...keys};
    for (final rawId in savedMediaIds) {
      final match = titlePattern.firstMatch(rawId);
      if (match == null) continue;
      final kind = match.group(1)!;
      final id = match.group(2)!;
      final key =
          '/$kind/$id?append_to_response=external_ids,credits,keywords&language=$language';
      if (seen.add(key)) keys.add(key);
    }
    return keys;
  }

  /// Batch-hydrates cached Home/saved-title keys from [disk] into memory so
  /// frame 1 can paint immediately without waiting on individual disk reads.
  Future<int> preloadFromDisk({
    Iterable<String> savedMediaIds = const <String>[],
    Iterable<String> extraKeys = const <String>[],
  }) async {
    final cache = disk;
    if (cache == null) return 0;
    final language = _activeLanguage();
    final keys = <String>{
      ...homeCacheKeys(language: language, savedMediaIds: savedMediaIds),
      ...extraKeys,
    };
    final loaded = await cache.preloadKeys(keys);
    var hydrated = 0;
    for (final entry in loaded.entries) {
      final raw = entry.value.json;
      if (raw is! Map) continue;
      final path = entry.key.split('?').first;
      if (_isEmptyGenrePayload(path, raw)) continue;
      final ages = _ages(path, const <String, String>{});
      final age = _now().difference(entry.value.savedAt);
      if (ages != null && age > ages.keep) continue;
      final unpacked = _unpackCached(raw);
      _preloaded[entry.key] = (
        savedAt: entry.value.savedAt,
        json: unpacked.payload,
      );
      if (ages != null && ages.fresh > Duration.zero && age < ages.fresh) {
        _remember(entry.key, path, unpacked.payload, etag: unpacked.etag);
      }
      hydrated++;
    }
    return hydrated;
  }

  /// Synchronously reads cached/preloaded trending titles (page 1) if present,
  /// enabling frame-1 Home rendering without skeleton placeholders (`S35`).
  List<TmdbTitle>? peekTrending({required bool isTv}) {
    final language = _activeLanguage();
    final path = '/trending/${isTv ? 'tv' : 'movie'}/week';
    final key = '$path?language=$language&page=1';
    final json = _cache[key]?.json ?? _preloaded[key]?.json;
    if (json == null) return null;
    final results = (json['results'] as List? ?? const [])
        .whereType<Map>()
        .map((r) => r.map((k, v) => MapEntry('$k', v)))
        .toList();
    if (results.isEmpty) return null;
    return [for (final r in results) _title(r, isTv)];
  }

  /// Synchronously searches in-memory and preloaded cached titles for fast
  /// prefix/word-prefix matches while live server search is in flight (`S43`).
  List<TmdbTitle> cachedPrefixMatches(String query, {int limit = 8}) {
    final normalized = normalizeSearchQuery(query);
    if (normalized.isEmpty || limit <= 0) return const <TmdbTitle>[];
    final seen = <String>{};
    final matches = <(int rank, TmdbTitle title)>[];

    void consider(TmdbTitle candidate) {
      final titleLower = candidate.title.trim().toLowerCase();
      if (titleLower.isEmpty) return;
      final int rank;
      if (titleLower.startsWith(normalized)) {
        rank = 0;
      } else if (titleLower
          .split(RegExp(r'[\s:,\-–—/]+'))
          .any((word) => word.startsWith(normalized))) {
        rank = 1;
      } else {
        return;
      }
      final dedupeKey = '${candidate.isTv ? 'tv' : 'movie'}:${candidate.id}';
      if (seen.add(dedupeKey)) {
        matches.add((rank, candidate));
      }
    }

    void scan(String key, Map<String, dynamic> json) {
      final path = key.split('?').first;
      final results = json['results'];
      if (results is List) {
        final inferredTv = path.contains('/tv');
        for (final row in results.whereType<Map>()) {
          if (row['id'] is! num) continue;
          final map = row.map((k, v) => MapEntry('$k', v));
          final mediaType = map['media_type'];
          final isTv = mediaType == 'tv'
              ? true
              : mediaType == 'movie'
              ? false
              : (inferredTv || (map['name'] != null && map['title'] == null));
          consider(_title(map, isTv));
        }
        return;
      }
      final media = json['media'];
      if (media is List) {
        for (final row in media.whereType<Map>()) {
          if (row['tmdb_id'] is! int || row['title'] is! String) continue;
          final type = row['media_type'];
          if (type != 'movie' && type != 'tv') continue;
          consider(
            TmdbTitle(
              id: row['tmdb_id'] as int,
              isTv: type == 'tv',
              title: row['title'] as String,
              year: row['release_year'] as int?,
              posterPath: row['poster_path'] as String?,
              imdbId: (row['imdb_id'] as String?)?.isNotEmpty == true
                  ? row['imdb_id'] as String
                  : null,
              rating:
                  (row['tmdb_rating'] as num?)?.toDouble() ??
                  (row['imdb_rating'] as num?)?.toDouble() ??
                  0,
            ),
          );
        }
        return;
      }
      final detailMatch = RegExp(r'^/(movie|tv)/(\d+)$').firstMatch(path);
      if (detailMatch != null && json['id'] is num) {
        final isTv = detailMatch.group(1) == 'tv';
        consider(_title(json, isTv));
      }
    }

    for (final entry in _cache.entries) {
      scan(entry.key, entry.value.json);
    }
    for (final entry in _preloaded.entries) {
      scan(entry.key, entry.value.json);
    }
    for (final seed in _prefixSeed) {
      consider(seed);
    }

    matches.sort((a, b) {
      final rankCmp = a.$1.compareTo(b.$1);
      if (rankCmp != 0) return rankCmp;
      final popCmp = b.$2.popularity.compareTo(a.$2.popularity);
      if (popCmp != 0) return popCmp;
      return a.$2.title.toLowerCase().compareTo(b.$2.title.toLowerCase());
    });
    return matches.take(limit).map((m) => m.$2).toList(growable: false);
  }

  /// Exports a compact, pure-JSON snapshot (`{id, title, kind, year}`) of up
  /// to [maxItems] cached/preloaded titles for instant cold-launch search.
  List<Map<String, Object?>> exportPrefixSnapshot({int maxItems = 200}) {
    if (maxItems <= 0) return const <Map<String, Object?>>[];
    final seen = <String>{};
    final out = <Map<String, Object?>>[];

    void addTitle(TmdbTitle t) {
      if (out.length >= maxItems) return;
      final title = t.title.trim();
      if (title.isEmpty || t.id <= 0) return;
      final kind = t.isTv ? 'tv' : 'movie';
      if (!seen.add('$kind:${t.id}')) return;
      out.add(<String, Object?>{
        'id': t.id,
        'title': title,
        'kind': kind,
        if (t.year != null) 'year': t.year,
      });
    }

    void scan(String key, Map<String, dynamic> json) {
      if (out.length >= maxItems) return;
      final path = key.split('?').first;
      final results = json['results'];
      if (results is List) {
        final inferredTv = path.contains('/tv');
        for (final row in results.whereType<Map>()) {
          if (out.length >= maxItems) return;
          if (row['id'] is! num) continue;
          final map = row.map((k, v) => MapEntry('$k', v));
          final mediaType = map['media_type'];
          final isTv = mediaType == 'tv'
              ? true
              : mediaType == 'movie'
              ? false
              : (inferredTv || (map['name'] != null && map['title'] == null));
          addTitle(_title(map, isTv));
        }
        return;
      }
      final media = json['media'];
      if (media is List) {
        for (final row in media.whereType<Map>()) {
          if (out.length >= maxItems) return;
          if (row['tmdb_id'] is! int || row['title'] is! String) continue;
          final type = row['media_type'];
          if (type != 'movie' && type != 'tv') continue;
          addTitle(
            TmdbTitle(
              id: row['tmdb_id'] as int,
              isTv: type == 'tv',
              title: row['title'] as String,
              year: row['release_year'] as int?,
            ),
          );
        }
      }
    }

    for (final entry in _cache.entries) {
      scan(entry.key, entry.value.json);
    }
    for (final entry in _preloaded.entries) {
      scan(entry.key, entry.value.json);
    }
    for (final seed in _prefixSeed) {
      addTitle(seed);
    }
    return out;
  }

  /// Hydrates the in-memory cold-launch search seed from compact
  /// `{id, title, kind, year}` maps produced by [exportPrefixSnapshot].
  int seedPrefixSnapshot(List<Object?> entries, {int maxItems = 200}) {
    _prefixSeed.clear();
    if (maxItems <= 0) return 0;
    final seen = <String>{};
    for (final raw in entries) {
      if (_prefixSeed.length >= maxItems) break;
      if (raw is! Map) continue;
      final idRaw = raw['id'];
      final titleRaw = raw['title'];
      final kindRaw = raw['kind'];
      if (idRaw is! num || titleRaw is! String) continue;
      final id = idRaw.toInt();
      final title = titleRaw.trim();
      final kind = kindRaw == 'tv'
          ? 'tv'
          : kindRaw == 'movie'
          ? 'movie'
          : null;
      if (id <= 0 || title.isEmpty || kind == null) continue;
      if (!seen.add('$kind:$id')) continue;
      final yearRaw = raw['year'];
      _prefixSeed.add(
        TmdbTitle(
          id: id,
          isTv: kind == 'tv',
          title: title,
          year: yearRaw is num ? yearRaw.toInt() : null,
        ),
      );
    }
    return _prefixSeed.length;
  }

  final ProviderHttp http;
  final Future<Object?> Function(Uri)? fetchJson;
  final Future<ConditionalJsonResponse> Function(
    Uri uri, {
    String? ifNoneMatch,
    RequestCancelToken? cancel,
  })?
  fetchConditionalJson;
  final Uri baseUrl;

  bool get _hideAdult => hideAdult?.call() ?? true;
  bool get _hideSoftcore => hideSoftcore?.call() ?? true;

  /// Whether this client currently targets GenoMeta routes (`/api/catalogue`).
  bool get isGenoMeta => _isGenoMeta;

  /// Releases the internal conditional HTTP client if created.
  void close() {
    _conditionalHttp?.close();
    _conditionalHttp = null;
  }

  http_pkg.Client _ensureConditionalHttp() =>
      _conditionalHttp ??= createNativeHttpClient(
        connectTimeout: const Duration(seconds: 3),
        idleTimeout: const Duration(seconds: 30),
        userAgent: 'Mozilla/5.0',
      );

  bool _isAllowedBySafety(TmdbTitle title) =>
      (!_hideAdult || !title.adult) && (!_hideSoftcore || !title.softcore);

  Future<List<TmdbTitle>> trending({required bool isTv, int page = 1}) =>
      _titlesPage('/trending/${isTv ? 'tv' : 'movie'}/week', isTv, page);

  Future<List<TmdbTitle>> popular({required bool isTv, int page = 1}) =>
      _titlesPage('/${isTv ? 'tv' : 'movie'}/popular', isTv, page);

  Future<List<TmdbTitle>> topRated({required bool isTv, int page = 1}) =>
      _titlesPage('/${isTv ? 'tv' : 'movie'}/top_rated', isTv, page);

  /// Maximum outgoing query length in Unicode runes sent to search backends (`S21`).
  static const int maxSearchQueryLength = 120;

  /// "Inception" and " inception  " are one address for the cache and the relay.
  /// Long queries are normalized and safely clamped to [maxSearchQueryLength]
  /// Unicode runes without splitting multibyte UTF-8 characters or surrogate pairs.
  static String normalizeSearchQuery(String text) {
    final cleaned = text.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    final runes = cleaned.runes;
    if (runes.length <= maxSearchQueryLength) return cleaned;
    return String.fromCharCodes(runes.take(maxSearchQueryLength)).trimRight();
  }

  static const int typeaheadSearchLimit = 12;
  static const int fullSearchLimit = 50;

  Future<List<TmdbTitle>> searchMulti(String query) => _search(query, 'all');

  Future<List<TmdbTitle>> searchInstant(
    String query, {
    String type = 'all',
    int limit = typeaheadSearchLimit,
    RequestCancelToken? cancel,
  }) => _search(query, type, instant: true, limit: limit, cancel: cancel);

  /// Searches people on `/api/search`, preserving `nm...` IMDb person IDs and
  /// `profile_path` (Phase 05 T02 & S13).
  Future<List<TmdbPerson>> searchPeople(
    String query, {
    int limit = typeaheadSearchLimit,
    RequestCancelToken? cancel,
  }) async {
    final normalized = normalizeSearchQuery(query);
    if (normalized.isEmpty) return const [];
    final json = await _getWithCompatFallback('/api/search', {
      'q': normalized,
      'mode': 'full',
      'type': 'person',
      'limit': '$limit',
      if (hideAdult != null) 'include_adult': _hideAdult ? 'false' : 'true',
      if (hideSoftcore != null && !_hideSoftcore) 'include_softcore': 'true',
    }, cancel: cancel);
    return _parseSearchPeople(json['people']);
  }

  /// Combined media + people search from a single `/api/search` call.
  Future<({List<TmdbTitle> media, List<TmdbPerson> people})> searchAll(
    String query, {
    bool instant = false,
    int? limit,
    RequestCancelToken? cancel,
  }) async {
    final normalized = normalizeSearchQuery(query);
    if (normalized.isEmpty) {
      return (media: const <TmdbTitle>[], people: const <TmdbPerson>[]);
    }
    final effectiveLimit =
        limit ?? (instant ? typeaheadSearchLimit : fullSearchLimit);
    final json = await _getWithCompatFallback('/api/search', {
      'q': normalized,
      'mode': instant ? 'instant' : 'full',
      'type': 'all',
      'limit': '$effectiveLimit',
      if (hideAdult != null) 'include_adult': _hideAdult ? 'false' : 'true',
      if (hideSoftcore != null && !_hideSoftcore) 'include_softcore': 'true',
    }, cancel: cancel);
    final media = _parseSearchMedia(json['media'], const {});
    final people = _parseSearchPeople(json['people']);
    return (media: media, people: people);
  }

  Future<List<TmdbTitle>> _search(
    String query,
    String type, {
    bool mapGenres = false,
    bool instant = false,
    int? limit,
    RequestCancelToken? cancel,
  }) async {
    final normalized = normalizeSearchQuery(query);
    if (normalized.isEmpty) return const [];
    final effectiveLimit =
        limit ?? (instant ? typeaheadSearchLimit : fullSearchLimit);
    final json = await _getWithCompatFallback('/api/search', {
      'q': normalized,
      'mode': instant ? 'instant' : 'full',
      'type': type,
      'limit': '$effectiveLimit',
      if (hideAdult != null) 'include_adult': _hideAdult ? 'false' : 'true',
      if (hideSoftcore != null && !_hideSoftcore) 'include_softcore': 'true',
    }, cancel: cancel);
    final hits = (json['media'] as List? ?? const []).whereType<Map>();
    final genreIds = {
      if (mapGenres && hits.isNotEmpty)
        for (final genre in await genres(isTv: type == 'tv'))
          genre.name.toLowerCase(): genre.id,
    };
    return _parseSearchMedia(json['media'], genreIds);
  }

  List<TmdbTitle> _parseSearchMedia(
    Object? rawHits,
    Map<String, int> genreIds,
  ) {
    final hits = (rawHits as List? ?? const []).whereType<Map>();
    final seen = <String>{};
    final items = <TmdbTitle>[];
    for (final row in hits) {
      final rawId = row['tmdb_id'];
      final mediaType = row['media_type'];
      final title = row['title'];
      if (rawId is! int ||
          (mediaType != 'movie' && mediaType != 'tv') ||
          title is! String ||
          !seen.add('$mediaType:$rawId')) {
        continue;
      }
      final parsed = TmdbTitle(
        id: rawId,
        isTv: mediaType == 'tv',
        title: title,
        year: (row['release_year'] as num?)?.toInt(),
        posterPath: _nonEmptyString(row['poster_path']),
        backdropPath: _nonEmptyString(row['backdrop_path']),
        imdbId: _nonEmptyString(row['imdb_id']),
        genreIds: [
          for (final name
              in (row['genres'] as List? ?? const []).whereType<String>())
            ?genreIds[name.toLowerCase()],
        ],
        originCountries: List.unmodifiable([
          for (final c
              in (row['origin_countries'] as List? ??
                      row['origin_country'] as List? ??
                      const [])
                  .whereType<String>())
            c.trim().toUpperCase(),
        ]),
        rating:
            (row['tmdb_rating'] as num?)?.toDouble() ??
            (row['imdb_rating'] as num?)?.toDouble() ??
            0,
        contentClass: _nonEmptyString(row['content_class']),
        tags: _stringList(row['tags']),
        collectionId: (row['collection_id'] as num?)?.toInt(),
        collectionName: _nonEmptyString(row['collection_name']),
        adult: row['adult'] == true,
        softcore: row['softcore'] == true,
      );
      // Keep all content_class entries (short_film, compilation_video,
      // tv_special_or_episode, reality_talk_news) searchable; only apply
      // parental safety defense-in-depth filtering here.
      if (_isAllowedBySafety(parsed)) {
        items.add(parsed);
      }
    }
    return items;
  }

  List<TmdbPerson> _parseSearchPeople(Object? rawPeople) {
    final rows = (rawPeople as List? ?? const []).whereType<Map>();
    final seen = <String>{};
    final out = <TmdbPerson>[];
    for (final row in rows) {
      final name = _nonEmptyString(row['name']) ?? _nonEmptyString(row['title']);
      if (name == null) continue;
      final tmdbId =
          (row['tmdb_person_id'] as num?)?.toInt() ??
          (row['tmdb_id'] as num?)?.toInt() ??
          (row['id'] is num ? (row['id'] as num).toInt() : null);
      final rawImdb =
          _nonEmptyString(row['imdb_id']) ??
          _nonEmptyString(row['person_id']) ??
          (row['id'] is String && (row['id'] as String).startsWith('nm')
              ? row['id'] as String
              : null);
      final key = rawImdb ?? (tmdbId != null ? 'tmdb:$tmdbId' : name);
      if (!seen.add(key)) continue;
      out.add(
        TmdbPerson(
          name,
          _nonEmptyString(row['known_for_department']) ??
              _nonEmptyString(row['role']) ??
              'Cast',
          _nonEmptyString(row['profile_path']),
          id: tmdbId,
          imdbId: rawImdb,
          isCrew:
              (_nonEmptyString(row['known_for_department']) ?? '')
                  .toLowerCase() ==
              'directing',
        ),
      );
    }
    return out;
  }

  static const _unsupportedGenoMetaMovieGenres = {10770};
  static const _unsupportedGenoMetaTvGenres = {
    10759,
    10762,
    10763,
    10764,
    10766,
    10767,
    10768,
  };

  final _tvCredits = <int, Map<String, dynamic>>{};
  final _genres = <(bool, String), ({DateTime at, List<TmdbNamedId> items})>{};

  String _activeLanguage() {
    final raw = locale?.call().trim();
    return (raw == null || raw.isEmpty) ? 'en-US' : raw;
  }

  Future<List<TmdbNamedId>> genres({required bool isTv}) async {
    final language = _activeLanguage();
    final cached = _genres[(isTv, language)];
    List<TmdbNamedId> list;
    if (cached != null &&
        cached.items.isNotEmpty &&
        _now().difference(cached.at) < _genresTtl) {
      list = cached.items;
    } else {
      try {
        final json = await _get(
          '/genre/${isTv ? 'tv' : 'movie'}/list',
          {},
          language: language,
        );
        final parsed = List<TmdbNamedId>.unmodifiable(
          _namedIds(json['genres']),
        );
        // Never cache an empty [] genres list (P08).
        if (parsed.isNotEmpty) {
          _genres[(isTv, language)] = (at: _now(), items: parsed);
          list = parsed;
        } else if (cached != null && cached.items.isNotEmpty) {
          list = cached.items;
        } else {
          list = parsed;
        }
      } on Object catch (error, stack) {
        if (cached != null &&
            cached.items.isNotEmpty &&
            isTransientMetadataError(error)) {
          logger?.warn(
            'tmdb genres failed, stale cache used: ${isTv ? 'tv' : 'movie'}',
            error: error,
            stack: stack,
          );
          list = cached.items;
        } else {
          rethrow;
        }
      }
    }
    if (!_isGenoMeta) return list;
    final unsupported = isTv
        ? _unsupportedGenoMetaTvGenres
        : _unsupportedGenoMetaMovieGenres;
    return List<TmdbNamedId>.unmodifiable(
      list.where((g) => !unsupported.contains(g.id)),
    );
  }

  Future<List<TmdbCountry>> countries() async => const [
    TmdbCountry('AR', 'Argentina'),
    TmdbCountry('AU', 'Australia'),
    TmdbCountry('AT', 'Austria'),
    TmdbCountry('BE', 'Belgium'),
    TmdbCountry('BR', 'Brazil'),
    TmdbCountry('CA', 'Canada'),
    TmdbCountry('CN', 'China'),
    TmdbCountry('DK', 'Denmark'),
    TmdbCountry('EG', 'Egypt'),
    TmdbCountry('FI', 'Finland'),
    TmdbCountry('FR', 'France'),
    TmdbCountry('DE', 'Germany'),
    TmdbCountry('HK', 'Hong Kong'),
    TmdbCountry('IN', 'India'),
    TmdbCountry('IR', 'Iran'),
    TmdbCountry('IE', 'Ireland'),
    TmdbCountry('IL', 'Israel'),
    TmdbCountry('IT', 'Italy'),
    TmdbCountry('JP', 'Japan'),
    TmdbCountry('MX', 'Mexico'),
    TmdbCountry('NL', 'Netherlands'),
    TmdbCountry('NZ', 'New Zealand'),
    TmdbCountry('NG', 'Nigeria'),
    TmdbCountry('NO', 'Norway'),
    TmdbCountry('PL', 'Poland'),
    TmdbCountry('RU', 'Russia'),
    TmdbCountry('ZA', 'South Africa'),
    TmdbCountry('KR', 'South Korea'),
    TmdbCountry('ES', 'Spain'),
    TmdbCountry('SE', 'Sweden'),
    TmdbCountry('CH', 'Switzerland'),
    TmdbCountry('TW', 'Taiwan'),
    TmdbCountry('TH', 'Thailand'),
    TmdbCountry('TR', 'Turkey'),
    TmdbCountry('GB', 'United Kingdom'),
    TmdbCountry('US', 'United States'),
  ];

  /// Discover uses server filters. Search pages the filtered ranked results.
  /// TV person credits are cached and paged locally per owner ruling.
  Future<TmdbTitlePage> titlePage({
    required bool isTv,
    int page = 1,
    List<int> genreIds = const [],
    String? countryCode,
    List<String> countryCodes = const [],
    int? yearFrom,
    int? yearTo,
    String sort = 'popularity',
    int? personId,
    bool crew = false,
    String? searchText,
    bool trending = false,
    List<int> keywordIds = const [],
    String? keywordName,
    String? contentClass,
    bool? isReleased,
    String? tag,
    double? minImdb,
    bool instant = false,
    int? searchLimit,
    RequestCancelToken? cancel,
  }) async {
    if (page < 1 || page > 500) throw ArgumentError.value(page, 'page');
    if (!const {
      'popularity',
      'rating',
      'releaseDate',
      'title',
    }.contains(sort)) {
      throw ArgumentError.value(sort, 'sort');
    }
    if (personId != null && personId <= 0) {
      throw ArgumentError.value(personId, 'personId');
    }
    if ((personId != null && searchText != null) ||
        (trending && (personId != null || searchText != null))) {
      throw ArgumentError('Person and search bases are mutually exclusive');
    }
    final normalizedCountries = <String>{
      if (_nonEmptyString(countryCode) != null)
        _nonEmptyString(countryCode)!.toUpperCase(),
      for (final code in countryCodes)
        if (_nonEmptyString(code) != null) _nonEmptyString(code)!.toUpperCase(),
    }.toList()..sort();
    final normalizedContentClass = _nonEmptyString(contentClass);
    final normalizedTag = _nonEmptyString(tag)?.toLowerCase();
    bool matches(TmdbTitle t, {bool checkCountry = true}) =>
        _isAllowedBySafety(t) &&
        genreIds.every(t.genreIds.contains) &&
        (!checkCountry ||
            normalizedCountries.isEmpty ||
            normalizedCountries.any(t.originCountries.contains)) &&
        (yearFrom == null || (t.year != null && t.year! >= yearFrom)) &&
        (yearTo == null || (t.year != null && t.year! <= yearTo)) &&
        (normalizedContentClass == null ||
            t.contentClass == normalizedContentClass) &&
        (normalizedTag == null ||
            t.tags.any((value) => value.toLowerCase() == normalizedTag)) &&
        (minImdb == null || t.rating >= minImdb);

    if (isTv && personId != null) {
      final strict = _isGenoMeta;
      var json = strict ? null : _tvCredits[personId];
      if (json == null) {
        json = await _personCredits(personId, tv: true);
        if (!strict) _tvCredits[personId] = json;
      }
      final seen = <int>{};
      final titles = [
        for (final row
            in (json[crew ? 'crew' : 'cast'] as List? ?? const [])
                .whereType<Map>())
          _title(row.map((k, v) => MapEntry('$k', v)), true),
      ].where((t) => seen.add(t.id) && matches(t)).toList();
      titles.sort((a, b) {
        final comparison = switch (sort) {
          'rating' => () {
            final aRated = a.rating > 0 ? 0 : 1;
            final bRated = b.rating > 0 ? 0 : 1;
            if (aRated != bRated) return aRated.compareTo(bRated);
            final score = b.rating.compareTo(a.rating);
            return score != 0 ? score : b.voteCount.compareTo(a.voteCount);
          }(),
          'releaseDate' => (b.releaseDate ?? '').compareTo(a.releaseDate ?? ''),
          'title' => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
          _ => b.popularity.compareTo(a.popularity),
        };
        return comparison == 0 ? a.id.compareTo(b.id) : comparison;
      });
      final offset = (page - 1) * 20;
      return TmdbTitlePage(
        items: List.unmodifiable(titles.skip(offset).take(20)),
        nextPage: offset + 20 < titles.length && page < 500 ? page + 1 : null,
      );
    }

    final kind = isTv ? 'tv' : 'movie';
    if (searchText != null) {
      final results = await _search(
        searchText,
        kind,
        mapGenres: genreIds.isNotEmpty,
        instant: instant,
        limit: searchLimit,
        cancel: cancel,
      );
      final candidates = results
          .where((t) => matches(t, checkCountry: false))
          .toList();
      var titles = candidates;
      if (normalizedCountries.isNotEmpty) {
        final countries = await Future.wait([
          for (final title in candidates)
            _searchTitleInCountries(kind, title.id, normalizedCountries),
        ]);
        titles = [
          for (var i = 0; i < candidates.length; i++)
            if (countries[i]) candidates[i],
        ];
      }
      final offset = (page - 1) * 20;
      return TmdbTitlePage(
        items: List.unmodifiable(titles.skip(offset).take(20)),
        nextPage: !instant && offset + 20 < titles.length ? page + 1 : null,
      );
    }

    final genoMeta = _isGenoMeta;
    // GenoMeta's trending results only cover a small unindexed slice; route any
    // filtered trending query to /discover/$kind instead of scanning
    // /trending/$kind/week page-by-page (e.g. Western TV chip, genres, years).
    final hasTrendingFilter =
        normalizedCountries.isNotEmpty ||
        genreIds.isNotEmpty ||
        yearFrom != null ||
        yearTo != null ||
        normalizedContentClass != null ||
        isReleased != null ||
        normalizedTag != null ||
        minImdb != null;
    // Sorting by score must query the catalogue/TMDB discover endpoint sorted
    // by rating so users see true highest-rated titles of all time instead of
    // re-sorting the small trending list locally.
    final local =
        trending && sort != 'rating' && !(genoMeta && hasTrendingFilter);
    final normalizedKeywordName = keywordName?.trim().toLowerCase();
    if (keywordName != null && normalizedKeywordName!.isEmpty) {
      throw ArgumentError.value(keywordName, 'keywordName');
    }
    if (genoMeta &&
        !local &&
        keywordIds.isNotEmpty &&
        normalizedKeywordName == null) {
      throw ArgumentError(
        'GenoMeta keyword filters require the keyword display name',
      );
    }
    final date = isTv ? 'first_air_date' : 'primary_release_date';
    final language = _activeLanguage();
    // Live GenoMeta currently enforces single `^[A-Z]{2}$` country values per
    // request, so fan out per country when multiple countries are selected.
    if (genoMeta && !local && normalizedCountries.length > 1) {
      final pages = await Future.wait([
        for (final code in normalizedCountries)
          titlePage(
            isTv: isTv,
            page: page,
            genreIds: genreIds,
            countryCode: code,
            yearFrom: yearFrom,
            yearTo: yearTo,
            sort: sort,
            personId: personId,
            crew: crew,
            keywordIds: keywordIds,
            keywordName: keywordName,
            contentClass: contentClass,
            isReleased: isReleased,
            tag: tag,
            minImdb: minImdb,
            cancel: cancel,
          ),
      ]);
      final seen = <int>{};
      final merged = <TmdbTitle>[];
      var hasMore = false;
      for (final p in pages) {
        if (p.nextPage != null) hasMore = true;
        for (final item in p.items) {
          if (seen.add(item.id)) merged.add(item);
        }
      }
      merged.sort((a, b) {
        final comparison = switch (sort) {
          'rating' => () {
            final aRated = a.rating > 0 ? 0 : 1;
            final bRated = b.rating > 0 ? 0 : 1;
            if (aRated != bRated) return aRated.compareTo(bRated);
            final score = b.rating.compareTo(a.rating);
            return score != 0 ? score : b.voteCount.compareTo(a.voteCount);
          }(),
          'releaseDate' => (b.releaseDate ?? '').compareTo(a.releaseDate ?? ''),
          'title' => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
          _ => b.popularity.compareTo(a.popularity),
        };
        return comparison == 0 ? a.id.compareTo(b.id) : comparison;
      });
      return TmdbTitlePage(
        items: List.unmodifiable(merged),
        nextPage: hasMore && page < 500 ? page + 1 : null,
      );
    }
    var current = page;
    while (true) {
      final json = await _getWithCompatFallback(
        local ? '/trending/$kind/week' : '/discover/$kind',
        {
          'page': '$current',
          if (!local) ...{
            'include_adult': _hideAdult ? 'false' : 'true',
            if (genoMeta && !_hideSoftcore) 'include_softcore': 'true',
            if (genreIds.isNotEmpty) 'with_genres': genreIds.join(','),
            if (!genoMeta && keywordIds.isNotEmpty)
              'with_keywords': keywordIds.join(','),
            if (genoMeta && normalizedKeywordName != null)
              'keyword_name': normalizedKeywordName,
            'content_class': ?normalizedContentClass,
            if (isReleased != null) 'released': isReleased ? 'true' : 'false',
            'tag': ?normalizedTag,
            if (genoMeta && minImdb != null)
              'min_imdb': minImdb.toStringAsFixed(1),
            if (normalizedCountries.isNotEmpty)
              (isTv || !genoMeta)
                  ? 'with_origin_country'
                  : 'with_production_country': normalizedCountries.join('|'),
            if (yearFrom != null) '$date.gte': '$yearFrom-01-01',
            if (yearTo != null) '$date.lte': '$yearTo-12-31',
            if (personId != null) crew ? 'with_crew' : 'with_cast': '$personId',
            'sort_by': switch (sort) {
              'rating' => 'vote_average.desc',
              'releaseDate' => '$date.desc',
              'title' =>
                genoMeta
                    ? 'popularity.desc'
                    : (isTv ? 'name.asc' : 'title.asc'),
              _ => 'popularity.desc',
            },
            if (!genoMeta && sort == 'rating') 'vote_count.gte': '200',
          },
        },
        language: language,
      );
      if (genoMeta && personId != null) {
        final filter = json['person_filter'];
        if (filter is! Map ||
            filter['id'] != personId ||
            filter['role'] != (crew ? 'crew' : 'cast') ||
            json['results'] is! List) {
          throw const ContentSourceFailure.unavailable();
        }
      }
      final total = (json['total_pages'] as num?)?.toInt() ?? 1;
      final next = current < total && current < 500 ? current + 1 : null;
      final rows = (json['results'] as List? ?? const []).whereType<Map>();
      final entries = [
        for (final row in rows)
          row.map((key, value) => MapEntry('$key', value)),
      ];
      final titles = !local
          ? entries
                .map((row) => _title(row, isTv))
                .where(_isAllowedBySafety)
                .toList()
          : (await Future.wait([
              for (final row in entries)
                if (matches(_title(row, isTv), checkCountry: false))
                  _trendingTitleByCountries(row, isTv, normalizedCountries),
            ])).nonNulls.toList();
      if (!local || titles.isNotEmpty || next == null) {
        return TmdbTitlePage(items: List.unmodifiable(titles), nextPage: next);
      }
      current = next;
    }
  }

  Future<TmdbTitle?> _trendingTitleByCountries(
    Map<String, dynamic> row,
    bool isTv,
    List<String> countryCodes,
  ) async {
    if (countryCodes.isNotEmpty && !isTv && row['origin_country'] == null) {
      try {
        final details = await _get('/movie/${row['id']}', {});
        row = {...row, 'origin_country': details['origin_country']};
      } on ContentSourceFailure catch (error) {
        // A trending response can still reference a title the catalogue removed.
        if (error.code == 'provider.not_found') return null;
        rethrow;
      }
    }
    final title = _title(row, isTv);
    return countryCodes.isEmpty ||
            countryCodes.any(title.originCountries.contains)
        ? title
        : null;
  }

  Future<bool> _searchTitleInCountries(
    String kind,
    int id,
    List<String> countryCodes,
  ) async {
    final details = await _get('/$kind/$id', {});
    final origins = details['origin_country'] as List?;
    if (origins != null && origins.isNotEmpty) {
      return countryCodes.any(origins.contains);
    }
    return (details['production_countries'] as List? ?? const [])
        .whereType<Map>()
        .any((country) => countryCodes.contains(country['iso_3166_1']));
  }

  Future<Map<String, dynamic>> _personCredits(
    int id, {
    required bool tv,
  }) async {
    if (id <= 0) throw ArgumentError.value(id, 'personId');
    final strict = _isGenoMeta;
    final json = await _get(
      '/person/$id/${tv ? 'tv' : 'combined'}_credits',
      {},
    );
    if (strict) {
      if (json['id'] != id) throw const ContentSourceFailure.unavailable();
      for (final role in ['cast', 'crew']) {
        final rows = json[role];
        if (rows is! List ||
            rows.any(
              (row) =>
                  row is! Map ||
                  row['id'] is! int ||
                  (row['id'] as int) <= 0 ||
                  (row['media_type'] != 'tv' &&
                      (tv || row['media_type'] != 'movie')),
            )) {
          throw const ContentSourceFailure.unavailable();
        }
      }
    }
    return json;
  }

  /// Counts unique credits for the role used to open the person page.
  Future<({int movies, int tv})> personCreditCounts(
    int personId, {
    bool crew = false,
  }) async {
    final json = await _personCredits(personId, tv: false);
    final rows = (json[crew ? 'crew' : 'cast'] as List? ?? const [])
        .whereType<Map>();
    Set<int> ids(String kind) => {
      for (final row in rows)
        if (row['media_type'] == kind && row['id'] is num)
          (row['id'] as num).toInt(),
    };
    return (movies: ids('movie').length, tv: ids('tv').length);
  }

  Future<TmdbMovieDetails> movie(int id) async {
    final json = await _get('/movie/$id', {
      'append_to_response': 'external_ids,credits,keywords',
    });
    return _parseMovieDetails(id, json);
  }

  /// Single-round-trip GenoMeta `/api/title/movie/{id}` lookup (Phase 04 S44).
  Future<TmdbMovieDetails> movieAggregate(int id, {String? lang}) async {
    final json = await _getAggregate('movie', id, lang: lang);
    return _parseMovieDetails(id, json);
  }

  Future<TmdbTvDetails> tv(int id) async {
    final json = await _get('/tv/$id', {
      'append_to_response': 'external_ids,credits,keywords',
    });
    return _parseTvDetails(id, json);
  }

  /// Single-round-trip GenoMeta `/api/title/tv/{id}` lookup (Phase 04 S44).
  Future<TmdbTvDetails> tvAggregate(int id, {String? lang}) async {
    final json = await _getAggregate('tv', id, lang: lang);
    return _parseTvDetails(id, json);
  }

  String _aggregateRouteKey() =>
      rebase(baseUrl, Uri.parse(baseUrl.origin), domain?.call()).origin;

  bool _isAggregateUnavailable(String routeKey) {
    final until = _aggregateUnavailableUntil[routeKey];
    if (until == null) return false;
    if (_now().isBefore(until)) return true;
    _aggregateUnavailableUntil.remove(routeKey);
    return false;
  }

  Future<Map<String, dynamic>> _getAggregate(
    String kind,
    int id, {
    String? lang,
  }) async {
    final routeKey = _aggregateRouteKey();
    if (_isAggregateUnavailable(routeKey)) {
      throw const ContentSourceFailure.notFound();
    }
    final code = _shortLang(lang ?? _activeLanguage());
    try {
      final json = await _get('/api/title/$kind/$id', {'lang': code});
      if (!_isAggregatePayload(json, kind)) {
        throw const ContentSourceFailure.invalidResponse();
      }
      return json;
    } on ContentSourceFailure catch (error) {
      if (error.code == 'provider.not_found' ||
          (error.code == 'provider.unavailable' &&
              error.cause == HttpStatus.notFound)) {
        _aggregateUnavailableUntil[routeKey] = _now().add(
          _aggregateUnavailableCooldown,
        );
      }
      rethrow;
    }
  }

  static bool _isAggregatePayload(
    Map<String, dynamic> json,
    String expectedKind,
  ) {
    if (json['kind'] == expectedKind) return true;
    final tmdbId = json['tmdb_id'];
    return tmdbId is num && tmdbId.toInt() > 0;
  }

  /// Fetches franchise / collection siblings from `/api/collection/{id}` on
  /// GenoMeta (or `/collection/{id}` on direct TMDB). Returns null on `404` or
  /// `501` so detail screens cleanly omit the row.
  Future<TmdbCollection?> collection(int collectionId) async {
    if (collectionId <= 0) return null;
    final path = _isGenoMeta
        ? '/api/collection/$collectionId'
        : '/collection/$collectionId';
    final Map<String, dynamic> json;
    try {
      json = await _get(path, const {});
    } on ContentSourceFailure catch (error) {
      if (error.code == 'provider.not_found' ||
          (error.code == 'provider.unavailable' && error.cause == 501)) {
        return null;
      }
      rethrow;
    }
    final name =
        _nonEmptyString(json['name']) ??
        _nonEmptyString(json['collection_name']) ??
        '';
    final rawItems =
        (json['items'] as List? ??
                json['results'] as List? ??
                json['parts'] as List? ??
                const [])
            .whereType<Map>();
    final items = <TmdbTitle>[];
    final seen = <String>{};
    for (final row in rawItems) {
      final map = row.map((k, v) => MapEntry('$k', v));
      final rawId = (map['tmdb_id'] as num?)?.toInt() ?? (map['id'] as num?)?.toInt();
      if (rawId == null || rawId <= 0) continue;
      final isTv = map['media_type'] == 'tv' || map['kind'] == 'tv';
      final key = '${isTv ? 'tv' : 'movie'}:$rawId';
      if (!seen.add(key)) continue;
      final parsed = _title(map, isTv);
      if (_isAllowedBySafety(parsed)) {
        items.add(parsed);
      }
    }
    return TmdbCollection(
      id: (json['id'] as num?)?.toInt() ?? collectionId,
      name: name,
      items: List<TmdbTitle>.unmodifiable(items),
    );
  }

  static String _shortLang(String language) =>
      language.trim().toLowerCase().startsWith('fa') ? 'fa' : 'en';

  TmdbMovieDetails _parseMovieDetails(int id, Map<String, dynamic> json) {
    final collection = _parseCollectionRef(json);
    final ratings = _parseAggregateRatings(json);
    return TmdbMovieDetails(
      id: (json['tmdb_id'] as num?)?.toInt() ?? id,
      title: (json['title'] ?? json['name'])?.toString() ?? '',
      year:
          (json['release_year'] as num?)?.toInt() ??
          (json['year'] as num?)?.toInt() ??
          tmdbYearOf(json['release_date']?.toString()),
      posterPath: _nonEmptyString(json['poster_path']),
      backdropPath: _nonEmptyString(json['backdrop_path']),
      logoPath: _nonEmptyString(json['logo_path']),
      overview: _nonEmptyString(json['overview']),
      overviewFa:
          _nonEmptyString(json['overview_fa']) ??
          _nonEmptyString(json['persian_overview']),
      originalLanguage: _nonEmptyString(json['original_language']),
      imdbId: _imdbId(json),
      voteAverage:
          (json['vote_average'] as num?)?.toDouble() ??
          (json['tmdb_rating'] as num?)?.toDouble() ??
          ratings.tmdb,
      imdbRating: ratings.imdb,
      rottenTomatoes: ratings.rt,
      runtimeMinutes:
          (json['runtime'] as num?)?.toInt() ??
          (json['runtime_minutes'] as num?)?.toInt(),
      genres: _genreNames(json),
      genreIds: _namedIds(json['genres']),
      keywords: _parseKeywords(json['keywords'], isTv: false),
      tags: _stringList(json['tags']),
      contentClass: _nonEmptyString(json['content_class']),
      collectionId: collection.id,
      collectionName: collection.name,
      countries: _parseCountries(json, isTv: false),
      people: _people(json),
      tagline: _nonEmptyString(json['tagline']),
    );
  }

  TmdbTvDetails _parseTvDetails(int id, Map<String, dynamic> json) {
    final collection = _parseCollectionRef(json);
    final ratings = _parseAggregateRatings(json);
    final seasons = (json['seasons'] as List? ?? const [])
        .whereType<Map>()
        .where((s) => s['season_number'] is num)
        .map(
          (s) => TmdbSeasonSummary(
            number: (s['season_number'] as num).toInt(),
            name: s['name']?.toString() ?? '',
            episodeCount: (s['episode_count'] as num?)?.toInt() ?? 0,
            posterPath: _nonEmptyString(s['poster_path']),
          ),
        )
        .toList();
    return TmdbTvDetails(
      id: (json['tmdb_id'] as num?)?.toInt() ?? id,
      title: (json['name'] ?? json['title'])?.toString() ?? '',
      year:
          (json['release_year'] as num?)?.toInt() ??
          (json['year'] as num?)?.toInt() ??
          tmdbYearOf(
            (json['first_air_date'] ?? json['release_date'])?.toString(),
          ),
      posterPath: _nonEmptyString(json['poster_path']),
      backdropPath: _nonEmptyString(json['backdrop_path']),
      logoPath: _nonEmptyString(json['logo_path']),
      overview: _nonEmptyString(json['overview']),
      overviewFa:
          _nonEmptyString(json['overview_fa']) ??
          _nonEmptyString(json['persian_overview']),
      originalLanguage: _nonEmptyString(json['original_language']),
      imdbId: _imdbId(json),
      voteAverage:
          (json['vote_average'] as num?)?.toDouble() ??
          (json['tmdb_rating'] as num?)?.toDouble() ??
          ratings.tmdb,
      imdbRating: ratings.imdb,
      rottenTomatoes: ratings.rt,
      genres: _genreNames(json),
      genreIds: _namedIds(json['genres']),
      keywords: _parseKeywords(json['keywords'], isTv: true),
      tags: _stringList(json['tags']),
      contentClass: _nonEmptyString(json['content_class']),
      collectionId: collection.id,
      collectionName: collection.name,
      countries: _parseCountries(json, isTv: true),
      people: _people(json, isTv: true),
      runtimeMinutes:
          (json['runtime_minutes'] as num?)?.toInt() ??
          (json['runtime'] as num?)?.toInt() ??
          (json['episode_run_time'] as List?)
              ?.whereType<num>()
              .firstOrNull
              ?.toInt(),
      seasons: seasons,
    );
  }

  ({int? id, String? name}) _parseCollectionRef(Map<String, dynamic> json) {
    final nested = json['belongs_to_collection'];
    if (nested is Map) {
      final id = (nested['id'] as num?)?.toInt();
      final name = _nonEmptyString(nested['name']);
      if (id != null && id > 0) return (id: id, name: name);
    }
    final directId = (json['collection_id'] as num?)?.toInt();
    if (directId != null && directId > 0) {
      return (id: directId, name: _nonEmptyString(json['collection_name']));
    }
    return (id: null, name: null);
  }

  ({String? imdb, String? rt, double? tmdb}) _parseAggregateRatings(
    Map<String, dynamic> json,
  ) {
    final block = json['ratings'] is Map ? json['ratings'] as Map : null;
    String? fmtImdb(Object? raw) {
      if (raw is num && raw > 0) return raw.toStringAsFixed(1);
      final text = _nonEmptyString(raw);
      return text == null || text == 'N/A' ? null : text;
    }

    String? fmtRt(Object? raw) {
      if (raw is num && raw > 0) return '${raw.round()}%';
      final text = _nonEmptyString(raw);
      if (text == null || text == 'N/A') return null;
      return text.endsWith('%') ? text : '$text%';
    }

    final imdb =
        fmtImdb(block?['imdb_rating']) ??
        fmtImdb(block?['imdb']) ??
        fmtImdb(json['imdb_rating']);
    final rt =
        fmtRt(block?['rt']) ??
        fmtRt(block?['rt_score']) ??
        fmtRt(block?['rotten_tomatoes']) ??
        fmtRt(json['rt_score']) ??
        fmtRt(json['rt']);
    final tmdb =
        (block?['tmdb_rating'] as num?)?.toDouble() ??
        (block?['tmdb'] as num?)?.toDouble();
    return (imdb: imdb, rt: rt, tmdb: tmdb);
  }

  List<TmdbNamedId> _parseKeywords(Object? raw, {required bool isTv}) {
    if (raw is Map) {
      return _namedIds(isTv ? (raw['results'] ?? raw['keywords']) : raw['keywords']);
    }
    if (raw is List) {
      return _namedIds(raw);
    }
    return const [];
  }

  List<TmdbCountry> _parseCountries(
    Map<String, dynamic> json, {
    required bool isTv,
  }) {
    final prod = (json['production_countries'] as List? ?? const [])
        .whereType<Map>()
        .where((c) => c['iso_3166_1'] != null)
        .toList();
    if (!isTv && prod.isNotEmpty) {
      return [
        for (final c in prod)
          TmdbCountry(
            c['iso_3166_1'].toString().trim().toUpperCase(),
            c['name']?.toString() ?? c['iso_3166_1'].toString(),
          ),
      ];
    }
    final origins = (json['origin_country'] as List? ??
            json['origin_countries'] as List? ??
            const [])
        .whereType<String>()
        .map((c) => c.trim().toUpperCase())
        .where((c) => c.isNotEmpty)
        .toList();
    if (origins.isNotEmpty) {
      return [
        for (final code in origins)
          TmdbCountry(
            code,
            prod
                    .where((p) => p['iso_3166_1']?.toString().toUpperCase() == code)
                    .firstOrNull?['name']
                    ?.toString() ??
                code,
          ),
      ];
    }
    return [
      for (final c in prod)
        TmdbCountry(
          c['iso_3166_1'].toString().trim().toUpperCase(),
          c['name']?.toString() ?? c['iso_3166_1'].toString(),
        ),
    ];
  }

  Future<TmdbSeasonDetail> season(int tvId, int seasonNumber) async {
    final json = await _get('/tv/$tvId/season/$seasonNumber', const {});
    final episodes = _parseSeasonEpisodes(json);
    if (_isGenoMeta &&
        episodes.isNotEmpty &&
        episodes.every((e) => e.stillPath == null || e.stillPath!.isEmpty)) {
      final fallbackKey = '${_aggregateRouteKey()}:$tvId:$seasonNumber';
      final until = _seasonLegacyFallbackUntil[fallbackKey];
      final cooledDown = until != null && _now().isBefore(until);
      if (until != null && !cooledDown) {
        _seasonLegacyFallbackUntil.remove(fallbackKey);
      }
      if (!cooledDown) {
        try {
          final liveJson = await _get(
            '/3/tv/$tvId/season/$seasonNumber',
            const {},
          );
          final liveEpisodes = _parseSeasonEpisodes(liveJson);
          final hasStills = liveEpisodes.any(
            (e) => e.stillPath != null && e.stillPath!.isNotEmpty,
          );
          if (hasStills) {
            return TmdbSeasonDetail(
              seasonNumber: seasonNumber,
              name: liveJson['name']?.toString() ?? json['name']?.toString() ?? '',
              episodes: liveEpisodes,
            );
          }
          _seasonLegacyFallbackUntil[fallbackKey] = _now().add(
            _seasonLegacyFallbackCooldown,
          );
        } on Object catch (error, stack) {
          logger?.warn(
            'tmdb legacy season fallback failed: /3/tv/$tvId/season/$seasonNumber',
            error: error,
            stack: stack,
          );
          _seasonLegacyFallbackUntil[fallbackKey] = _now().add(
            _seasonLegacyFallbackCooldown,
          );
        }
      }
    }
    return TmdbSeasonDetail(
      seasonNumber: seasonNumber,
      name: json['name']?.toString() ?? '',
      episodes: episodes,
    );
  }

  static List<TmdbEpisode> _parseSeasonEpisodes(Map<String, dynamic> json) =>
      (json['episodes'] as List? ?? const [])
          .cast<Map<String, dynamic>>()
          .map(
            (e) => TmdbEpisode(
              seasonNumber: (e['season_number'] as num).toInt(),
              episodeNumber: (e['episode_number'] as num).toInt(),
              name: e['name']?.toString() ?? '',
              overview: e['overview']?.toString(),
              runtimeMinutes: (e['runtime'] as num?)?.toInt(),
              stillPath: e['still_path']?.toString(),
              airDate: e['air_date']?.toString(),
            ),
          )
          .toList();

  Future<List<TmdbTitle>> _titlesPage(String path, bool isTv, int page) async {
    final (titles, _) = await _titlesPageWithTotal(path, isTv, page);
    return titles;
  }

  /// Same as the page fetch above but also returns TMDB's `total_pages`, so
  /// callers doing their own multi-page fetch (the catalogue's `browse`)
  /// know when to stop. ch03-p02 addition: ch03-p01's public `trending`/
  /// `popular`/`topRated` return only titles and are unchanged; the
  /// catalogue calls these `*WithTotal` variants instead. See decisions.md.
  Future<(List<TmdbTitle>, int)> _titlesPageWithTotal(
    String path,
    bool isTv,
    int page,
  ) async {
    final json = await _get(path, {'page': '$page'});
    final results = (json['results'] as List? ?? const [])
        .cast<Map<String, dynamic>>();
    final totalPages = (json['total_pages'] as num?)?.toInt() ?? 1;
    return (
      [
        for (final r in results)
          if (_title(r, isTv) case final parsed when _isAllowedBySafety(parsed))
            parsed,
      ],
      totalPages,
    );
  }

  Future<(List<TmdbTitle>, int)> trendingWithTotal({
    required bool isTv,
    int page = 1,
  }) => _titlesPageWithTotal(
    '/trending/${isTv ? 'tv' : 'movie'}/week',
    isTv,
    page,
  );

  /// Movies with a digital (4) or physical (5) release on or before today, most popular first. Titles
  /// still in cinemas or not out yet have no such release, so Home never shows an unreleased film.
  Future<(List<TmdbTitle>, int)> releasedMoviesWithTotal({int page = 1}) async {
    final today = _now();
    final genoMeta = _isGenoMeta;
    final year = today.year.toString().padLeft(4, '0');
    final json = await _getWithCompatFallback('/discover/movie', {
      'page': '$page',
      'include_adult': _hideAdult ? 'false' : 'true',
      if (!_hideSoftcore) 'include_softcore': 'true',
      'sort_by': 'popularity.desc',
      if (genoMeta)
        'primary_release_date.lte': '$year-12-31'
      else ...{
        'with_release_type': '4|5',
        'release_date.lte':
            '$year-${today.month.toString().padLeft(2, '0')}-${today.day.toString().padLeft(2, '0')}',
        'vote_count.gte': '20',
      },
    });
    final results = (json['results'] as List? ?? const [])
        .cast<Map<String, dynamic>>();
    final totalPages = (json['total_pages'] as num?)?.toInt() ?? 1;
    return (
      [
        for (final r in results)
          if (_title(r, false) case final parsed
              when _isAllowedBySafety(parsed))
            parsed,
      ],
      totalPages,
    );
  }

  Future<(List<TmdbTitle>, int)> popularWithTotal({
    required bool isTv,
    int page = 1,
  }) => _titlesPageWithTotal('/${isTv ? 'tv' : 'movie'}/popular', isTv, page);

  Future<(List<TmdbTitle>, int)> topRatedWithTotal({
    required bool isTv,
    int page = 1,
  }) => _titlesPageWithTotal('/${isTv ? 'tv' : 'movie'}/top_rated', isTv, page);

  TmdbTitle _title(Map<String, dynamic> r, bool isTv) => TmdbTitle(
    id: ((r['tmdb_id'] ?? r['id']) as num).toInt(),
    isTv: isTv,
    title:
        (isTv ? (r['name'] ?? r['title']) : (r['title'] ?? r['name']))
            ?.toString() ??
        '',
    year:
        (r['release_year'] as num?)?.toInt() ??
        tmdbYearOf(
          (isTv ? r['first_air_date'] : r['release_date'])?.toString(),
        ),
    releaseDate: (isTv ? r['first_air_date'] : r['release_date'])?.toString(),
    posterPath: _nonEmptyString(r['poster_path']),
    backdropPath: _nonEmptyString(r['backdrop_path']),
    overview: _nonEmptyString(r['overview']),
    imdbId: _nonEmptyString(r['imdb_id']),
    genreIds: List.unmodifiable(
      (r['genre_ids'] as List? ?? const []).whereType<num>().map(
        (n) => n.toInt(),
      ),
    ),
    originCountries: List.unmodifiable(
      (r['origin_country'] as List? ??
              r['origin_countries'] as List? ??
              const [])
          .whereType<String>()
          .map((c) => c.trim().toUpperCase())
          .where((c) => c.isNotEmpty),
    ),
    popularity:
        (r['popularity'] as num?)?.toDouble() ??
        (r['tmdb_popularity'] as num?)?.toDouble() ??
        0,
    rating:
        (r['vote_average'] as num?)?.toDouble() ??
        (r['tmdb_rating'] as num?)?.toDouble() ??
        (r['imdb_rating'] as num?)?.toDouble() ??
        0,
    voteCount:
        (r['vote_count'] as num?)?.toInt() ??
        (r['tmdb_votes'] as num?)?.toInt() ??
        0,
    contentClass: _nonEmptyString(r['content_class']),
    tags: _stringList(r['tags']),
    collectionId: (r['collection_id'] as num?)?.toInt(),
    collectionName: _nonEmptyString(r['collection_name']),
    adult: r['adult'] == true,
    softcore: r['softcore'] == true,
  );

  String? _imdbId(Map<String, dynamic> json) {
    final direct = _nonEmptyString(json['imdb_id']);
    if (direct != null) return direct;
    return _nonEmptyString((json['external_ids'] as Map?)?['imdb_id']);
  }

  List<String> _genreNames(Map<String, dynamic> json) {
    final raw = json['genres'] as List? ?? const [];
    final out = <String>[];
    for (final entry in raw) {
      if (entry is String && entry.trim().isNotEmpty) {
        out.add(entry.trim());
      } else if (entry is Map) {
        final name = entry['name']?.toString().trim() ?? '';
        if (name.isNotEmpty) out.add(name);
      }
    }
    return out;
  }

  List<TmdbNamedId> _namedIds(Object? value) => (value as List? ?? const [])
      .whereType<Map>()
      .where((entry) => entry['id'] is num && entry['name'] != null)
      .map(
        (entry) =>
            TmdbNamedId((entry['id'] as num).toInt(), entry['name'].toString()),
      )
      .toList();

  List<TmdbPerson> _people(Map<String, dynamic> json, {bool isTv = false}) {
    final credits = json['credits'] as Map?;
    final crew = (credits?['crew'] as List? ?? json['directors'] as List? ?? const [])
        .whereType<Map>();
    final cast = (credits?['cast'] as List? ?? json['cast'] as List? ?? const [])
        .whereType<Map>();
    final hasDirectorJob = crew.any((p) => p['job'] == 'Director');
    final directors = hasDirectorJob
        ? crew.where((p) => p['job'] == 'Director')
        : (json['directors'] is List ? crew : const <Map>[]);
    final leads = directors.isNotEmpty
        ? directors
        : (isTv
              ? (json['created_by'] as List? ?? const []).whereType<Map>()
              : const <Map>[]);
    TmdbPerson person(Map p, String role, {bool isCrew = false}) => TmdbPerson(
      p['name']?.toString() ?? '',
      role,
      _nonEmptyString(p['profile_path']),
      id:
          (p['tmdb_person_id'] as num?)?.toInt() ??
          (p['id'] is num ? (p['id'] as num).toInt() : null),
      imdbId:
          _nonEmptyString(p['person_id']) ?? _nonEmptyString(p['imdb_id']),
      isCrew: isCrew,
    );
    final result = <TmdbPerson>[
      for (final p in leads)
        if (p['name'] != null)
          person(
            p,
            directors.isNotEmpty ? 'Director' : 'Creator',
            isCrew: true,
          ),
      for (final p in cast.take(20))
        if (p['name'] != null)
          person(
            p,
            _nonEmptyString(p['character']) ??
                _nonEmptyString(p['role']) ??
                'Cast',
          ),
    ];
    if (result.isEmpty && json['people'] is List) {
      return _parseSearchPeople(json['people']);
    }
    return result;
  }

  static String? _nonEmptyString(Object? value) {
    final s = value?.toString().trim();
    return (s == null || s.isEmpty) ? null : s;
  }

  static List<String> _stringList(Object? value) => List<String>.unmodifiable([
    for (final entry in (value as List? ?? const []).whereType<String>())
      if (entry.trim().isNotEmpty) entry.trim(),
  ]);

  /// The plot in Persian (`fa-IR`), for Farsi mode only; everything else
  /// stays `en-US`. Null when TMDB has no Persian plot.
  Future<String?> overviewFa(int id, {required bool isTv}) async {
    final json = await _get(
      '/${isTv ? 'tv' : 'movie'}/$id',
      const {},
      language: 'fa-IR',
    );
    final text = json['overview']?.toString().trim();
    return text == null || text.isEmpty ? null : text;
  }

  /// Fresh / keep ages of a saved answer (CLIENT_CACHE_PLAN.md section 3);
  /// null = never saved on disk.
  static ({Duration fresh, Duration keep})? _ages(
    String path,
    Map<String, String> query,
  ) {
    final page = int.tryParse(query['page'] ?? '1') ?? 1;
    const week = Duration(days: 7), month = Duration(days: 30);
    if (path.startsWith('/search/')) {
      return page == 1 ? (fresh: const Duration(hours: 1), keep: week) : null;
    }
    if (path.startsWith('/discover/')) {
      return page <= 2
          ? (fresh: const Duration(minutes: 30), keep: week)
          : null;
    }
    if (path.startsWith('/trending/')) {
      return page <= 2 ? (fresh: Duration.zero, keep: week) : null;
    }
    if (RegExp(r'^/(movie|tv)/(popular|top_rated)$').hasMatch(path)) {
      return page <= 2
          ? (fresh: const Duration(minutes: 10), keep: week)
          : null;
    }
    // Existing catalogue snapshots may omit seasons and episode stills.
    if (RegExp(r'^/3/tv/\d+/season/\d+$').hasMatch(path)) {
      return (fresh: const Duration(hours: 12), keep: month);
    }
    if (RegExp(r'^/tv/\d+(?:/season/\d+)?$').hasMatch(path)) {
      return (fresh: Duration.zero, keep: month);
    }
    if (RegExp(r'^/(movie|tv)/\d+').hasMatch(path)) {
      return (fresh: const Duration(hours: 12), keep: month);
    }
    if (path.startsWith('/api/title/') ||
        path.startsWith('/api/collection/') ||
        path.startsWith('/collection/')) {
      return (fresh: const Duration(hours: 12), keep: month);
    }
    if (RegExp(r'^/(genre|person|configuration)').hasMatch(path)) {
      return (fresh: week, keep: month);
    }
    return null;
  }

  bool get _isGenoMeta {
    final base = rebase(baseUrl, Uri.parse(baseUrl.origin), domain?.call());
    return base.path == cataloguePath || base.path.endsWith(cataloguePath);
  }

  static bool _isHttpBadRequest(ContentSourceFailure error) =>
      error.code == 'provider.unavailable' &&
      error.cause == HttpStatus.badRequest;

  Future<Map<String, dynamic>> _getWithCompatFallback(
    String path,
    Map<String, String> query, {
    String language = 'en-US',
    RequestCancelToken? cancel,
  }) async {
    try {
      return await _get(path, query, language: language, cancel: cancel);
    } on ContentSourceFailure catch (error) {
      if (!_isHttpBadRequest(error) ||
          !query.keys.any(_newerOptionalQueryParams.contains)) {
        rethrow;
      }
      final fallback = <String, String>{
        for (final entry in query.entries)
          if (!_newerOptionalQueryParams.contains(entry.key))
            entry.key: entry.value,
      };
      return _get(path, fallback, language: language, cancel: cancel);
    }
  }

  Future<Map<String, dynamic>> _get(
    String path,
    Map<String, String> query, {
    String language = 'en-US',
    RequestCancelToken? cancel,
  }) {
    if (cancel?.isCancelled == true) {
      return Future<Map<String, dynamic>>.error(
        const RequestCancelledException(),
      );
    }
    final base = rebase(baseUrl, Uri.parse(baseUrl.origin), domain?.call());
    final apiRoot = path.startsWith('/api/');
    final rootPath = apiRoot || path.startsWith('/3/');
    final params = {...query, if (!apiRoot) 'language': language};
    final uri = base.replace(
      path: rootPath ? path : '${base.path}$path',
      queryParameters: params.isEmpty ? null : params,
    );
    // The key keeps no host: the same answer is found on every route.
    String keyFor(Map<String, String> values) =>
        '$path?${(values.entries.toList()..sort((a, b) => a.key.compareTo(b.key))).map((e) => '${e.key}=${e.value}').join('&')}';
    final home =
        path == '/discover/movie' && params['with_release_type'] == '4|5';
    final strictPerson =
        base.path.endsWith(cataloguePath) &&
        (params.containsKey('with_cast') ||
            params.containsKey('with_crew') ||
            (path.startsWith('/person/') && path.endsWith('_credits')));
    final rawKey = keyFor(
      home
          ? (Map<String, String>.of(params)..remove('release_date.lte'))
          : params,
    );
    // Coalesce simultaneous Known For and grid loads, but never replay
    // person results from another host or a previous credit snapshot.
    final key = strictPerson ? 'person-v1:${base.origin}:$rawKey' : rawKey;
    final legacyKeys = <String>[];
    if (home) {
      for (var day = 0; day <= 7; day++) {
        final date = _now().subtract(Duration(days: day));
        final value =
            '${date.year.toString().padLeft(4, '0')}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
        legacyKeys.add(keyFor({...params, 'release_date.lte': value}));
      }
    }
    final hit = _cache[key];
    Map<String, dynamic>? staleMemory;
    String? staleEtag;
    if (hit != null) {
      final age = _now().difference(hit.at);
      if (age < hit.ttl) return Future.value(hit.json);
      if (age <= _staleMemoryKeep) {
        staleMemory = hit.json;
        staleEtag = hit.etag;
      } else {
        _cache.remove(key);
      }
    }
    final ages = disk == null || strictPerson ? null : _ages(path, query);
    var entry = _inFlight[key];
    if (entry == null) {
      final upstreamCancel = cancel == null ? null : RequestCancelToken();
      late final _InFlightRequest created;
      final future =
          _load(
            uri,
            key,
            path,
            ages,
            legacyKeys,
            staleMemory: staleMemory,
            staleEtag: staleEtag,
            cancel: upstreamCancel,
          ).whenComplete(() {
            if (identical(_inFlight[key], created)) {
              _inFlight.remove(key);
            }
          });
      created = _InFlightRequest(future, upstreamCancel);
      _inFlight[key] = created;
      entry = created;
    }
    if (cancel == null) {
      entry.waiters++;
      return entry.future;
    }
    final activeEntry = entry;
    activeEntry.waiters++;
    var released = false;
    void release() {
      if (released) return;
      released = true;
      activeEntry.waiters--;
      if (activeEntry.waiters <= 0) {
        if (identical(_inFlight[key], activeEntry)) {
          _inFlight.remove(key);
        }
        activeEntry.cancel?.cancel();
      }
    }

    final unregister = cancel.onCancel(release);
    return Future.any<Map<String, dynamic>>([
      activeEntry.future,
      cancel.whenCancelled.then<Map<String, dynamic>>(
        (_) => throw const RequestCancelledException(),
      ),
    ]).whenComplete(() {
      unregister();
      if (!released) {
        released = true;
        activeEntry.waiters--;
      }
    });
  }

  static ({Map<String, dynamic> payload, String? etag}) _unpackCached(Map raw) {
    final etag = _nonEmptyString(raw[_etagField]);
    final payload = <String, dynamic>{
      for (final entry in raw.entries)
        if ('${entry.key}' != _etagField) '${entry.key}': entry.value,
    };
    return (payload: payload, etag: etag);
  }

  static Map<String, dynamic> _packCached(
    Map<String, dynamic> payload,
    String? etag,
  ) => {
    ...payload,
    if (etag != null && etag.isNotEmpty) _etagField: etag,
  };

  /// Order after memory: disk fresh, disk stale (refreshed behind), network;
  /// a transient network failure (e.g. HTTP 503) falls back to a stale memory
  /// or disk copy still inside `keep`.
  Future<Map<String, dynamic>> _load(
    Uri uri,
    String key,
    String path,
    ({Duration fresh, Duration keep})? ages,
    List<String> legacyKeys, {
    Map<String, dynamic>? staleMemory,
    String? staleEtag,
    RequestCancelToken? cancel,
  }) async {
    if (ages == null) {
      try {
        final fetched = await _fetch(
          uri,
          key,
          path,
          ifNoneMatch: staleEtag,
          cachedFallback: staleMemory,
          cancel: cancel,
        );
        return fetched.payload;
      } on RequestCancelledException {
        rethrow;
      } on Object catch (error, stack) {
        if (staleMemory != null && isTransientMetadataError(error)) {
          logger?.warn(
            'tmdb network failed, stale memory copy used: $path',
            error: error,
            stack: stack,
          );
          return staleMemory;
        }
        rethrow;
      }
    }
    var saved = await disk!.read(key);
    for (final oldKey in legacyKeys) {
      if (saved != null) break;
      saved = await disk!.read(oldKey);
    }
    final json = saved?.json;
    final usableSaved =
        saved != null &&
        json is Map &&
        !_isEmptyGenrePayload(path, json);
    Map<String, dynamic>? savedPayload;
    String? savedEtag;
    if (usableSaved) {
      final unpacked = _unpackCached(json);
      savedPayload = unpacked.payload;
      savedEtag = unpacked.etag;
      final age = _now().difference(saved.savedAt);
      if (age <= ages.keep) {
        if (age < ages.fresh) {
          _remember(key, path, savedPayload, etag: savedEtag);
          return savedPayload;
        }
        final mustRefresh =
            path.startsWith('/trending/') ||
            RegExp(r'^/tv/\d+(?:/season/\d+)?$').hasMatch(path);
        if (!mustRefresh) {
          _remember(key, path, savedPayload, etag: savedEtag);
          if (_refreshing.add(key)) {
            unawaited(
              _fetchAndSave(
                    uri,
                    key,
                    path,
                    ifNoneMatch: savedEtag ?? staleEtag,
                    cachedFallback: savedPayload,
                  )
                  .then<void>(
                    (_) {},
                    onError: (Object e, StackTrace s) {
                      logger?.warn(
                        'tmdb refresh failed: $path',
                        error: e,
                        stack: s,
                      );
                    },
                  )
                  .whenComplete(() => _refreshing.remove(key)),
            );
          }
          return savedPayload;
        }
      }
    }
    try {
      return await _fetchAndSave(
        uri,
        key,
        path,
        ifNoneMatch: savedEtag ?? staleEtag,
        cachedFallback: savedPayload ?? staleMemory,
        cancel: cancel,
      );
    } on RequestCancelledException {
      rethrow;
    } on Object catch (error, stack) {
      if (usableSaved &&
          savedPayload != null &&
          _now().difference(saved.savedAt) <= ages.keep) {
        logger?.warn(
          'tmdb network failed, saved copy used: $path',
          error: error,
          stack: stack,
        );
        return savedPayload;
      }
      if (staleMemory != null && isTransientMetadataError(error)) {
        logger?.warn(
          'tmdb network failed, stale memory copy used: $path',
          error: error,
          stack: stack,
        );
        return staleMemory;
      }
      rethrow;
    }
  }

  static bool _isEmptyGenrePayload(String path, Map json) {
    if (!path.startsWith('/genre/')) return false;
    final list = json['genres'];
    return list is! List || list.isEmpty;
  }

  Future<Map<String, dynamic>> _fetchAndSave(
    Uri uri,
    String key,
    String path, {
    String? ifNoneMatch,
    Map<String, dynamic>? cachedFallback,
    RequestCancelToken? cancel,
  }) async {
    final fetched = await _fetch(
      uri,
      key,
      path,
      ifNoneMatch: ifNoneMatch,
      cachedFallback: cachedFallback,
      cancel: cancel,
    );
    if (!_isEmptyGenrePayload(path, fetched.payload)) {
      // Refresh disk timestamp in place on 304 Not Modified or write new body
      // with `_etag` stored inside the cached JSON payload (Phase 04 S45).
      await disk!.write(key, _packCached(fetched.payload, fetched.etag));
    }
    return fetched.payload;
  }

  void _remember(
    String key,
    String path,
    Map<String, dynamic> json, {
    String? etag,
  }) {
    if (_isEmptyGenrePayload(path, json)) return;
    final ttl = path.startsWith('/genre/')
        ? _genresTtl
        : _detailPath.hasMatch(path)
        ? _detailTtl
        : _listTtl;
    _cache.remove(key);
    _cache[key] = (at: _now(), ttl: ttl, json: json, etag: etag);
    if (_cache.length > _maxCached) _cache.remove(_cache.keys.first);
  }

  Future<({Map<String, dynamic> payload, String? etag, bool notModified})>
  _fetch(
    Uri uri,
    String key,
    String path, {
    String? ifNoneMatch,
    Map<String, dynamic>? cachedFallback,
    RequestCancelToken? cancel,
  }) async {
    if (cancel?.isCancelled == true) {
      throw const RequestCancelledException();
    }
    final useIfNoneMatch = cachedFallback != null ? ifNoneMatch : null;
    ConditionalJsonResponse response;
    if (fetchConditionalJson != null) {
      response = await fetchConditionalJson!(
        uri,
        ifNoneMatch: useIfNoneMatch,
        cancel: cancel,
      );
    } else if (fetchJson != null) {
      // Route-managed calls (MetadataRoutes) already run under their own
      // ResilientHttpScheduler, retries, and backup-route fallback; do not wrap
      // them in a second outer 8s scheduler timeout.
      response = (json: await fetchJson!(uri), etag: null, notModified: false);
    } else if (http.runtimeType == ProviderHttp &&
        (disk != null || useIfNoneMatch != null)) {
      final guard = MetadataRetryGuard();
      response = await runZoned<Future<ConditionalJsonResponse>>(
        () => _scheduler.run<ConditionalJsonResponse>(
          host: uri.authority,
          cancel: cancel,
          isRetryable: (error) =>
              !guard.handledByRoute && isTransientMetadataError(error),
          retryAfterOf: metadataRetryAfter,
          task: (attemptCancel) => _fetchDirectConditional(
            uri,
            ifNoneMatch: useIfNoneMatch,
            cancel: attemptCancel,
          ),
        ),
        zoneValues: <Object, Object?>{
          metadataRetryGuardZoneKey: guard,
          providerHttpNoInternalRetryZoneKey: true,
        },
      );
    } else {
      final guard = MetadataRetryGuard();
      final raw = await runZoned<Future<Object?>>(
        () => _scheduler.run<Object?>(
          host: uri.authority,
          cancel: cancel,
          isRetryable: (error) =>
              !guard.handledByRoute && isTransientMetadataError(error),
          retryAfterOf: metadataRetryAfter,
          task: (attemptCancel) async {
            if (cancel == null) {
              if (http.runtimeType == ProviderHttp) {
                final text = await http.getText(uri);
                if (text == null) return null;
                return decodeJsonPayload(text);
              }
              return http.getJson(uri);
            }
            return http.getJsonWithCancel(
              uri,
              cancel: attemptCancel,
              retryOnNetworkError: false,
            );
          },
        ),
        zoneValues: <Object, Object?>{
          metadataRetryGuardZoneKey: guard,
          providerHttpNoInternalRetryZoneKey: true,
        },
      );
      response = (json: raw, etag: null, notModified: false);
    }
    if (cancel?.isCancelled == true) {
      throw const RequestCancelledException();
    }
    if (response.notModified) {
      if (cachedFallback == null) {
        throw const ContentSourceFailure.invalidResponse();
      }
      final etag = response.etag ?? useIfNoneMatch;
      if (!key.startsWith('person-v1:')) {
        _remember(key, path, cachedFallback, etag: etag);
      }
      return (payload: cachedFallback, etag: etag, notModified: true);
    }
    final rawJson = response.json;
    final json = rawJson is String ? await decodeJsonPayload(rawJson) : rawJson;
    if (json is! Map) throw const ContentSourceFailure.invalidResponse();
    final result = <String, dynamic>{
      for (final e in json.entries)
        if ('${e.key}' != _etagField) '${e.key}': e.value,
    };
    if (!key.startsWith('person-v1:')) {
      _remember(key, path, result, etag: response.etag);
    }
    return (payload: result, etag: response.etag, notModified: false);
  }

  Future<ConditionalJsonResponse> _fetchDirectConditional(
    Uri uri, {
    String? ifNoneMatch,
    RequestCancelToken? cancel,
  }) async {
    if (cancel?.isCancelled == true) {
      throw const RequestCancelledException();
    }
    final abort = Completer<void>();
    final unregister = cancel?.onCancel(() {
      if (!abort.isCompleted) abort.complete();
    });
    try {
      final client = _ensureConditionalHttp();
      final req = http_pkg.AbortableRequest(
        'GET',
        uri,
        abortTrigger: abort.future,
      )..headers[HttpHeaders.acceptEncodingHeader] = 'gzip';
      if (ifNoneMatch != null && ifNoneMatch.isNotEmpty) {
        req.headers[HttpHeaders.ifNoneMatchHeader] = ifNoneMatch;
      }
      if (cancel?.isCancelled == true) {
        if (!abort.isCompleted) abort.complete();
        throw const RequestCancelledException();
      }
      final res = await client.send(req);
      final etag = _nonEmptyString(res.headers[HttpHeaders.etagHeader]);
      if (res.statusCode == HttpStatus.notModified) {
        await res.stream.listen(null).cancel();
        return (json: null, etag: etag ?? ifNoneMatch, notModified: true);
      }
      if (res.statusCode == HttpStatus.unauthorized ||
          res.statusCode == HttpStatus.forbidden) {
        await res.stream.listen(null).cancel();
        throw ContentSourceFailure.authRequired(
          'The provider rejected the request (HTTP ${res.statusCode}).',
          res.statusCode,
        );
      }
      if (res.statusCode == HttpStatus.notFound) {
        await res.stream.listen(null).cancel();
        throw const ContentSourceFailure.notFound();
      }
      if (res.statusCode == HttpStatus.tooManyRequests) {
        final retryAfter = parseRetryAfter(
          res.headers[HttpHeaders.retryAfterHeader],
        );
        await res.stream.listen(null).cancel();
        throw ContentSourceFailure.quotaReached(429, retryAfter);
      }
      if (res.statusCode >= 400) {
        final retryAfter = parseRetryAfter(
          res.headers[HttpHeaders.retryAfterHeader],
        );
        await res.stream.listen(null).cancel();
        throw ContentSourceFailure.unavailable(res.statusCode, retryAfter);
      }
      final bytes = await res.stream.toBytes();
      if (cancel?.isCancelled == true) {
        throw const RequestCancelledException();
      }
      final decoded = await decodeJsonPayload(
        utf8.decode(bytes, allowMalformed: false).replaceFirst('\uFEFF', ''),
      );
      return (json: decoded, etag: etag, notModified: false);
    } on RequestCancelledException {
      rethrow;
    } on ContentSourceFailure {
      rethrow;
    } on FormatException catch (error) {
      throw ContentSourceFailure.invalidResponse(error);
    } on Object catch (error) {
      if (cancel?.isCancelled == true) {
        throw const RequestCancelledException();
      }
      throw ContentSourceFailure.network(error);
    } finally {
      unregister?.call();
    }
  }
}

Future<Object?> _decodeJsonInIsolate(String body) =>
    Isolate.run(() => jsonDecode(body));

final class _InFlightRequest {
  _InFlightRequest(this.future, this.cancel);

  final Future<Map<String, dynamic>> future;
  final RequestCancelToken? cancel;
  int waiters = 0;
}
