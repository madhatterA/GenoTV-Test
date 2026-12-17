import 'dart:async';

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
        rebase;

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
    this.disk,
    this.logger,
    DateTime Function() clock = DateTime.now,
    ResilientHttpScheduler? scheduler,
    BoundedRetryPolicy? retryPolicy,
  }) : baseUrl = baseUrl ?? Uri.parse(builtInMetaRoute),
       _now = clock,
       _scheduler =
           scheduler ??
           ResilientHttpScheduler.metadata(policy: retryPolicy, now: clock);

  /// The user's Title API domain for TMDB, read on every request (phase 14).
  final Uri? Function()? domain;

  /// Active browse/discover locale (`en-US` when unset).
  final String Function()? locale;

  /// Saved answers that survive a restart (CLIENT_CACHE_PLAN.md C2).
  final JsonDiskCache? disk;
  final AppLogger? logger;

  final DateTime Function() _now;
  final ResilientHttpScheduler _scheduler;
  final _refreshing = <String>{};

  /// Same URL (query and language included) already in flight: one request.
  final _inFlight = <String, _InFlightRequest>{};

  /// Successful responses only, oldest first; errors and empty genres are
  /// never stored. Expired entries are kept briefly for stale-while-revalidate
  /// fallback on transient 503/network failures.
  final _cache =
      <String, ({DateTime at, Duration ttl, Map<String, dynamic> json})>{};
  static const _maxCached = 200;
  static const _listTtl = Duration(minutes: 10);
  static const _detailTtl = Duration(minutes: 10);
  static const _genresTtl = Duration(hours: 24);
  static const _staleMemoryKeep = Duration(days: 7);
  static final _detailPath = RegExp(
    r'^/(movie|tv)/\d+|^/(genre|configuration)',
  );

  final ProviderHttp http;
  final Future<Object?> Function(Uri)? fetchJson;
  final Uri baseUrl;

  Future<List<TmdbTitle>> trending({required bool isTv, int page = 1}) =>
      _titlesPage('/trending/${isTv ? 'tv' : 'movie'}/week', isTv, page);

  Future<List<TmdbTitle>> popular({required bool isTv, int page = 1}) =>
      _titlesPage('/${isTv ? 'tv' : 'movie'}/popular', isTv, page);

  Future<List<TmdbTitle>> topRated({required bool isTv, int page = 1}) =>
      _titlesPage('/${isTv ? 'tv' : 'movie'}/top_rated', isTv, page);

  /// Maximum outgoing query length sent to search backends (P15).
  static const int maxSearchQueryLength = 100;

  /// "Inception" and " inception  " are one address for the cache and the relay.
  /// Long queries are normalized and safely clamped to [maxSearchQueryLength]
  /// characters without splitting UTF-16 surrogate pairs.
  static String normalizeSearchQuery(String text) {
    final cleaned = text.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    if (cleaned.length <= maxSearchQueryLength) return cleaned;
    var end = maxSearchQueryLength;
    if (end > 0 && (cleaned.codeUnitAt(end - 1) & 0xFC00) == 0xD800) {
      end--;
    }
    return cleaned.substring(0, end).trimRight();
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
    final json = await _get('/api/search', {
      'q': normalized,
      'mode': instant ? 'instant' : 'full',
      'type': type,
      'limit': '$effectiveLimit',
    }, cancel: cancel);
    final hits = (json['media'] as List? ?? const []).whereType<Map>();
    final genreIds = {
      if (mapGenres && hits.isNotEmpty)
        for (final genre in await genres(isTv: type == 'tv'))
          genre.name.toLowerCase(): genre.id,
    };
    final seen = <String>{};
    return [
      for (final row in hits)
        if (row['tmdb_id'] is int &&
            (row['media_type'] == 'movie' || row['media_type'] == 'tv') &&
            row['title'] is String &&
            seen.add('${row['media_type']}:${row['tmdb_id']}'))
          TmdbTitle(
            id: row['tmdb_id'] as int,
            isTv: row['media_type'] == 'tv',
            title: row['title'] as String,
            year: row['release_year'] as int?,
            posterPath: row['poster_path'] as String?,
            imdbId: (row['imdb_id'] as String?)?.isNotEmpty == true
                ? row['imdb_id'] as String
                : null,
            genreIds: [
              for (final name
                  in (row['genres'] as List? ?? const []).whereType<String>())
                ?genreIds[name.toLowerCase()],
            ],
            rating:
                (row['tmdb_rating'] as num?)?.toDouble() ??
                (row['imdb_rating'] as num?)?.toDouble() ??
                0,
          ),
    ];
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
    int? yearFrom,
    int? yearTo,
    String sort = 'popularity',
    int? personId,
    bool crew = false,
    String? searchText,
    bool trending = false,
    List<int> keywordIds = const [],
    String? keywordName,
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
    bool matches(TmdbTitle t, {bool checkCountry = true}) =>
        genreIds.every(t.genreIds.contains) &&
        (!checkCountry ||
            countryCode == null ||
            t.originCountries.contains(countryCode)) &&
        (yearFrom == null || (t.year != null && t.year! >= yearFrom)) &&
        (yearTo == null || (t.year != null && t.year! <= yearTo));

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
      if (countryCode != null) {
        final countries = await Future.wait([
          for (final title in candidates)
            _searchTitleInCountry(kind, title.id, countryCode),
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
        countryCode != null ||
        genreIds.isNotEmpty ||
        yearFrom != null ||
        yearTo != null;
    final local = trending && !(genoMeta && hasTrendingFilter);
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
    var current = page;
    while (true) {
      final json = await _get(
        local ? '/trending/$kind/week' : '/discover/$kind',
        {
          'page': '$current',
          if (!local) ...{
            'include_adult': 'false',
            if (genreIds.isNotEmpty) 'with_genres': genreIds.join(','),
            if (!genoMeta && keywordIds.isNotEmpty)
              'with_keywords': keywordIds.join(','),
            if (genoMeta && normalizedKeywordName != null)
              'keyword_name': normalizedKeywordName,
            (isTv || !genoMeta)
                    ? 'with_origin_country'
                    : 'with_production_country':
                ?countryCode,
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
          ? entries.map((row) => _title(row, isTv)).toList()
          : (await Future.wait([
              for (final row in entries)
                if (matches(_title(row, isTv), checkCountry: false))
                  _trendingTitleByCountry(row, isTv, countryCode),
            ])).nonNulls.toList();
      if (!local || titles.isNotEmpty || next == null) {
        return TmdbTitlePage(items: List.unmodifiable(titles), nextPage: next);
      }
      current = next;
    }
  }

  Future<TmdbTitle?> _trendingTitleByCountry(
    Map<String, dynamic> row,
    bool isTv,
    String? countryCode,
  ) async {
    if (countryCode != null && !isTv && row['origin_country'] == null) {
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
    return countryCode == null || title.originCountries.contains(countryCode)
        ? title
        : null;
  }

  Future<bool> _searchTitleInCountry(
    String kind,
    int id,
    String countryCode,
  ) async {
    final details = await _get('/$kind/$id', {});
    final origins = details['origin_country'] as List?;
    if (origins != null && origins.isNotEmpty) {
      return origins.contains(countryCode);
    }
    return (details['production_countries'] as List? ?? const [])
        .whereType<Map>()
        .any((country) => country['iso_3166_1'] == countryCode);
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
    return TmdbMovieDetails(
      id: id,
      title: json['title']?.toString() ?? '',
      year: tmdbYearOf(json['release_date']?.toString()),
      posterPath: json['poster_path']?.toString(),
      backdropPath: json['backdrop_path']?.toString(),
      overview: json['overview']?.toString(),
      originalLanguage: json['original_language'] as String?,
      imdbId: _imdbId(json),
      voteAverage: (json['vote_average'] as num?)?.toDouble(),
      runtimeMinutes: (json['runtime'] as num?)?.toInt(),
      genres: _genreNames(json),
      genreIds: _namedIds(json['genres']),
      keywords: _namedIds((json['keywords'] as Map?)?['keywords']),
      countries: (json['production_countries'] as List? ?? const [])
          .whereType<Map>()
          .where((c) => c['iso_3166_1'] != null)
          .map(
            (c) => TmdbCountry(
              c['iso_3166_1'].toString(),
              c['name']?.toString() ?? c['iso_3166_1'].toString(),
            ),
          )
          .toList(),
      people: _people(json),
      tagline: (json['tagline']?.toString().isEmpty ?? true)
          ? null
          : json['tagline'].toString(),
    );
  }

  Future<TmdbTvDetails> tv(int id) async {
    final json = await _get('/tv/$id', {
      'append_to_response': 'external_ids,credits,keywords',
    });
    final seasons = (json['seasons'] as List? ?? const [])
        .cast<Map<String, dynamic>>()
        .map(
          (s) => TmdbSeasonSummary(
            number: (s['season_number'] as num).toInt(),
            name: s['name']?.toString() ?? '',
            episodeCount: (s['episode_count'] as num?)?.toInt() ?? 0,
            posterPath: s['poster_path']?.toString(),
          ),
        )
        .toList();
    return TmdbTvDetails(
      id: id,
      title: json['name']?.toString() ?? '',
      year: tmdbYearOf(json['first_air_date']?.toString()),
      posterPath: json['poster_path']?.toString(),
      backdropPath: json['backdrop_path']?.toString(),
      overview: json['overview']?.toString(),
      originalLanguage: json['original_language'] as String?,
      imdbId: _imdbId(json),
      voteAverage: (json['vote_average'] as num?)?.toDouble(),
      genres: _genreNames(json),
      genreIds: _namedIds(json['genres']),
      keywords: _namedIds((json['keywords'] as Map?)?['results']),
      countries: (json['origin_country'] as List? ?? const []).map((c) {
        final countries = (json['production_countries'] as List? ?? const [])
            .whereType<Map>();
        final match = countries.where((p) => p['iso_3166_1'] == c).firstOrNull;
        return TmdbCountry(
          c.toString(),
          match?['name']?.toString() ?? c.toString(),
        );
      }).toList(),
      people: _people(json, isTv: true),
      runtimeMinutes: (json['episode_run_time'] as List?)
          ?.whereType<num>()
          .firstOrNull
          ?.toInt(),
      seasons: seasons,
    );
  }

  Future<TmdbSeasonDetail> season(int tvId, int seasonNumber) async {
    final json = await _get('/tv/$tvId/season/$seasonNumber', const {});
    final episodes = (json['episodes'] as List? ?? const [])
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
    return TmdbSeasonDetail(
      seasonNumber: seasonNumber,
      name: json['name']?.toString() ?? '',
      episodes: episodes,
    );
  }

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
    return ([for (final r in results) _title(r, isTv)], totalPages);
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
    final json = await _get('/discover/movie', {
      'page': '$page',
      'include_adult': 'false',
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
    return ([for (final r in results) _title(r, false)], totalPages);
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
    id: (r['id'] as num).toInt(),
    isTv: isTv,
    title: (isTv ? r['name'] : r['title'])?.toString() ?? '',
    year: tmdbYearOf(
      (isTv ? r['first_air_date'] : r['release_date'])?.toString(),
    ),
    releaseDate: (isTv ? r['first_air_date'] : r['release_date'])?.toString(),
    posterPath: r['poster_path']?.toString(),
    backdropPath: r['backdrop_path']?.toString(),
    overview: r['overview']?.toString(),
    genreIds: List.unmodifiable(
      (r['genre_ids'] as List? ?? const []).whereType<num>().map(
        (n) => n.toInt(),
      ),
    ),
    originCountries: List.unmodifiable(
      (r['origin_country'] as List? ?? const []).whereType<String>(),
    ),
    popularity: (r['popularity'] as num?)?.toDouble() ?? 0,
    rating: (r['vote_average'] as num?)?.toDouble() ?? 0,
    voteCount: (r['vote_count'] as num?)?.toInt() ?? 0,
  );

  String? _imdbId(Map<String, dynamic> json) {
    final id = (json['external_ids'] as Map?)?['imdb_id']?.toString();
    return (id == null || id.isEmpty) ? null : id;
  }

  List<String> _genreNames(Map<String, dynamic> json) =>
      (json['genres'] as List? ?? const [])
          .cast<Map<String, dynamic>>()
          .map((g) => g['name']?.toString() ?? '')
          .where((n) => n.isNotEmpty)
          .toList();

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
    final crew = (credits?['crew'] as List? ?? const []).whereType<Map>();
    final cast = (credits?['cast'] as List? ?? const []).whereType<Map>();
    final directors = crew.where((p) => p['job'] == 'Director');
    final leads = directors.isNotEmpty
        ? directors
        : (isTv
              ? (json['created_by'] as List? ?? const []).whereType<Map>()
              : const <Map>[]);
    TmdbPerson person(Map p, String role, {bool isCrew = false}) => TmdbPerson(
      p['name']?.toString() ?? '',
      role,
      p['profile_path']?.toString(),
      id: (p['id'] as num?)?.toInt(),
      isCrew: isCrew,
    );
    return [
      for (final p in leads)
        if (p['name'] != null)
          person(
            p,
            directors.isNotEmpty ? 'Director' : 'Creator',
            isCrew: true,
          ),
      for (final p in cast.take(20))
        if (p['name'] != null) person(p, p['character']?.toString() ?? 'Cast'),
    ];
  }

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
    if (RegExp(r'^/tv/\d+(?:/season/\d+)?$').hasMatch(path)) {
      return (fresh: Duration.zero, keep: month);
    }
    if (RegExp(r'^/(movie|tv)/\d+').hasMatch(path)) {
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
    final search = path == '/api/search';
    final params = {...query, if (!search) 'language': language};
    final uri = base.replace(
      path: search ? path : '${base.path}$path',
      queryParameters: params,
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
    if (hit != null) {
      final age = _now().difference(hit.at);
      if (age < hit.ttl) return Future.value(hit.json);
      if (age <= _staleMemoryKeep) {
        staleMemory = hit.json;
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
    RequestCancelToken? cancel,
  }) async {
    if (ages == null) {
      try {
        return await _fetch(uri, key, path, cancel: cancel);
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
    if (usableSaved) {
      final age = _now().difference(saved.savedAt);
      if (age <= ages.keep) {
        final answer = json.map((k, v) => MapEntry('$k', v));
        if (age < ages.fresh) {
          _remember(key, path, answer);
          return answer;
        }
        final mustRefresh =
            path.startsWith('/trending/') ||
            RegExp(r'^/tv/\d+(?:/season/\d+)?$').hasMatch(path);
        if (!mustRefresh) {
          _remember(key, path, answer);
          if (_refreshing.add(key)) {
            unawaited(
              _fetchAndSave(uri, key, path)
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
          return answer;
        }
      }
    }
    try {
      return await _fetchAndSave(uri, key, path, cancel: cancel);
    } on RequestCancelledException {
      rethrow;
    } on Object catch (error, stack) {
      if (usableSaved && _now().difference(saved.savedAt) <= ages.keep) {
        logger?.warn(
          'tmdb network failed, saved copy used: $path',
          error: error,
          stack: stack,
        );
        return json.map((k, v) => MapEntry('$k', v));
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
    RequestCancelToken? cancel,
  }) async {
    final result = await _fetch(uri, key, path, cancel: cancel);
    if (!_isEmptyGenrePayload(path, result)) {
      await disk!.write(key, result);
    }
    return result;
  }

  void _remember(String key, String path, Map<String, dynamic> json) {
    if (_isEmptyGenrePayload(path, json)) return;
    final ttl = path.startsWith('/genre/')
        ? _genresTtl
        : _detailPath.hasMatch(path)
        ? _detailTtl
        : _listTtl;
    _cache.remove(key);
    _cache[key] = (at: _now(), ttl: ttl, json: json);
    if (_cache.length > _maxCached) _cache.remove(_cache.keys.first);
  }

  Future<Map<String, dynamic>> _fetch(
    Uri uri,
    String key,
    String path, {
    RequestCancelToken? cancel,
  }) async {
    if (cancel?.isCancelled == true) {
      throw const RequestCancelledException();
    }
    final Object? json;
    if (fetchJson != null) {
      // Route-managed calls (MetadataRoutes) already run under their own
      // ResilientHttpScheduler, retries, and backup-route fallback; do not wrap
      // them in a second outer 8s scheduler timeout.
      json = await fetchJson!(uri);
    } else {
      final guard = MetadataRetryGuard();
      json = await runZoned<Future<Object?>>(
        () => _scheduler.run<Object?>(
          host: uri.authority,
          cancel: cancel,
          isRetryable: (error) =>
              !guard.handledByRoute && isTransientMetadataError(error),
          retryAfterOf: metadataRetryAfter,
          task: (attemptCancel) async {
            if (cancel == null) {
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
    }
    if (cancel?.isCancelled == true) {
      throw const RequestCancelledException();
    }
    if (json is! Map) throw const ContentSourceFailure.invalidResponse();
    final result = json.map((k, v) => MapEntry('$k', v));
    if (!key.startsWith('person-v1:')) _remember(key, path, result);
    return result;
  }
}

final class _InFlightRequest {
  _InFlightRequest(this.future, this.cancel);

  final Future<Map<String, dynamic>> future;
  final RequestCancelToken? cancel;
  int waiters = 0;
}
