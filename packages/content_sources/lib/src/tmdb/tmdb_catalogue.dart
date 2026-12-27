import 'dart:async' show unawaited;

import 'package:contracts/contracts.dart';

import '../content_source_failure.dart';
import '../metadata_routes.dart';
import '../omdb_ratings.dart';
import 'tmdb_client.dart';
import 'tmdb_records.dart';

const _tmdbPageSize = 20;
final _episodeIdPattern = RegExp(r'^tmdb:tv:(\d+):s(\d+)e(\d+)$');
final _titleIdPattern = RegExp(r'^tmdb:(movie|tv):(\d+)$');

/// `details()` result: the enriched [item] plus display-only fields no
/// `MediaItem` field covers.
final class TmdbDetails {
  const TmdbDetails({
    required this.item,
    this.overview,
    this.overviewFa,
    this.originalLanguage,
    this.tagline,
    this.genres = const [],
    this.tags = const [],
    this.contentClass,
    this.collectionId,
    this.collectionName,
    this.ratings = const TitleRatings(),
    this.voteAverage,
    this.genreIds = const [],
    this.keywords = const [],
    this.countries = const [],
    this.people = const [],
    this.seasons = const [],
    this.backdrop,
    this.poster,
    this.logo,
  });

  final MediaItem item;
  final String? overview;
  final String? overviewFa;
  final String? originalLanguage;
  final String? tagline;
  final List<String> genres;
  final List<String> tags;
  final String? contentClass;
  final int? collectionId;
  final String? collectionName;

  /// Empty on legacy routes (ask [TmdbCatalogue.ratings] once the page shows);
  /// populated directly in 1 round trip when GenoMeta `/api/title/{kind}/{id}`
  /// returns ratings inline (Phase 04 S44).
  final TitleRatings ratings;

  /// TMDB's own vote, the score [TmdbCatalogue.ratings] falls back to.
  final double? voteAverage;
  final List<TmdbNamedId> genreIds;
  final List<TmdbNamedId> keywords;
  final List<TmdbCountry> countries;
  final List<TmdbPerson> people;
  final List<TmdbSeasonSummary> seasons;
  final Uri? backdrop;

  /// The 2:3 poster the lists show (the item itself carries the backdrop).
  final Uri? poster;

  /// Optional title logo URL routed through `img.genotv.net`.
  final Uri? logo;
}

/// TMDB-backed [SourceProvider]: browse/search a catalogue of movies and TV
/// shows. Carries no streams of its own — `resolve` is always empty; the
/// link providers (thirtynama, digimoviez, ...) resolve playable sources.
class TmdbCatalogue implements SourceProvider {
  TmdbCatalogue({
    required this.client,
    this.omdb,
    this.compactBackdrop,
    this.detailsTtl = defaultDetailsTtl,
    this.maxDetailsCached = defaultMaxDetailsCached,
    DateTime Function() clock = DateTime.now,
  }) : _now = clock;

  static const Duration defaultDetailsTtl = Duration(minutes: 10);
  static const int defaultMaxDetailsCached = 120;
  static const int maxConcurrentPrefetches = 2;

  final TmdbClient client;

  /// Optional IMDb/Rotten Tomatoes source; without it [ratings] falls back to TMDB's vote.
  final OmdbRatings? omdb;

  /// Returns true on compact phones (`< 600` logical px wide) to request `w780`
  /// backdrops instead of `w1280`.
  final bool Function()? compactBackdrop;

  /// Freshness window for in-memory SWR detail entries. Entries past this TTL
  /// remain readable via [peekDetails] for 0 ms open while revalidating.
  final Duration detailsTtl;

  /// Maximum number of cached [TmdbDetails] entries kept in memory (LRU).
  final int maxDetailsCached;

  final DateTime Function() _now;
  final Map<String, ({DateTime at, TmdbDetails details})> _detailsCache =
      <String, ({DateTime at, TmdbDetails details})>{};
  final Map<String, Future<TmdbDetails>> _inFlightDetails =
      <String, Future<TmdbDetails>>{};
  final Set<String> _prefetchInFlight = <String>{};
  int _activePrefetches = 0;

  /// Returns a cached [TmdbDetails] entry for [itemId] (even if stale past
  /// [detailsTtl]) for immediate stale-while-revalidate rendering.
  TmdbDetails? peekDetails(String itemId) => _detailsCache[itemId]?.details;

  /// True when [itemId] has an in-memory [TmdbDetails] entry within [detailsTtl].
  bool isDetailsFresh(String itemId) {
    final hit = _detailsCache[itemId];
    if (hit == null) return false;
    return _now().difference(hit.at) < detailsTtl;
  }

  String get _backdropSize =>
      TmdbImageSize.backdropSizeFor(compact: compactBackdrop?.call() ?? false);

  @override
  String get id => 'tmdb';
  @override
  String get displayName => 'TMDB';

  @override
  Future<MediaPage> browse(BrowseQuery query) async {
    final isTv = query.kind == MediaKind.episode;
    final sort = query.sort ?? 'trending';
    final firstPage = query.offset ~/ _tmdbPageSize + 1;
    final skip = query.offset % _tmdbPageSize;

    final collected = <TmdbTitle>[];
    var page = firstPage;
    var totalPages = firstPage;
    for (var requests = 0; requests < 3; requests++) {
      final (titles, total) = await _fetchSortedPage(sort, isTv, page);
      collected.addAll(titles);
      totalPages = total;
      if (collected.length - skip >= query.limit) break;
      if (page >= totalPages) break;
      page++;
    }

    final visible = collected.skip(skip).take(query.limit).toList();
    final buffered = collected.length - skip > visible.length;
    final morePages = page < totalPages;
    return MediaPage(
      items: [for (final t in visible) _titleItem(t)],
      total: null,
      hasMore: buffered || morePages,
    );
  }

  Future<(List<TmdbTitle>, int)> _fetchSortedPage(
    String sort,
    bool isTv,
    int page,
  ) => switch (sort) {
    'top_rated' => client.topRatedWithTotal(isTv: isTv, page: page),
    'popular' => client.popularWithTotal(isTv: isTv, page: page),
    'trending' => client.trendingWithTotal(isTv: isTv, page: page),
    // Movies: only titles with a digital/physical release (no unreleased or cinema-only films).
    _ when !isTv => client.releasedMoviesWithTotal(page: page),
    _ => client.trendingWithTotal(isTv: isTv, page: page),
  };

  @override
  Future<MediaPage> search(String query, {int limit = 50}) async {
    if (query.trim().isEmpty) {
      return MediaPage(items: const [], total: 0, hasMore: false);
    }
    final results = await client.searchMulti(query);
    final items = results.take(limit).map(_titleItem).toList();
    return MediaPage(items: items, total: null, hasMore: false);
  }

  /// Wide backdrop picture by item id for every title listed so far; the
  /// home hero shows these instead of the small poster.
  final Map<String, Uri> backdrops = <String, Uri>{};

  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async => const [];

  /// Enriches a movie or show item with `imdbId`/`year`/`duration` and
  /// returns the display-only fields alongside.
  ///
  /// Uses a bounded in-memory SWR cache ([detailsTtl] / [maxDetailsCached]):
  /// fresh entries return immediately, concurrent calls coalesce, and transient
  /// errors fall back to a stale cached entry when one exists. Use
  /// [peekDetails] + [revalidateDetails] for 0 ms stale-while-revalidate opens.
  ///
  /// On GenoMeta routes (`client.isGenoMeta`), prefers the single-round-trip
  /// `/api/title/{kind}/{id}` endpoint (Phase 04 S44) and automatically falls
  /// back to the legacy `/movie/{id}` / `/tv/{id}` endpoints on `404` or when
  /// direct TMDB routes are active.
  Future<TmdbDetails> details(MediaItem item) async {
    final match = _titleIdPattern.firstMatch(item.id);
    if (match == null) {
      throw ArgumentError.value(item.id, 'item.id', 'not a TMDB movie/tv id');
    }
    final cached = _detailsCache[item.id];
    if (cached != null && _now().difference(cached.at) < detailsTtl) {
      _touchDetails(item.id, cached);
      return cached.details;
    }
    final inFlight = _inFlightDetails[item.id];
    if (inFlight != null) return inFlight;
    final future = _fetchAndCacheDetails(item, match, stale: cached?.details);
    _inFlightDetails[item.id] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightDetails[item.id], future)) {
        final _ = _inFlightDetails.remove(item.id);
      }
    }
  }

  /// Silently revalidates [item] in the background, refreshing the SWR cache
  /// on success and returning `null` on failure without disturbing the UI.
  Future<TmdbDetails?> revalidateDetails(MediaItem item) async {
    final match = _titleIdPattern.firstMatch(item.id);
    if (match == null) return null;
    final inFlight = _inFlightDetails[item.id];
    if (inFlight != null) {
      try {
        return await inFlight;
      } on Object {
        return null;
      }
    }
    final future = _fetchAndCacheDetails(item, match);
    _inFlightDetails[item.id] = future;
    try {
      return await future;
    } on Object {
      return null;
    } finally {
      if (identical(_inFlightDetails[item.id], future)) {
        final _ = _inFlightDetails.remove(item.id);
      }
    }
  }

  /// Low-concurrency, deduplicated, silent-on-error predictive prefetch of
  /// core `/api/title/{kind}/{id}` details into the SWR cache. Caps active
  /// prefetches at [maxConcurrentPrefetches].
  void prefetchDetails(MediaItem item) {
    if (!_titleIdPattern.hasMatch(item.id)) return;
    if (isDetailsFresh(item.id)) return;
    if (_inFlightDetails.containsKey(item.id) ||
        _prefetchInFlight.contains(item.id)) {
      return;
    }
    if (_activePrefetches >= maxConcurrentPrefetches) return;
    _activePrefetches++;
    _prefetchInFlight.add(item.id);
    unawaited(
      details(item)
          .then<void>((_) {}, onError: (Object _) {})
          .whenComplete(() {
            _prefetchInFlight.remove(item.id);
            if (_activePrefetches > 0) _activePrefetches--;
          }),
    );
  }

  void _touchDetails(
    String itemId,
    ({DateTime at, TmdbDetails details}) entry,
  ) {
    _detailsCache.remove(itemId);
    _detailsCache[itemId] = entry;
  }

  void _rememberDetails(String itemId, TmdbDetails value) {
    if (maxDetailsCached <= 0) return;
    _detailsCache.remove(itemId);
    _detailsCache[itemId] = (at: _now(), details: value);
    while (_detailsCache.length > maxDetailsCached) {
      _detailsCache.remove(_detailsCache.keys.first);
    }
  }

  Future<TmdbDetails> _fetchAndCacheDetails(
    MediaItem item,
    RegExpMatch match, {
    TmdbDetails? stale,
  }) async {
    final tmdbId = int.parse(match.group(2)!);
    try {
      final result = match.group(1) == 'movie'
          ? _movieDetailsOf(item, tmdbId, await _fetchMovieDetails(tmdbId))
          : _tvDetailsOf(item, tmdbId, await _fetchTvDetails(tmdbId));
      _rememberDetails(item.id, result);
      return result;
    } on Object catch (error) {
      if (stale != null && isTransientMetadataError(error)) {
        return stale;
      }
      rethrow;
    }
  }

  static bool _shouldFallbackFromAggregate(ContentSourceFailure error) =>
      error.code == 'provider.not_found' ||
      error.code == 'provider.invalid_response' ||
      (error.code == 'provider.unavailable' &&
          (error.cause == 404 || error.cause == 405 || error.cause == 501));

  Future<TmdbMovieDetails> _fetchMovieDetails(int tmdbId) async {
    if (client.isGenoMeta) {
      try {
        return await client.movieAggregate(tmdbId);
      } on ContentSourceFailure catch (error) {
        if (!_shouldFallbackFromAggregate(error)) rethrow;
      }
    }
    return client.movie(tmdbId);
  }

  Future<TmdbTvDetails> _fetchTvDetails(int tmdbId) async {
    if (client.isGenoMeta) {
      try {
        return await client.tvAggregate(tmdbId);
      } on ContentSourceFailure catch (error) {
        if (!_shouldFallbackFromAggregate(error)) rethrow;
      }
    }
    return client.tv(tmdbId);
  }

  static String? _formatTmdb(double? vote) =>
      vote != null && vote > 0 ? vote.toStringAsFixed(1) : null;

  static TitleRatings _inlineRatings(
    String? imdb,
    String? rt,
    double? voteAverage,
  ) => (imdb == null && rt == null)
      ? const TitleRatings()
      : TitleRatings(
          imdb: imdb,
          rottenTomatoes: rt,
          tmdb: _formatTmdb(voteAverage),
        );

  TmdbDetails _movieDetailsOf(
    MediaItem item,
    int tmdbId,
    TmdbMovieDetails movie,
  ) {
    final backdrop = _image(movie.backdropPath, _backdropSize);
    if (backdrop != null) backdrops[item.id] = backdrop;
    return TmdbDetails(
      item: MediaItem(
        id: item.id,
        title: movie.title,
        kind: MediaKind.movie,
        duration: movie.runtimeMinutes == null
            ? null
            : Duration(minutes: movie.runtimeMinutes!),
        artwork: backdrop ?? item.artwork,
        subtitle: item.subtitle,
        imdbId: movie.imdbId ?? item.imdbId,
        tmdbId: tmdbId,
        year: movie.year ?? item.year,
        originalLanguage: movie.originalLanguage,
      ),
      overview: movie.overview,
      overviewFa: movie.overviewFa,
      originalLanguage: movie.originalLanguage,
      tagline: movie.tagline,
      genres: movie.genres,
      tags: movie.tags,
      contentClass: movie.contentClass,
      collectionId: movie.collectionId,
      collectionName: movie.collectionName,
      ratings: _inlineRatings(
        movie.imdbRating,
        movie.rottenTomatoes,
        movie.voteAverage,
      ),
      voteAverage: movie.voteAverage,
      genreIds: movie.genreIds,
      keywords: movie.keywords,
      countries: movie.countries,
      people: movie.people,
      backdrop: backdrop,
      poster: _image(movie.posterPath, TmdbImageSize.detailPoster),
      logo: _image(movie.logoPath, TmdbImageSize.logo),
    );
  }

  TmdbDetails _tvDetailsOf(MediaItem item, int tmdbId, TmdbTvDetails tv) {
    final backdrop = _image(tv.backdropPath, _backdropSize);
    if (backdrop != null) backdrops[item.id] = backdrop;
    final seasons = tv.seasons.where((s) => s.number != 0).toList()
      ..sort((a, b) => a.number.compareTo(b.number));
    return TmdbDetails(
      item: MediaItem(
        id: item.id,
        title: tv.title,
        kind: MediaKind.episode,
        artwork: backdrop ?? item.artwork,
        subtitle: item.subtitle,
        imdbId: tv.imdbId ?? item.imdbId,
        tmdbId: tmdbId,
        year: tv.year ?? item.year,
        originalLanguage: tv.originalLanguage,
        duration: tv.runtimeMinutes == null
            ? null
            : Duration(minutes: tv.runtimeMinutes!),
      ),
      overview: tv.overview,
      overviewFa: tv.overviewFa,
      originalLanguage: tv.originalLanguage,
      genres: tv.genres,
      tags: tv.tags,
      contentClass: tv.contentClass,
      collectionId: tv.collectionId,
      collectionName: tv.collectionName,
      ratings: _inlineRatings(
        tv.imdbRating,
        tv.rottenTomatoes,
        tv.voteAverage,
      ),
      voteAverage: tv.voteAverage,
      genreIds: tv.genreIds,
      keywords: tv.keywords,
      countries: tv.countries,
      people: tv.people,
      seasons: List<TmdbSeasonSummary>.unmodifiable(seasons),
      backdrop: backdrop,
      poster: _image(tv.posterPath, TmdbImageSize.detailPoster),
      logo: _image(tv.logoPath, TmdbImageSize.logo),
    );
  }

  /// Fetches collection/franchise sibling items via `/api/collection/{id}`
  /// (Phase 05 S11). Returns null when the collection does not exist or is
  /// unavailable.
  Future<({int id, String name, List<MediaItem> items})?> collection(
    int collectionId,
  ) async {
    final found = await client.collection(collectionId);
    if (found == null) return null;
    return (
      id: found.id,
      name: found.name,
      items: List<MediaItem>.unmodifiable([
        for (final t in found.items) _titleItem(t),
      ]),
    );
  }

  /// Merged scores for [details] (IMDb, Rotten Tomatoes, and TMDB when
  /// available). Keeps any inline scores already present and asks OMDb (up to
  /// 3 s) only when IMDb or Rotten Tomatoes is missing.
  Future<TitleRatings> ratings(TmdbDetails details) {
    final inline = details.ratings;
    final tmdb = inline.tmdb ?? _formatTmdb(details.voteAverage);
    final needsOmdb =
        omdb != null &&
        details.item.imdbId != null &&
        (inline.imdb == null || inline.rottenTomatoes == null);
    if (!needsOmdb) {
      if (inline.tmdb == tmdb) return Future.value(inline);
      return Future.value(
        TitleRatings(
          imdb: inline.imdb,
          rottenTomatoes: inline.rottenTomatoes,
          tmdb: tmdb,
        ),
      );
    }
    return _ratings(
      details.item.imdbId,
      details.voteAverage,
      existing: inline,
    );
  }

  /// Enriches [existing] with OMDb IMDb/RT scores while always retaining
  /// TMDB's vote average when positive.
  Future<TitleRatings> _ratings(
    String? imdbId,
    double? vote, {
    TitleRatings existing = const TitleRatings(),
  }) async {
    final fromOmdb = imdbId == null || omdb == null
        ? const TitleRatings()
        : await omdb!
              .ratings(imdbId)
              .timeout(
                const Duration(seconds: 3),
                onTimeout: () => const TitleRatings(),
              );
    return TitleRatings(
      imdb: existing.imdb ?? fromOmdb.imdb,
      rottenTomatoes: existing.rottenTomatoes ?? fromOmdb.rottenTomatoes,
      tmdb: existing.tmdb ?? _formatTmdb(vote),
    );
  }

  /// Seasons for a show item, season 0 ("Specials") removed, ascending.
  Future<List<TmdbSeasonSummary>> seasons(MediaItem show) async {
    final tmdbId = show.tmdbId ?? _tvIdOf(show.id);
    final tv = await client.tv(tmdbId);
    final kept = tv.seasons.where((s) => s.number != 0).toList()
      ..sort((a, b) => a.number.compareTo(b.number));
    return kept;
  }

  /// Provider-ready episode items for one season of [show], per P6-D6: show
  /// title/imdbId/tmdbId/year, both season and episode numbers set, subtitle
  /// `"S%02dE%02d · <name>"`. Requires `show.imdbId`; when it is still null
  /// this calls `details` first, and if TMDB has none the items carry
  /// `imdbId: null` (the link providers then answer `not_found`).
  Future<List<MediaItem>> episodes(MediaItem show, int seasonNumber) async {
    final tmdbId = show.tmdbId ?? _tvIdOf(show.id);
    var resolvedShow = show;
    if (resolvedShow.imdbId == null ||
        resolvedShow.tmdbId == null ||
        resolvedShow.originalLanguage == null) {
      resolvedShow = (await details(show)).item;
    }
    final season = await client.season(tmdbId, seasonNumber);
    return [
      for (final e in season.episodes)
        MediaItem(
          id: 'tmdb:tv:$tmdbId:s${e.seasonNumber}e${e.episodeNumber}',
          title: resolvedShow.title,
          kind: MediaKind.episode,
          duration: e.runtimeMinutes == null
              ? null
              : Duration(minutes: e.runtimeMinutes!),
          artwork: _image(e.stillPath, TmdbImageSize.still),
          subtitle:
              'S${e.seasonNumber.toString().padLeft(2, '0')}'
              'E${e.episodeNumber.toString().padLeft(2, '0')} · ${e.name}',
          imdbId: resolvedShow.imdbId,
          tmdbId: tmdbId,
          year: resolvedShow.year,
          originalLanguage: resolvedShow.originalLanguage,
          seasonNumber: e.seasonNumber,
          episodeNumber: e.episodeNumber,
        ),
    ];
  }

  @override
  Future<void> dispose() async {}

  MediaItem _titleItem(TmdbTitle t) {
    final item = _titleItemOf(t);
    if (_image(t.backdropPath, _backdropSize) case final backdrop?) {
      backdrops[item.id] = backdrop;
    }
    return item;
  }

  /// Maps a paged TMDB title through the catalogue's standard artwork/id path.
  MediaItem titleItem(TmdbTitle title) => _titleItem(title);

  MediaItem _titleItemOf(TmdbTitle t) => MediaItem(
    id: t.isTv ? 'tmdb:tv:${t.id}' : 'tmdb:movie:${t.id}',
    title: t.title,
    kind: t.isTv ? MediaKind.episode : MediaKind.movie,
    artwork: _image(t.posterPath, TmdbImageSize.card),
    imdbId: t.imdbId,
    tmdbId: t.id,
    year: t.year,
  );

  /// Normalizes any artwork path across all 5 roles (`poster`, `backdrop`,
  /// `still`, `profile`, `logo`) onto `https://img.genotv.net/t/p/<size>/...`.
  Uri? imageUrl(String? path, String size) => _image(path, size);

  Uri? _image(String? path, String size) => genoImageUri(path, size);

  int _tvIdOf(String itemId) {
    final episode = _episodeIdPattern.firstMatch(itemId);
    if (episode != null) return int.parse(episode.group(1)!);
    final title = _titleIdPattern.firstMatch(itemId);
    if (title != null) return int.parse(title.group(2)!);
    throw ArgumentError.value(itemId, 'itemId', 'not a TMDB tv id');
  }
}

/// The TMDB picture widths the app asks for, one place (CLIENT_CACHE_PLAN C4 files saved pictures by path + size).
abstract final class TmdbImageSize {
  /// Home hero and title-page backdrops (the old `original` was up to 3840 px and 0.5-2 MB).
  static const backdrop = 'w1280';

  /// Screen-class-aware backdrop size: `w780` on compact phones (`< 600` dp),
  /// `w1280` on desktop and TV.
  static String backdropSizeFor({required bool compact}) =>
      compact ? 'w780' : backdrop;

  /// Posters on cards, rows and grids (110-230 points wide).
  static const card = 'w342';

  /// The large poster on a title page.
  static const detailPoster = 'w500';

  /// Episode stills.
  static const still = 'w300';

  /// Cast and crew profile portraits.
  static const profile = 'w185';

  /// Title logos.
  static const logo = 'w500';
}
