import 'dart:async';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:ui/ui.dart';

/// Converts an actionable detail chip into the same query used by its grid.
TitleQuery titleQueryForDetailLink({
  required TitleKind kind,
  required DetailLink link,
}) {
  final year = link.isYear ? int.parse(link.value) : null;
  return TitleQuery(
    kind: kind,
    genreIds: link.filter == 'with_genres' ? [int.parse(link.value)] : const [],
    keywordIds: link.filter == 'with_keywords'
        ? [int.parse(link.value)]
        : const [],
    keywordName: link.filter == 'with_keywords' ? link.label : null,
    tag: link.filter == 'with_tags' ? link.value : null,
    countryCode: link.isCountry ? link.value : null,
    yearFrom: year,
    yearTo: year,
  );
}

/// Maps the UI's query to the content-source API at the app boundary.
Future<TitlePage> loadTmdbTitlePage(
  TmdbCatalogue catalogue,
  TitleQuery query,
  int page, {
  AppLogger? logger,
}) async {
  final TmdbTitlePage result;
  try {
    result = await catalogue.client.titlePage(
      isTv: query.kind == TitleKind.tv,
      page: page,
      genreIds: query.genreIds,
      keywordIds: query.keywordIds,
      keywordName: query.keywordName,
      contentClass: query.contentClass,
      isReleased: query.isReleased,
      tag: query.tag,
      minImdb: query.minImdb,
      trending: query.base == TitleBase.trending,
      countryCodes: query.countryCodes,
      yearFrom: query.yearFrom,
      yearTo: query.yearTo,
      sort: query.sort.name,
      personId: query.base == TitleBase.person ? query.personId : null,
      crew: query.personRole == TitlePersonRole.crew,
      searchText: query.base == TitleBase.search ? query.searchText : null,
      instant: query.base == TitleBase.search && query.typeahead,
      searchLimit: query.base == TitleBase.search
          ? (query.typeahead
                ? TmdbClient.typeaheadSearchLimit
                : TmdbClient.fullSearchLimit)
          : null,
      cancel: query.cancelToken,
    );
  } on RequestCancelledException {
    rethrow;
  } catch (error, stack) {
    logger?.warn(
      'title page failed: ${query.base.name} ${query.kind.name} page $page',
      error: error,
      stack: stack,
    );
    rethrow;
  }
  final items = result.items.map(catalogue.titleItem).toList();
  return TitlePage(
    items: items,
    nextPage: result.nextPage,
    metadata: {
      for (var index = 0; index < items.length; index++)
        items[index].id: TitleMetadata(
          popularity: result.items[index].popularity,
          rating: result.items[index].rating,
          voteCount: result.items[index].voteCount,
          releaseDate: DateTime.tryParse(result.items[index].releaseDate ?? ''),
          contentClass: result.items[index].contentClass,
          backdropUrl: catalogue.backdrops[items[index].id]?.toString(),
          genreIds: result.items[index].genreIds,
          countryCodes: result.items[index].originCountries,
        ),
    },
  );
}

final _tmdbTitleId = RegExp(r'^tmdb:(movie|tv):(\d+)(?::s\d+e\d+)?$');

final _loggedWithoutCatalogue = <String>{};

/// TMDB's 780 px wide backdrop for the landscape Continue watching tiles (the catalogue holds the
/// [TmdbImageSize.backdrop] size).
Uri? _wideArtwork(Uri? backdrop) => backdrop == null
    ? null
    : Uri.parse(
        backdrop.toString().replaceFirst(
          '/t/p/${TmdbImageSize.backdrop}/',
          '/t/p/w780/',
        ),
      );

/// A title saved by `rememberTitle`: the card data, the backdrop for the wide
/// tiles and when it was saved (null for a copy saved before P4).
typedef StoredTitle = ({MediaItem item, Uri? backdrop, DateTime? savedAt});

const _snapshotRefresh = Duration(days: 1);

/// Ids a background refresh was tried for in this run: one try per day each.
final _refreshTried = <String, DateTime>{};

/// Resolves stored media ids (favourites, watch history; episodes map to
/// their series) to poster-art catalogue items, in order, each title once.
/// A stored snapshot ([snapshotOf]) is used as it is; the network is asked
/// only for ids with none, and the answer is saved through [remember]. A
/// snapshot older than a day (or saved before P4) is refreshed in the
/// background, at most once a day per id. CCloud and MovieJavan ids load
/// through the catalogue too. Ids with no catalogue at all (pasted links) are
/// skipped, logged once per id per run.
Future<List<MediaItem>> loadTmdbTitles(
  TmdbCatalogue catalogue,
  Iterable<String> mediaIds, {
  AppLogger? logger,
  bool wide = false,
  Future<StoredTitle?> Function(String id)? snapshotOf,
  void Function(MediaItem item, {Uri? poster, Uri? backdrop})? remember,
  List<String> cataloguePrefixes = const ['ccloud:', 'moviejavan:'],
}) async {
  final ids = <String>{};
  for (final id in mediaIds) {
    final match = _tmdbTitleId.firstMatch(id);
    if (match != null) {
      ids.add('tmdb:${match.group(1)}:${match.group(2)}');
    } else if (cataloguePrefixes.any(id.startsWith)) {
      ids.add(id);
    } else if (_loggedWithoutCatalogue.add(id)) {
      logger?.debug('Stored title has no catalogue: $id');
    }
  }

  MediaItem shaped(MediaItem item, Uri? poster, Uri? backdrop) => MediaItem(
    id: item.id,
    title: item.title,
    kind: item.kind,
    artwork: wide
        ? _wideArtwork(backdrop) ?? poster ?? item.artwork
        : poster ?? item.artwork,
    year: item.year,
    tmdbId: item.tmdbId,
  );

  Future<TmdbDetails> fetch(String id) => catalogue.details(
    MediaItem(
      id: id,
      title: id,
      kind: id.contains(':tv:') ? MediaKind.episode : MediaKind.movie,
    ),
  );

  Future<void> refresh(String id) async {
    final tried = _refreshTried[id];
    if (remember == null ||
        (tried != null &&
            DateTime.now().difference(tried) < _snapshotRefresh)) {
      return;
    }
    _refreshTried[id] = DateTime.now();
    try {
      final details = await fetch(id);
      remember(
        details.item,
        poster: details.poster,
        backdrop: details.backdrop,
      );
    } on Object catch (error, stack) {
      logger?.warn('Title refresh failed: $id', error: error, stack: stack);
    }
  }

  // One title that cannot be loaded (removed from TMDB, 404) must not take the
  // rest down: it is logged and left out.
  final loaded = await Future.wait(
    ids.map((id) async {
      final stored = await snapshotOf?.call(id);
      if (stored != null) {
        final at = stored.savedAt;
        if (at == null || DateTime.now().difference(at) > _snapshotRefresh) {
          unawaited(refresh(id));
        }
        return shaped(stored.item, stored.item.artwork, stored.backdrop);
      }
      try {
        final details = await fetch(id);
        remember?.call(
          details.item,
          poster: details.poster,
          backdrop: details.backdrop,
        );
        return shaped(details.item, details.poster, details.backdrop);
      } on AppFailure catch (error) {
        logger?.warn('Stored title could not be loaded: $id', error: error);
        return null;
      }
    }),
  );
  return loaded.whereType<MediaItem>().toList();
}
