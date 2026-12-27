import 'dart:async';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:ui/ui.dart';

import 'episode_head_start.dart';
import 'title_grid_source.dart';

/// Shared bounded LRU (`<= 5` entries) of category/Discover grid snapshots so
/// returning from a detail page restores exact scroll position, loaded pages,
/// and TV focus target on frame 1 with zero extra network calls (`S47`).
final GridSnapshotCache catalogueGridSnapshots = GridSnapshotCache(
  maxEntries: GridSnapshotCache.defaultMaxEntries,
);

/// Builds a stable LRU bucket key for a grid route and initial query (`S47`).
String gridCacheKey(String title, TitleQuery query) =>
    'grid:$title:${query.kind.name}:${query.base.name}:${query.genreIds.join(",")}:${query.countryCodes.join(",")}:${query.yearFrom ?? ""}:${query.yearTo ?? ""}:${query.personId ?? ""}:${query.sort.name}';

/// Single-slot cancellable dwell scheduler (`S46`) plus debounced desktop
/// hover predictive prefetch (`180 ms`, low concurrency via
/// [TmdbCatalogue.prefetchDetails]).
///
/// After uninterrupted dwell on a single focused card, warms ONLY metadata
/// ([TmdbCatalogue.details]) and the hero backdrop image (`precacheImage`).
/// Hovering a poster card triggers a lightweight debounced prefetch into the
/// SWR cache (max 2 in-flight, deduplicated, silent on error).
/// Never resolves streams, torrents, or pre-downloads video files.
final class FocusDwellPrefetcher {
  FocusDwellPrefetcher({
    required this.catalogue,
    this.delay = defaultDelay,
    this.hoverDelay = defaultHoverDelay,
    this.isPlaybackActive,
    this.logger,
  });

  static const Duration defaultDelay = Duration(milliseconds: 400);
  static const Duration defaultHoverDelay = Duration(milliseconds: 180);

  final TmdbCatalogue catalogue;
  final Duration delay;
  final Duration hoverDelay;
  final bool Function()? isPlaybackActive;
  final AppLogger? logger;

  Timer? _timer;
  Timer? _hoverTimer;
  int _generation = 0;
  int _hoverGeneration = 0;
  String? _pendingId;
  String? _pendingHoverId;
  final Set<String> _warmed = <String>{};
  static const int _maxWarmedIds = 64;

  void hover(BuildContext context, MediaItem item) {
    if (isPlaybackActive?.call() ?? false) {
      _cancelHover();
      return;
    }
    if (!item.id.startsWith('tmdb:')) {
      _cancelHover();
      return;
    }
    if (_pendingHoverId == item.id && _hoverTimer?.isActive == true) return;
    _cancelHover();
    if (catalogue.isDetailsFresh(item.id)) return;
    final gen = _hoverGeneration;
    _pendingHoverId = item.id;
    _hoverTimer = Timer(hoverDelay, () {
      _hoverTimer = null;
      _pendingHoverId = null;
      if (gen != _hoverGeneration ||
          !context.mounted ||
          (isPlaybackActive?.call() ?? false)) {
        return;
      }
      catalogue.prefetchDetails(item);
    });
  }

  void _cancelHover() {
    _hoverGeneration++;
    _pendingHoverId = null;
    _hoverTimer?.cancel();
    _hoverTimer = null;
  }

  void focus(BuildContext context, MediaItem item) {
    if (isPlaybackActive?.call() ?? false) {
      cancel();
      return;
    }
    if (!item.id.startsWith('tmdb:')) {
      cancel();
      return;
    }
    if (_pendingId == item.id && _timer?.isActive == true) return;
    cancel();
    if (_warmed.contains(item.id)) return;
    final gen = _generation;
    _pendingId = item.id;
    _timer = Timer(delay, () {
      _timer = null;
      _pendingId = null;
      if (gen != _generation ||
          !context.mounted ||
          (isPlaybackActive?.call() ?? false)) {
        return;
      }
      unawaited(_warm(context, item, gen));
    });
  }

  Future<void> _warm(BuildContext context, MediaItem item, int gen) async {
    if (isPlaybackActive?.call() ?? false) return;
    try {
      final details = await catalogue.details(item);
      if (gen != _generation || !context.mounted) return;
      if (_warmed.length >= _maxWarmedIds) _warmed.clear();
      _warmed.add(item.id);
      final backdrop = details.backdrop ?? catalogue.backdrops[item.id];
      if (backdrop == null || !context.mounted) return;
      final resolve = ArtworkResolverScope.of(context);
      final width = MediaQuery.sizeOf(context).width;
      final height = AdaptiveBehavior.sizesOf(context).heroHeight;
      final dpr = MediaQuery.devicePixelRatioOf(context);
      unawaited(
        precacheImage(
          ArtworkView.sized(
            resolve(backdrop.toString()),
            width,
            dpr,
            logicalHeight: height,
          ),
          context,
          onError: (_, _) {},
        ),
      );
    } on Object catch (error) {
      logger?.debug(
        'dwell prefetch skipped for ${item.id}',
        data: error.runtimeType.toString(),
      );
    }
  }

  void cancel() {
    _generation++;
    _pendingId = null;
    _timer?.cancel();
    _timer = null;
    _cancelHover();
  }

  void dispose() => cancel();
}

/// Trending catalogue titles plus the Liked (favourites) and Watched
/// (all watch history) rows.
class TmdbHomeView extends StatefulWidget {
  const TmdbHomeView({
    required this.catalogue,
    required this.onItemTap,
    required this.favourites,
    required this.progress,
    this.libraryChanged,
    this.isPlaybackActive,
    this.retryDelay = const Duration(seconds: 5),
    this.logger,
    super.key,
  });

  final TmdbCatalogue catalogue;
  final FavouritesRepository favourites;
  final ProgressRepository progress;

  /// Fires when playback saved a position somewhere other than from Home
  /// (search, genres, a person page): Home is kept alive under its own
  /// Navigator and would otherwise show a stale Continue watching row.
  final Listenable? libraryChanged;
  final bool Function()? isPlaybackActive;
  final AppLogger? logger;

  /// How long a failed load waits before trying again on its own, so the
  /// page recovers by itself when the network comes back.
  final Duration retryDelay;
  final FutureOr<void> Function(BuildContext context, MediaItem item) onItemTap;

  @override
  State<TmdbHomeView> createState() => _TmdbHomeViewState();
}

class _TmdbHomeViewState extends State<TmdbHomeView> {
  final _outage = ConnectionOutageController();
  late final FocusDwellPrefetcher _dwellPrefetch = FocusDwellPrefetcher(
    catalogue: widget.catalogue,
    isPlaybackActive: widget.isPlaybackActive,
    logger: widget.logger,
  );
  Future<HomeViewModel>? _loading;

  /// The model on screen. It stays alive while a page is pushed over Home.
  HomeViewModel? _loaded;
  late Future<HomeViewModel> _model;
  Timer? _retry;
  Timer? _trendingRefresh;

  void _onLibraryChanged() => unawaited(_refreshLibrary());

  List<HomeRow> _preloadedRows() {
    final rows = <HomeRow>[];
    final movies = widget.catalogue.client.peekTrending(isTv: false);
    if (movies != null && movies.isNotEmpty) {
      rows.add(
        _rowOf(
          (s) => s.home_trendingMovies,
          MediaKind.movie,
          [for (final t in movies) widget.catalogue.titleItem(t)],
        ),
      );
    }
    final shows = widget.catalogue.client.peekTrending(isTv: true);
    if (shows != null && shows.isNotEmpty) {
      rows.add(
        _rowOf(
          (s) => s.home_trendingShows,
          MediaKind.episode,
          [for (final t in shows) widget.catalogue.titleItem(t)],
        ),
      );
    }
    return rows;
  }

  @override
  void initState() {
    super.initState();
    // S35: Hydrate frame-1 Home rows synchronously from preloaded disk cache
    // so warm launches paint full cards immediately with zero skeleton flash.
    final preloaded = _preloadedRows();
    if (preloaded.isNotEmpty) {
      _loaded = HomeViewModel(
        rows: preloaded,
        heroArtwork: widget.catalogue.backdrops,
      );
      _model = Future<HomeViewModel>.value(_loaded!);
      unawaited(_load().catchError((Object _) => _loaded!));
    } else {
      _model = _load();
    }
    widget.libraryChanged?.addListener(_onLibraryChanged);
    _trendingRefresh = Timer.periodic(
      trendingRefreshInterval,
      (_) => _quietRetry(),
    );
  }

  /// A failed load schedules a quiet retry (the error stays on screen until
  /// one succeeds); the Retry button reloads immediately.
  Future<HomeViewModel> _load() =>
      _loading ??= _loadRows().whenComplete(() => _loading = null);

  Future<HomeViewModel> _loadRows() async {
    _retry?.cancel();
    // Slots in page order: trending movies, trending shows, Liked, Watched.
    // Every row is requested at once and appears when its own data arrives.
    final slots = List<List<HomeRow>?>.filled(5, null);
    final first = Completer<HomeViewModel>();
    final errors = <(Object, StackTrace)>[];
    var browseFailed = 0;
    HomeViewModel? model = _loaded;
    if (model != null) {
      first.complete(model);
    }

    void surface(Object error, StackTrace stack) {
      widget.logger?.warn('Home row failed', error: error, stack: stack);
      if (!mounted) return;
      final network =
          error is ContentSourceFailure && error.code == 'provider.network';
      _outage.updateConnection(healthy: !network);
      if (network ||
          error is ContentSourceFailure &&
              error.code == 'provider.unavailable') {
        _retry?.cancel();
        _retry = Timer(widget.retryDelay, _quietRetry);
      }
    }

    void publish() {
      // Continue watching (slot 4) leads the page; the other slots keep their order.
      final rows = [...?slots[4], for (final slot in slots.take(4)) ...?slot];
      if (model != null) {
        if (mounted && rows.isNotEmpty) model!.replaceRows(rows);
        return;
      }
      if (slots[0] == null && slots[1] == null) return;
      model = _loaded = HomeViewModel(
        rows: rows,
        heroArtwork: widget.catalogue.backdrops,
      );
      first.complete(model);
      InputTiming.flowMark('start', 'home_rows');
      for (final (error, stack) in errors) {
        surface(error, stack);
      }
    }

    void failed(int slot, Object error, StackTrace stack) {
      if (slot < 2) browseFailed++;
      if (!first.isCompleted && browseFailed == 2) {
        surface(error, stack);
        first.completeError(error, stack);
      } else if (model != null) {
        surface(error, stack);
      } else {
        errors.add((error, stack));
      }
    }

    void track(int slot, Future<List<HomeRow>> rows) => rows.then((value) {
      if (slot < 2) {
        if (mounted) _outage.updateConnection(healthy: errors.isEmpty);
      }
      slots[slot] = value;
      publish();
    }, onError: (Object e, StackTrace s) => failed(slot, e, s));

    track(
      0,
      _row(
        (s) => s.home_trendingMovies,
        MediaKind.movie,
        'trending',
      ).then((row) => [row]),
    );
    track(
      1,
      _row(
        (s) => s.home_trendingShows,
        MediaKind.episode,
        'trending',
      ).then((row) => [row]),
    );
    track(2, _likedRows());
    track(3, _watchedRows());
    track(4, _continueRows());
    return first.future;
  }

  void _quietRetry() => _load().then((model) {
    if (mounted) {
      setState(() {
        _model = Future.value(model);
      });
    }
  }, onError: (Object _) {});

  Future<void> _reload() async {
    final model = await _load();
    if (mounted) setState(() => _model = Future.value(model));
  }

  @override
  void dispose() {
    _dwellPrefetch.dispose();
    widget.libraryChanged?.removeListener(_onLibraryChanged);
    _retry?.cancel();
    _trendingRefresh?.cancel();
    _outage.dispose();
    super.dispose();
  }

  Future<List<HomeRow>> _likedRows() async {
    final liked = await loadTmdbTitles(
      widget.catalogue,
      await widget.favourites.all(),
      logger: widget.logger,
      snapshotOf: titleSnapshotOf,
      remember: rememberTitle,
    );
    return [
      if (liked.isNotEmpty)
        HomeRow(
          title: lookupAppStrings(const Locale('en')).common_liked,
          titleOf: (s) => s.common_liked,
          items: liked,
        ),
    ];
  }

  Future<List<HomeRow>> _watchedRows() async {
    final watched = await loadTmdbTitles(
      widget.catalogue,
      [for (final entry in await widget.progress.history()) entry.mediaId],
      logger: widget.logger,
      snapshotOf: titleSnapshotOf,
      remember: rememberTitle,
    );
    return [
      if (watched.isNotEmpty)
        HomeRow(
          title: lookupAppStrings(const Locale('en')).common_watched,
          titleOf: (s) => s.common_watched,
          items: watched,
        ),
    ];
  }

  Future<List<HomeRow>> _libraryRows() async => [
    for (final group in await Future.wait([
      _continueRows(),
      _likedRows(),
      _watchedRows(),
    ]))
      ...group,
  ];

  /// Saved progress of the Continue watching row, for the cards' bars.
  final Map<String, PlaybackProgress> _continueProgress =
      <String, PlaybackProgress>{};

  Future<List<HomeRow>> _continueRows() async {
    final saved = await widget.progress.continueWatching();
    final items = await loadTmdbTitles(
      widget.catalogue,
      [for (final entry in saved) entry.mediaId],
      logger: widget.logger,
      wide: true,
      snapshotOf: titleSnapshotOf,
      remember: rememberTitle,
    );
    _continueProgress
      ..clear()
      ..addEntries(saved.map((e) => MapEntry(e.mediaId, e)));
    return [
      if (items.isNotEmpty)
        HomeRow(
          title: lookupAppStrings(const Locale('en')).common_continueWatching,
          titleOf: (s) => s.common_continueWatching,
          items: items,
          isContinue: true,
        ),
    ];
  }

  /// Takes the title off Continue watching by clearing its saved progress;
  /// [_undoRemove] puts the same record back.
  final Map<String, PlaybackProgress> _removed = <String, PlaybackProgress>{};

  Future<bool> _removeContinue(MediaItem item) async {
    final saved = await widget.progress.get(item.id);
    if (saved == null) return false;
    await widget.progress.clear(item.id);
    _removed[item.id] = saved;
    await _refreshLibrary();
    return true;
  }

  Future<bool> _undoRemove(MediaItem item) async {
    final saved = _removed.remove(item.id);
    if (saved == null) return false;
    await widget.progress.upsert(saved);
    await _refreshLibrary();
    return true;
  }

  Future<void> _refreshLibrary() async {
    final model = _loaded;
    if (!mounted || model == null) return;
    final library = await _libraryRows();
    if (!mounted || !identical(model, _loaded)) return;
    model.replaceRows([
      ...library.where((row) => row.isContinue),
      ...model.rows.where(
        (row) =>
            !row.isContinue && row.title != 'Liked' && row.title != 'Watched',
      ),
      ...library.where((row) => !row.isContinue),
    ]);
  }

  /// Home stays mounted under the pushed page; on return only the local
  /// Liked/Watched rows are re-read and swapped in, nothing is refetched.
  Future<void> _openItem(MediaItem item) async {
    _dwellPrefetch.cancel();
    await widget.onItemTap(context, item);
    final model = _loaded;
    if (!mounted || model == null) return;
    await _refreshLibrary();
  }

  Future<HomeRow> _row(
    String Function(AppStrings) title,
    MediaKind kind,
    String sort,
  ) async {
    final page = await widget.catalogue.browse(
      BrowseQuery(kind: kind, sort: sort, limit: 20),
    );
    return _rowOf(title, kind, page.items);
  }

  HomeRow _rowOf(
    String Function(AppStrings) title,
    MediaKind kind,
    List<MediaItem> items,
  ) => HomeRow(
    title: title(lookupAppStrings(const Locale('en'))),
    titleOf: title,
    items: items,
    query: TitleQuery(
      kind: kind == MediaKind.movie ? TitleKind.movie : TitleKind.tv,
      base: TitleBase.trending,
      sort: TitleSort.popularity,
    ),
  );

  Widget _buildHomeBody(BuildContext context, HomeViewModel viewModel) {
    final home = HomeScreen(
      viewModel: viewModel,
      onItemTap: _openItem,
      onItemFocused: (item) => _dwellPrefetch.focus(context, item),
      onItemHovered: (item) => _dwellPrefetch.hover(context, item),
      progress: _continueProgress,
      onRemove: _removeContinue,
      onUndoRemove: _undoRemove,
      onSeeAll: (row) => openTmdbGrid(
        context,
        catalogue: widget.catalogue,
        query: row.query!,
        title: row.titleIn(context),
        onItemTap: (item) => widget.onItemTap(context, item),
      ),
      logger: widget.logger,
    );
    final source = widget.catalogue;
    if (source is! FallbackTmdbCatalogue) return home;
    return Stack(
      children: [
        home,
        StreamBuilder<String>(
          stream: source.changes,
          builder: (context, _) => source.limited
              ? Positioned(
                  top: 12,
                  left: 0,
                  right: 0,
                  child: IgnorePointer(
                    child: Center(
                      child: DecoratedBox(
                        key: const ValueKey('limited-mode-notice'),
                        decoration: BoxDecoration(
                          color: const Color(0xCC18120E),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: const Color(0x17FFFFFF)),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 6,
                          ),
                          child: Text(
                            AppStrings.of(context).home_limitedMode,
                            style: const TextStyle(
                              color: Color(0xFFF6F3EE),
                              fontSize: 13,
                              decoration: TextDecoration.none,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Column(
    children: <Widget>[
      ConnectionOutageBanner(controller: _outage, onRetry: _reload),
      Expanded(
        child: _loaded != null
            ? _buildHomeBody(context, _loaded!)
            : FutureBuilder<HomeViewModel>(
                future: _model,
                builder: (context, snapshot) {
                  if (snapshot.connectionState != ConnectionState.done) {
                    return const LoadingView(fullScreen: true);
                  }
                  if (snapshot.hasError) {
                    return ErrorView(
                      failure: switch (snapshot.error) {
                        final AppFailure failure => failure,
                        final error => UnexpectedFailure(
                          cause: error,
                          stack: snapshot.stackTrace,
                        ),
                      },
                      onRetry: () => _outage.retry(_reload),
                      fullScreen: true,
                    );
                  }
                  return _buildHomeBody(context, snapshot.data!);
                },
              ),
      ),
    ],
  );
}

/// Set by the composition: called when a movie's detail page opens and
/// when it closes (starts / stops loading every provider's sources).
({void Function(MediaItem movie) open, void Function(MediaItem movie) close})?
moviePageHooks;

/// Set by the composition: stores a short snapshot of a title whose page
/// opened (poster and backdrop included), so Liked / Continue / Watched list it
/// without asking the network.
void Function(MediaItem item, {Uri? poster, Uri? backdrop})? rememberTitle;

/// Set by the composition: the stored snapshot written by [rememberTitle], if any.
Future<StoredTitle?> Function(String id)? titleSnapshotOf;

/// Set by the composition: the plot in Persian for [details] (TMDB fa-IR,
/// MovieJavan, CCloud, then English). Used only when the app is in Farsi.
Future<String?> Function(TmdbDetails details)? persianPlotOf;

const Duration _routePushDebounce = Duration(milliseconds: 400);

final Expando<_RoutePushGuard> _routePushGuards = Expando<_RoutePushGuard>(
  'route-push-guard',
);

_RoutePushGuard _routePushGuardFor(NavigatorState navigator) =>
    _routePushGuards[navigator] ??= _RoutePushGuard();

/// Prevents duplicate stacked detail/person routes from rapid double-taps
/// while a push transition is active or within [_routePushDebounce] for the
/// same target key, without relying on background Timers.
final class _RoutePushGuard {
  TransitionRoute<dynamic>? _inFlightRoute;
  String? _lastKey;
  DateTime? _lastWallAt;
  Duration? _lastFrameAt;
  int _token = 0;

  bool shouldIgnore(String key) {
    final route = _inFlightRoute;
    if (route != null) {
      final status = route.animation?.status;
      final activeTransition =
          route.isActive &&
          (status == null || status == AnimationStatus.forward);
      if (activeTransition) return true;
      _inFlightRoute = null;
    }
    if (_lastKey == key && _lastWallAt != null) {
      final wallElapsed = DateTime.now().difference(_lastWallAt!);
      final currentFrame =
          SchedulerBinding.instance.currentSystemFrameTimeStamp;
      final frameElapsed =
          _lastFrameAt != null && currentFrame >= _lastFrameAt!
          ? currentFrame - _lastFrameAt!
          : Duration.zero;
      final elapsed = wallElapsed >= frameElapsed ? wallElapsed : frameElapsed;
      if (elapsed < _routePushDebounce) {
        return true;
      }
      _lastKey = null;
      _lastWallAt = null;
      _lastFrameAt = null;
    }
    return false;
  }

  int begin(String key, TransitionRoute<dynamic> route) {
    final token = ++_token;
    _inFlightRoute = route;
    _lastKey = key;
    _lastWallAt = DateTime.now();
    _lastFrameAt = SchedulerBinding.instance.currentSystemFrameTimeStamp;
    void onStatus(AnimationStatus status) {
      if (status == AnimationStatus.completed ||
          status == AnimationStatus.dismissed) {
        if (_inFlightRoute == route) {
          _inFlightRoute = null;
        }
        route.animation?.removeStatusListener(onStatus);
      }
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      final animation = route.animation;
      if (animation == null ||
          animation.status == AnimationStatus.completed ||
          animation.status == AnimationStatus.dismissed) {
        if (_inFlightRoute == route) {
          _inFlightRoute = null;
        }
      } else {
        animation.addStatusListener(onStatus);
      }
    });
    return token;
  }

  void finish(int token, TransitionRoute<dynamic> route) {
    if (_inFlightRoute == route) {
      _inFlightRoute = null;
    }
    if (_token == token) {
      _lastKey = null;
      _lastWallAt = null;
      _lastFrameAt = null;
    }
  }
}

/// Loads TMDB details (+ seasons/episodes for a show) for [item] and pushes
/// the matching detail screen on [context]'s local Navigator. Movie -> Play
/// calls [onPlayMovie] with the enriched item; show -> Play (top action or
/// an episode row) calls [onPlayEpisode] with the enriched episode item and
/// the series' full episode list (what auto-play next walks).
Future<void> openTmdbDetail(
  BuildContext context, {
  required TmdbCatalogue catalogue,
  required MediaItem item,
  required void Function(BuildContext context, MediaItem movie) onPlayMovie,
  required void Function(
    BuildContext context,
    MediaItem episode,
    List<MediaItem> episodes,
  )
  onPlayEpisode,
  ProgressRepository? progress,
  VoidCallback? onProgressSaved,
}) async {
  final navigator = Navigator.of(context);
  final guard = _routePushGuardFor(navigator);
  final guardKey = 'title:${item.id}';
  if (guard.shouldIgnore(guardKey)) return;

  NavigationEpoch.bump();
  // The page is already up; a late answer for a page the user left is dropped.
  late bool alive;
  bool gone() {
    if (alive) return false;
    InputTiming.logger
        ?.scoped('nav')
        .debug('title open dropped: ${item.id} (navigated away)');
    return true;
  }

  final isMovie = item.kind == MediaKind.movie;
  final flow = isMovie ? 'title' : 'series';
  InputTiming.flowBegin(flow);
  final farsi = Localizations.localeOf(context).languageCode == 'fa';
  // The page opens at once with what the card knows; everything else fills in
  // as it arrives (SPEED_PLAN P5). Null = still loading.
  final loaded = ValueNotifier<_TitleLoad?>(null);
  final scores = ValueNotifier<TitleRatings>(const TitleRatings());
  final collection = ValueNotifier<({String name, List<MediaItem> items})?>(
    null,
  );
  final related = ValueNotifier<List<MediaItem>>(const <MediaItem>[]);
  late final AppPageRoute<void> route;
  alive = true;
  var hooksOpened = false;
  EpisodeHeadStart? headStart;
  TmdbDetails? hooksFor;

  // Hydrate list-level backdrop_path immediately with zero extra detail HTTP
  // calls (Phase 05 S10).
  final initialBackdrop = catalogue.backdrops[item.id];
  final cardPresentation = MovieDetailPresentation(
    item: MediaItem(
      id: item.id,
      title: item.title,
      kind: item.kind,
      artwork: initialBackdrop,
      imdbId: item.imdbId,
      tmdbId: item.tmdbId,
      year: item.year,
    ),
    poster: item.artwork,
    year: item.year?.toString(),
  );

  // Shared with the play flow: grows as seasons load, kept in season order.
  final allEpisodes = <MediaItem>[];
  var ratingsStarted = false;
  var collectionStarted = false;
  var relatedStarted = false;
  var seasonsStarted = false;
  var plotStarted = false;
  Future<String?>? plotFuture;

  void startSecondaryLoads(TmdbDetails details, {required String? initialPlot}) {
    var plot = initialPlot;
    if (!plotStarted && plot == null && farsi) {
      plotStarted = true;
      plotFuture ??= persianPlotOf?.call(details);
      final pendingPlot = plotFuture;
      if (pendingPlot != null) {
        unawaited(
          pendingPlot.then(
            (rawPlot) {
              if (!alive || rawPlot == null || rawPlot.trim().isEmpty) return;
              plot = rawPlot;
              final current = loaded.value;
              if (current != null && current.plot != rawPlot) {
                loaded.value = _TitleLoad(
                  current.details,
                  rawPlot,
                  viewModel: current.viewModel,
                  episodes: current.episodes,
                  seasonNumbers: current.seasonNumbers,
                );
              }
            },
            onError: (Object error, StackTrace stack) =>
                InputTiming.logger?.warn(
                  'Persian plot for ${item.id} not loaded',
                  error: error,
                  stack: stack,
                ),
          ),
        );
      }
    }
    final inlineRatings = details.ratings;
    if (!inlineRatings.isEmpty) {
      final prev = scores.value;
      final merged = TitleRatings(
        imdb: inlineRatings.imdb ?? prev.imdb,
        rottenTomatoes: inlineRatings.rottenTomatoes ?? prev.rottenTomatoes,
        tmdb: inlineRatings.tmdb ?? prev.tmdb,
      );
      if (merged.imdb != prev.imdb ||
          merged.rottenTomatoes != prev.rottenTomatoes ||
          merged.tmdb != prev.tmdb) {
        scores.value = merged;
      }
      InputTiming.flowMark(flow, 'score');
    }
    final hasVoteAverage =
        details.voteAverage != null && details.voteAverage! > 0;
    final missingScore =
        scores.value.imdb == null ||
        scores.value.rottenTomatoes == null ||
        scores.value.tmdb == null;
    final canEnrich =
        inlineRatings.isEmpty ||
        (inlineRatings.tmdb == null && hasVoteAverage) ||
        (details.item.imdbId != null &&
            (inlineRatings.imdb == null ||
                inlineRatings.rottenTomatoes == null));
    if (!ratingsStarted && missingScore && canEnrich) {
      ratingsStarted = true;
      unawaited(
        catalogue.ratings(details).then(
          (found) {
            if (!alive) return;
            if (!found.isEmpty) {
              final prev = scores.value;
              scores.value = TitleRatings(
                imdb: prev.imdb ?? found.imdb,
                rottenTomatoes: prev.rottenTomatoes ?? found.rottenTomatoes,
                tmdb: prev.tmdb ?? found.tmdb,
              );
            }
            InputTiming.flowMark(flow, 'score');
          },
          onError: (Object error, StackTrace stack) =>
              InputTiming.logger?.warn(
                'score for ${item.id} not loaded',
                error: error,
                stack: stack,
              ),
        ),
      );
    }
    if (!collectionStarted) {
      if (details.collectionId case final collectionId?) {
        collectionStarted = true;
        unawaited(
          catalogue.collection(collectionId).then(
            (found) {
              if (!alive || found == null || found.items.isEmpty) return;
              collection.value = (
                name: found.name.isNotEmpty
                    ? found.name
                    : (details.collectionName ?? ''),
                items: found.items,
              );
            },
            onError: (Object error, StackTrace stack) => InputTiming.logger?.warn(
              'collection $collectionId for ${item.id} not loaded',
              error: error,
              stack: stack,
            ),
          ),
        );
      }
    }
    if (!relatedStarted && details.genreIds.isNotEmpty) {
      relatedStarted = true;
      final primaryGenres = [
        for (final g in details.genreIds.take(2)) g.id,
      ];
      final selfId = item.id;
      final selfImdb = details.item.imdbId ?? item.imdbId;
      unawaited(
        catalogue.client
            .titlePage(
              isTv: !isMovie,
              page: 1,
              genreIds: primaryGenres,
              sort: 'popularity',
            )
            .then(
              (found) {
                if (!alive) return;
                final items = <MediaItem>[];
                for (final candidate in found.items) {
                  final mapped = catalogue.titleItem(candidate);
                  if (mapped.id == selfId) continue;
                  if (selfImdb != null &&
                      selfImdb.isNotEmpty &&
                      mapped.imdbId == selfImdb) {
                    continue;
                  }
                  items.add(mapped);
                  if (items.length >= 12) break;
                }
                if (items.isNotEmpty) related.value = items;
              },
              onError: (Object error, StackTrace stack) =>
                  InputTiming.logger?.warn(
                    'related titles for ${item.id} not loaded',
                    error: error,
                    stack: stack,
                  ),
            ),
      );
    }
  }

  void startSeriesLoads(TmdbDetails details) {
    if (isMovie || seasonsStarted) return;
    seasonsStarted = true;
    unawaited(
      () async {
        try {
          final seasons = details.seasons.isNotEmpty
              ? details.seasons
              : await catalogue.seasons(details.item);
          if (gone()) return;
          // One season's episodes with their watched fraction (the store
          // Continue watching reads: one Future.wait over `get`), added to
          // allEpisodes in season order for the play flow's next-episode walk.
          Future<List<SeriesEpisode>> seasonEpisodes(int number) async {
            final List<MediaItem> list;
            try {
              list = await catalogue.episodes(details.item, number);
            } on AppFailure catch (failure, stack) {
              if (failure.code != 'provider.not_found') rethrow;
              InputTiming.logger?.warn(
                'episodes of ${item.id} season $number not found',
                error: failure,
                stack: stack,
              );
              return const <SeriesEpisode>[];
            }
            // S42: load watch progress for the entire season in 1 batched query.
            final savedById = progress == null || list.isEmpty
                ? const <String, PlaybackProgress>{}
                : await progress.getMany([
                    for (final episode in list) episode.id,
                  ]);
            if (alive) {
              allEpisodes
                ..addAll(list)
                ..sort((x, y) {
                  final bySeason = (x.seasonNumber ?? 0).compareTo(
                    y.seasonNumber ?? 0,
                  );
                  return bySeason != 0
                      ? bySeason
                      : (x.episodeNumber ?? 0).compareTo(y.episodeNumber ?? 0);
                });
            }
            return [
              for (final episode in list)
                _episodeOf(
                  episode,
                  _watchedFraction(savedById[episode.id]),
                  watched: _isWatched(savedById[episode.id]),
                ),
            ];
          }

          // Only the season that will be shown is fetched now: the one with the
          // newest saved progress, else the first; the others when chosen.
          final initial = await _seasonWithProgress(progress, details, seasons);
          final shown = seasons.isEmpty
              ? const <SeriesEpisode>[]
              : await seasonEpisodes(initial);
          if (gone()) return;
          InputTiming.flowMark(
            'series',
            'episodes',
          ); // the shown season's episodes are in
          final current = loaded.value;
          final effectiveDetails = current?.details ?? details;
          final effectivePlot = current?.plot;
          final model = SeriesViewModel(
            initialSeason: initial,
            loadSeason: seasonEpisodes,
            onLoadError: (error, stack) => InputTiming.logger?.warn(
              'season of ${item.id} not loaded',
              error: error,
              stack: stack,
            ),
            seasons: <SeriesSeason>[
              for (final season in seasons)
                SeriesSeason(
                  number: season.number,
                  title: season.name,
                  loaded: season.number == initial,
                  episodes: season.number == initial
                      ? shown
                      : const <SeriesEpisode>[],
                ),
            ],
          );
          loaded.value = _TitleLoad(
            effectiveDetails,
            effectivePlot,
            viewModel: model,
            episodes: allEpisodes,
            seasonNumbers: [for (final season in seasons) season.number],
          );
          // The episode the page settles on gets its provider lists started now
          // (the shown season's first, or the one focus stays on for a second).
          final start = headStart = EpisodeHeadStart(
            open: (episode) => moviePageHooks?.open(episode),
            close: (episode) => moviePageHooks?.close(episode),
          );
          void settle({Duration? after}) {
            final shownEpisode =
                model.focusedEpisode ?? model.season?.episodes.firstOrNull;
            final match = allEpisodes.where(
              (e) =>
                  e.seasonNumber == shownEpisode?.season &&
                  e.episodeNumber == shownEpisode?.episode,
            );
            if (match.isNotEmpty) start.settle(match.first, after: after);
          }

          settle(after: Duration.zero);
          model.addListener(settle);
        } on Object catch (error, stack) {
          InputTiming.logger?.warn(
            'seasons for ${item.id} not loaded',
            error: error,
            stack: stack,
          );
        }
      }(),
    );
  }

  String? plotOf(TmdbDetails details) {
    final aggregateFa = farsi ? details.overviewFa : null;
    if (aggregateFa == null || aggregateFa.trim().isEmpty) return null;
    return storyAfter(aggregateFa);
  }

  // 0 ms SWR hydration: if we already have cached details (even stale past
  // TTL), render them immediately with zero skeleton flash and revalidate
  // silently in the background.
  final cachedDetails = catalogue.peekDetails(item.id);
  if (cachedDetails != null) {
    final initialPlot = plotOf(cachedDetails);
    if (!cachedDetails.ratings.isEmpty) {
      scores.value = cachedDetails.ratings;
    }
    loaded.value = _TitleLoad(cachedDetails, initialPlot);
    if (isMovie) {
      hooksFor = cachedDetails;
      hooksOpened = true;
      moviePageHooks?.open(cachedDetails.item);
    }
  }

  Future<void> load() async {
    try {
      if (cachedDetails != null) {
        if (gone()) return;
        InputTiming.titleReady(item.id);
        InputTiming.flowMark('title', 'complete');
        startSecondaryLoads(cachedDetails, initialPlot: loaded.value?.plot);
        startSeriesLoads(cachedDetails);
        if (!catalogue.isDetailsFresh(item.id)) {
          final refreshed = await catalogue.revalidateDetails(item);
          if (refreshed == null || gone()) return;
          rememberTitle?.call(
            refreshed.item,
            poster: refreshed.poster,
            backdrop: refreshed.backdrop,
          );
          final current = loaded.value;
          if (current != null && _detailsChanged(current.details, refreshed)) {
            final nextPlot = plotOf(refreshed) ?? current.plot;
            loaded.value = _TitleLoad(
              refreshed,
              nextPlot,
              viewModel: current.viewModel,
              episodes: current.episodes,
              seasonNumbers: current.seasonNumbers,
            );
          }
          startSecondaryLoads(refreshed, initialPlot: loaded.value?.plot);
          startSeriesLoads(refreshed);
        }
        return;
      }

      // Cold open: details and Persian plot start concurrently.
      plotFuture = farsi ? persianPlotOf?.call(TmdbDetails(item: item)) : null;
      final details = await catalogue.details(item);
      rememberTitle?.call(
        details.item,
        poster: details.poster,
        backdrop: details.backdrop,
      );
      final plot = plotOf(details);
      if (gone()) return;
      InputTiming.titleReady(item.id);
      InputTiming.flowMark(
        'title',
        'complete',
      ); // essential details are in; deferred sections stream in progressively
      if (isMovie) {
        hooksFor = details;
        hooksOpened = true;
        moviePageHooks?.open(details.item);
      }
      loaded.value = _TitleLoad(details, plot);
      startSecondaryLoads(details, initialPlot: plot);
      startSeriesLoads(details);
    } on AppFailure catch (failure) {
      if (gone()) return;
      route.navigator?.removeRoute(route);
      if (!context.mounted) return;
      await showAppDialog<void>(
        context: context,
        builder: (_) => ErrorView(failure: failure),
      );
    } catch (_) {
      if (alive) route.navigator?.removeRoute(route);
      rethrow;
    }
  }

  Widget pageFor(BuildContext routeContext) {
    final l = loaded.value;
    final col = collection.value;
    final presentation = l == null
        ? cardPresentation
        : _presentationOf(
            l.details,
            summary: l.plot,
            ratings: scores.value,
            collectionName: col?.name ?? l.details.collectionName,
            collectionItems: col?.items ?? const <MediaItem>[],
            related: related.value,
          );
    void castTap(CastMember member) => _openPerson(
      routeContext,
      catalogue,
      member,
      onPlayMovie,
      onPlayEpisode,
      progress,
      onProgressSaved: onProgressSaved,
    );
    void linkTap(DetailLink link) => _openFilter(
      routeContext,
      catalogue,
      l!.details,
      link,
      onPlayMovie,
      onPlayEpisode,
      progress,
      onProgressSaved: onProgressSaved,
    );
    void tagTap(String tag) => _openFilter(
      routeContext,
      catalogue,
      l!.details,
      DetailLink(tag, tag, 'with_tags'),
      onPlayMovie,
      onPlayEpisode,
      progress,
      onProgressSaved: onProgressSaved,
    );
    void siblingTap(MediaItem sibling) => openTmdbDetail(
      routeContext,
      catalogue: catalogue,
      item: sibling,
      onPlayMovie: onPlayMovie,
      onPlayEpisode: onPlayEpisode,
      progress: progress,
      onProgressSaved: onProgressSaved,
    );
    if (isMovie) {
      return MovieDetailScreen(
        loading: l == null,
        presentation: presentation,
        onPlay: l == null
            ? null
            : () => onPlayMovie(routeContext, l.details.item),
        onCollectionTap: l == null ? null : siblingTap,
        onCastTap: castTap,
        onLinkTap: l == null ? null : linkTap,
        onTagTap: l == null ? null : tagTap,
      );
    }
    return SeriesDetailScreen(
      loading: l == null,
      presentation: presentation,
      viewModel: l?.viewModel ?? _noEpisodes,
      onLinkTap: l == null ? null : linkTap,
      onCastTap: castTap,
      onToggleEpisodeWatched:
          progress == null || l == null || l.viewModel == null
          ? null
          : (episode) {
              final model = l.viewModel!;
              final markWatched = !episode.watched;
              model.setEpisodeWatched(
                episode.season,
                episode.episode,
                markWatched,
              );
              final match = l.episodes.cast<MediaItem?>().firstWhere(
                (e) =>
                    e?.seasonNumber == episode.season &&
                    e?.episodeNumber == episode.episode,
                orElse: () => null,
              );
              if (match != null) {
                if (markWatched) {
                  final total = match.duration ?? episode.duration;
                  unawaited(
                    progress.upsert(
                      PlaybackProgress(
                        mediaId: match.id,
                        position: total,
                        duration: total,
                        completed: true,
                        updatedAt: DateTime.now().toUtc(),
                      ),
                    ),
                  );
                } else {
                  unawaited(progress.clear(match.id));
                }
              }
              onProgressSaved?.call();
            },
      onMarkSeasonWatched: progress == null || l == null || l.viewModel == null
          ? null
          : (seasonNumber) {
              final model = l.viewModel!;
              final season = model.seasons.cast<SeriesSeason?>().firstWhere(
                (s) => s?.number == seasonNumber,
                orElse: () => null,
              );
              if (season == null || !season.loaded || season.episodes.isEmpty) {
                return;
              }
              final markWatched = !season.allWatched;
              model.setSeasonWatched(seasonNumber, markWatched);
              final now = DateTime.now().toUtc();
              final seenIds = <String>{};
              for (final ep in l.episodes) {
                if (ep.seasonNumber != seasonNumber) continue;
                if (!seenIds.add(ep.id)) continue;
                if (markWatched) {
                  final total = ep.duration ?? Duration.zero;
                  unawaited(
                    progress.upsert(
                      PlaybackProgress(
                        mediaId: ep.id,
                        position: total,
                        duration: total,
                        completed: true,
                        updatedAt: now,
                      ),
                    ),
                  );
                } else {
                  unawaited(progress.clear(ep.id));
                }
              }
              onProgressSaved?.call();
            },
      onPlay: (episode) {
        final all = l!.episodes;
        // The next season is fetched now so that auto-play next can walk
        // into it when this episode ends.
        final next = l.seasonNumbers
            .where((n) => n > episode.season)
            .firstOrNull;
        if (next != null) unawaited(l.viewModel!.ensureLoaded(next));
        final match = all.firstWhere(
          (e) =>
              e.seasonNumber == episode.season &&
              e.episodeNumber == episode.episode,
        );
        onPlayEpisode(routeContext, match, all);
      },
    );
  }

  route = AppPageRoute<void>(
    settings: RouteSettings(
      name: isMovie ? 'MovieDetailScreen' : 'SeriesDetailScreen',
    ),
    builder: (routeContext) => Material(
      child: ListenableBuilder(
        listenable: Listenable.merge([loaded, scores, collection, related]),
        builder: (_, _) => pageFor(routeContext),
      ),
    ),
  );
  final guardToken = guard.begin(guardKey, route);
  WidgetsBinding.instance.addPostFrameCallback(
    (_) => InputTiming.flowMark(flow, 'pushed'),
  );
  unawaited(load());
  try {
    await pushAndRestoreFocus(navigator, route);
  } finally {
    guard.finish(guardToken, route);
    alive = false;
    headStart?.dispose();
    if (hooksOpened) moviePageHooks?.close(hooksFor!.item);
    loaded.dispose();
    scores.dispose();
    collection.dispose();
    related.dispose();
  }
}

/// Compares visible fields of two [TmdbDetails] snapshots so background SWR
/// revalidation only triggers a rebuild when newer data actually differs.
bool _detailsChanged(TmdbDetails a, TmdbDetails b) {
  if (a.item.title != b.item.title ||
      a.item.year != b.item.year ||
      a.item.duration != b.item.duration ||
      a.item.imdbId != b.item.imdbId ||
      a.overview != b.overview ||
      a.overviewFa != b.overviewFa ||
      a.tagline != b.tagline ||
      a.poster != b.poster ||
      a.backdrop != b.backdrop ||
      a.logo != b.logo ||
      a.collectionId != b.collectionId ||
      a.collectionName != b.collectionName ||
      a.ratings.imdb != b.ratings.imdb ||
      a.ratings.rottenTomatoes != b.ratings.rottenTomatoes ||
      a.ratings.tmdb != b.ratings.tmdb ||
      a.genres.length != b.genres.length ||
      a.tags.length != b.tags.length ||
      a.people.length != b.people.length ||
      a.seasons.length != b.seasons.length) {
    return true;
  }
  for (var i = 0; i < a.people.length; i++) {
    if (a.people[i].id != b.people[i].id ||
        a.people[i].name != b.people[i].name ||
        a.people[i].profilePath != b.people[i].profilePath) {
      return true;
    }
  }
  for (var i = 0; i < a.genres.length; i++) {
    if (a.genres[i] != b.genres[i]) return true;
  }
  return false;
}

/// What the title page shows once the network has answered.
class _TitleLoad {
  _TitleLoad(
    this.details,
    this.plot, {
    this.viewModel,
    this.episodes = const [],
    this.seasonNumbers = const [],
  });

  final TmdbDetails details;
  final String? plot;
  final SeriesViewModel? viewModel;
  final List<MediaItem> episodes;
  final List<int> seasonNumbers;
}

final _noEpisodes = SeriesViewModel(seasons: const []);

double? _watchedFraction(PlaybackProgress? saved) =>
    saved != null && saved.duration > Duration.zero && !saved.completed
    ? saved.position.inMilliseconds / saved.duration.inMilliseconds
    : null;

bool _isWatched(PlaybackProgress? saved) => saved?.completed ?? false;

/// The season of the newest saved progress of this show, else the first.
Future<int> _seasonWithProgress(
  ProgressRepository? progress,
  TmdbDetails details,
  List<TmdbSeasonSummary> seasons,
) async {
  final first = seasons.isEmpty ? 1 : seasons.first.number;
  final tmdbId = details.item.tmdbId;
  if (progress == null || tmdbId == null) return first;
  final pattern = RegExp(
    '^tmdb:tv:$tmdbId'
    r':s(\d+)e\d+$',
  );
  for (final entry in await progress.history(limit: 200)) {
    final number = pattern.firstMatch(entry.mediaId)?.group(1);
    if (number != null && seasons.any((s) => s.number == int.parse(number))) {
      return int.parse(number);
    }
  }
  return first;
}

MovieDetailPresentation _presentationOf(
  TmdbDetails details, {
  String? summary,
  TitleRatings ratings = const TitleRatings(),
  String? collectionName,
  List<MediaItem> collectionItems = const <MediaItem>[],
  List<MediaItem> related = const <MediaItem>[],
}) => MovieDetailPresentation(
  item: details.item,
  poster: details.poster,
  logo: details.logo,
  year: details.item.year?.toString(),
  runtime: details.item.duration,
  imdbRating: ratings.imdb,
  rottenTomatoes: ratings.rottenTomatoes,
  tmdbRating: ratings.tmdb,
  genres: details.genres,
  tags: details.tags,
  collectionName: collectionName,
  collectionItems: collectionItems,
  related: related,
  links: [
    if (details.item.year case final year?)
      DetailLink(
        '$year',
        '$year',
        details.item.kind == MediaKind.movie
            ? 'primary_release_year'
            : 'first_air_date_year',
      ),
    for (final genre in details.genreIds)
      DetailLink(genre.name, '${genre.id}', 'with_genres'),
    for (final keyword in details.keywords)
      DetailLink(keyword.name, '${keyword.id}', 'with_keywords'),
    for (final country in details.countries)
      DetailLink(
        country.name == 'United States of America'
            ? 'United States'
            : country.name,
        country.code,
        'with_origin_country',
      ),
  ],
  cast: [
    for (final person in details.people)
      CastMember(
        name: person.name,
        role: person.role,
        id: person.id,
        isCrew: person.isCrew,
        photo: genoImageUri(person.profilePath, TmdbImageSize.profile),
      ),
  ],
  tagline: details.tagline,
  summary: summary ?? details.overview,
);

SeriesEpisode _episodeOf(
  MediaItem episode,
  double? progress, {
  bool watched = false,
}) => SeriesEpisode(
  season: episode.seasonNumber!,
  episode: episode.episodeNumber!,
  title: episode.subtitle ?? episode.title,
  duration: episode.duration ?? Duration.zero,
  description: '',
  still: episode.artwork,
  progress: watched ? null : progress,
  watched: watched,
);

Future<void> _openFilter(
  BuildContext context,
  TmdbCatalogue catalogue,
  TmdbDetails details,
  DetailLink link,
  void Function(BuildContext, MediaItem) onPlayMovie,
  void Function(BuildContext, MediaItem, List<MediaItem>) onPlayEpisode,
  ProgressRepository? progress, {
  VoidCallback? onProgressSaved,
}) {
  return openTmdbGrid(
    context,
    catalogue: catalogue,
    title: link.label,
    query: titleQueryForDetailLink(
      kind: details.item.kind == MediaKind.movie
          ? TitleKind.movie
          : TitleKind.tv,
      link: link,
    ),
    onItemTap: (item) => openTmdbDetail(
      context,
      catalogue: catalogue,
      item: item,
      onPlayMovie: onPlayMovie,
      onPlayEpisode: onPlayEpisode,
      progress: progress,
      onProgressSaved: onProgressSaved,
    ),
  );
}

/// Pushes a person's page (portrait, movies and shows they appear in).
Future<void> _openPerson(
  BuildContext context,
  TmdbCatalogue catalogue,
  CastMember member,
  void Function(BuildContext, MediaItem) onPlayMovie,
  void Function(BuildContext, MediaItem, List<MediaItem>) onPlayEpisode,
  ProgressRepository? progress, {
  VoidCallback? onProgressSaved,
}) async {
  final navigator = Navigator.of(context);
  final guard = _routePushGuardFor(navigator);
  final guardKey = 'person:${member.id ?? member.name}';
  if (guard.shouldIgnore(guardKey)) return;
  final detailEntry = context
      .getInheritedWidgetOfExactType<PageEntryFocus>()
      ?.entry;
  final opener = FocusManager.instance.primaryFocus;
  final route = AppPageRoute<void>(
    settings: const RouteSettings(name: 'PersonDetailScreen'),
    builder: (pageContext) => PopOnEscape(
      child: Stack(
        children: [
          _CatalogueOptionsView(
            catalogue: catalogue,
            person: member,
            builder: (options, _) => PersonDetailScreen(
              person: member,
              memory: FocusMemory(),
              initialKind: options.kind,
              source: (query, page) => loadTmdbTitlePage(
                catalogue,
                query,
                page,
                logger: InputTiming.logger,
              ),
              genresByKind: options.genres,
              countries: options.countries,
              onTitleTap: (item) => openTmdbDetail(
                pageContext,
                catalogue: catalogue,
                item: item,
                onPlayMovie: onPlayMovie,
                onPlayEpisode: onPlayEpisode,
                progress: progress,
                onProgressSaved: onProgressSaved,
              ),
            ),
          ),
          const Positioned(top: 0, left: 0, child: PageBackButton()),
        ],
      ),
    ),
  );
  final guardToken = guard.begin(guardKey, route);
  try {
    await pushAndRestoreFocus(navigator, route);
  } finally {
    guard.finish(guardToken, route);
  }
  if (!context.mounted) return;
  // Safe fallback restoration on Back: if the cast card's FocusNode detached
  // while PersonDetailScreen was open (or pointer tap left opener unset),
  // restore focus cleanly inside detail-page rather than dropping to Home.
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!context.mounted) return;
    if (ModalRoute.of(context)?.isCurrent == false) return;
    if (opener != null && opener.context != null && opener.canRequestFocus) {
      if (!opener.hasFocus) opener.requestFocus();
      return;
    }
    final fallback = detailEntry?.node;
    if (fallback != null &&
        fallback.context != null &&
        fallback.canRequestFocus) {
      fallback.requestFocus();
      return;
    }
    final scope = FocusScope.of(context);
    if (scope.canRequestFocus) {
      scope.requestFocus();
    }
  });
}

Future<void> openTmdbGrid(
  BuildContext context, {
  required TmdbCatalogue catalogue,
  required TitleQuery query,
  required String title,
  required ValueChanged<MediaItem> onItemTap,
  GridSnapshotCache? snapshotCache,
}) => pushAndRestoreFocus(
  Navigator.of(context),
  AppPageRoute<void>(
    builder: (_) => PopOnEscape(
      child: _DwellPagedGridHost(
        catalogue: catalogue,
        query: query,
        title: title,
        onItemTap: onItemTap,
        snapshotCache: snapshotCache ?? catalogueGridSnapshots,
        autofocus: true,
      ),
    ),
  ),
);

/// Menu order: Home, Movies, TV shows, Genres, Liked, Search.
List<AppDestination> tmdbDestinations({
  required TmdbCatalogue catalogue,
  required FavouritesRepository favourites,
  required ProgressRepository progress,
  required FutureOr<void> Function(BuildContext context, MediaItem item)
  onItemTap,
  Listenable? libraryChanged,
  bool Function()? isPlaybackActive,
  AppLogger? logger,
}) => [
  AppDestination(
    id: 'home',
    label: lookupAppStrings(const Locale('en')).common_home,
    labelOf: (s) => s.common_home,
    icon: PhosphorIconsRegular.house,
    activeIcon: PhosphorIconsFill.house,
    builder: (_) => TmdbHomeView(
      catalogue: catalogue,
      favourites: favourites,
      progress: progress,
      libraryChanged: libraryChanged,
      isPlaybackActive: isPlaybackActive,
      onItemTap: onItemTap,
      logger: logger,
    ),
  ),
  for (final (id, label, icon, activeIcon, kind) in [
    (
      'movies',
      (AppStrings s) => s.common_movies,
      PhosphorIconsRegular.filmSlate,
      PhosphorIconsFill.filmSlate,
      TitleKind.movie,
    ),
    (
      'tv',
      (AppStrings s) => s.common_tvShows,
      PhosphorIconsRegular.television,
      PhosphorIconsFill.television,
      TitleKind.tv,
    ),
  ])
    AppDestination(
      id: id,
      label: label(lookupAppStrings(const Locale('en'))),
      labelOf: label,
      icon: icon,
      activeIcon: activeIcon,
      builder: (context) => TmdbKindView(
        catalogue: catalogue,
        kind: kind,
        title: label(AppStrings.of(context)),
        onItemTap: (item) => onItemTap(context, item),
        isPlaybackActive: isPlaybackActive,
      ),
    ),
  AppDestination(
    id: 'genres',
    label: lookupAppStrings(const Locale('en')).common_genres,
    labelOf: (s) => s.common_genres,
    icon: PhosphorIconsRegular.squaresFour,
    activeIcon: PhosphorIconsFill.squaresFour,
    iconWidget: const GenresIcon(),
    builder: (_) => TmdbGenresView(catalogue: catalogue, onItemTap: onItemTap),
  ),
  AppDestination(
    id: 'liked',
    label: lookupAppStrings(const Locale('en')).common_liked,
    labelOf: (s) => s.common_liked,
    icon: PhosphorIconsRegular.heart,
    activeIcon: PhosphorIconsFill.heart,
    builder: (context) => TmdbLikedView(
      catalogue: catalogue,
      favourites: favourites,
      onItemTap: (item) => onItemTap(context, item),
      logger: logger,
    ),
  ),
  AppDestination(
    id: 'search',
    label: lookupAppStrings(const Locale('en')).common_search,
    labelOf: (s) => s.common_search,
    icon: PhosphorIconsRegular.magnifyingGlass,
    activeIcon: PhosphorIconsFill.magnifyingGlass,
    builder: (context) => TmdbSearchView(
      catalogue: catalogue,
      onItemTap: (item) => onItemTap(context, item),
      onPersonTap: (member) => _openPerson(
        context,
        catalogue,
        member,
        (ctx, movie) => onItemTap(ctx, movie),
        (ctx, episode, _) => onItemTap(ctx, episode),
        progress,
      ),
    ),
  ),
];

/// Movies / TV shows sidebar pages: the shared grid for one kind, no app bar.
class TmdbKindView extends StatelessWidget {
  const TmdbKindView({
    required this.catalogue,
    required this.kind,
    required this.title,
    required this.onItemTap,
    this.snapshotCache,
    this.isPlaybackActive,
    super.key,
  });
  final TmdbCatalogue catalogue;
  final TitleKind kind;
  final String title;
  final ValueChanged<MediaItem> onItemTap;
  final GridSnapshotCache? snapshotCache;
  final bool Function()? isPlaybackActive;
  @override
  Widget build(BuildContext context) => _DwellPagedGridHost(
    catalogue: catalogue,
    query: TitleQuery(
      kind: kind,
      base: TitleBase.trending,
      enableContentFilters: true,
    ),
    title: title,
    onItemTap: onItemTap,
    snapshotCache: snapshotCache ?? catalogueGridSnapshots,
    isPlaybackActive: isPlaybackActive,
    autofocus: false,
  );
}

class _DwellPagedGridHost extends StatefulWidget {
  const _DwellPagedGridHost({
    required this.catalogue,
    required this.query,
    required this.title,
    required this.onItemTap,
    required this.snapshotCache,
    required this.autofocus,
    this.isPlaybackActive,
  });

  final TmdbCatalogue catalogue;
  final TitleQuery query;
  final String title;
  final ValueChanged<MediaItem> onItemTap;
  final GridSnapshotCache snapshotCache;
  final bool autofocus;
  final bool Function()? isPlaybackActive;

  @override
  State<_DwellPagedGridHost> createState() => _DwellPagedGridHostState();
}

class _DwellPagedGridHostState extends State<_DwellPagedGridHost> {
  late final FocusDwellPrefetcher _dwell = FocusDwellPrefetcher(
    catalogue: widget.catalogue,
    isPlaybackActive: widget.isPlaybackActive,
    logger: InputTiming.logger,
  );

  @override
  void dispose() {
    _dwell.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _CatalogueOptionsView(
    catalogue: widget.catalogue,
    builder: (options, _) => PagedTitleGrid(
      source: (query, page) => loadTmdbTitlePage(
        widget.catalogue,
        query,
        page,
        logger: InputTiming.logger,
      ),
      initialQuery: widget.query,
      title: widget.title,
      genres: options.genres[widget.query.kind]!,
      countries: options.countries,
      snapshotCache: widget.snapshotCache,
      cacheKey: gridCacheKey(widget.title, widget.query),
      onFocused: (item) => _dwell.focus(context, item),
      onHovered: (item) => _dwell.hover(context, item),
      onItemTap: (item) {
        _dwell.cancel();
        widget.onItemTap(item);
      },
      autofocus: widget.autofocus,
    ),
  );
}

/// Genres sidebar page; a genre tile opens the shared grid with that genre
/// preselected.
class TmdbGenresView extends StatelessWidget {
  const TmdbGenresView({
    required this.catalogue,
    required this.onItemTap,
    super.key,
  });
  final TmdbCatalogue catalogue;
  final void Function(BuildContext context, MediaItem item) onItemTap;
  @override
  Widget build(BuildContext context) => _CatalogueOptionsView(
    catalogue: catalogue,
    builder: (options, reload) => GenresPage(
      genresByKind: options.genres,
      onRefresh: reload,
      onSeeAll: (query, title) => openTmdbGrid(
        context,
        catalogue: catalogue,
        query: query,
        title: title,
        onItemTap: (item) => onItemTap(context, item),
      ),
    ),
  );
}

/// Liked sidebar page: the favourites as the shared title grid, refreshed
/// whenever a title is liked or unliked.
class TmdbLikedView extends StatefulWidget {
  const TmdbLikedView({
    required this.catalogue,
    required this.favourites,
    required this.onItemTap,
    this.logger,
    super.key,
  });
  final TmdbCatalogue catalogue;
  final FavouritesRepository favourites;
  final ValueChanged<MediaItem> onItemTap;
  final AppLogger? logger;
  @override
  State<TmdbLikedView> createState() => _TmdbLikedViewState();
}

class _TmdbLikedViewState extends State<TmdbLikedView> {
  final _titles = <String, MediaItem>{};
  StreamSubscription<List<String>>? _subscription;
  List<String>? _ids;

  @override
  void initState() {
    super.initState();
    _subscription = widget.favourites.watchAll().listen((ids) {
      if (mounted) setState(() => _ids = ids);
    });
    widget.favourites.all().then((ids) {
      if (mounted && _ids == null) setState(() => _ids = ids);
    });
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  Future<TitlePage> _page(List<String> ids) async {
    final missing = ids.where((id) => !_titles.containsKey(id)).toList();
    for (final item in await loadTmdbTitles(
      widget.catalogue,
      missing,
      logger: widget.logger,
      snapshotOf: titleSnapshotOf,
      remember: rememberTitle,
    )) {
      _titles[item.id] = item;
    }
    return TitlePage(
      items: [for (final id in ids) ?_titles[id]],
      nextPage: null,
      metadata: const {},
    );
  }

  @override
  Widget build(BuildContext context) {
    final ids = _ids;
    if (ids == null) return const LoadingView(fullScreen: true);
    return PagedTitleGrid(
      key: ValueKey(ids.join(',')),
      source: (_, _) => _page(ids),
      initialQuery: TitleQuery(kind: TitleKind.movie),
      title: AppStrings.of(context).common_liked,
      showFilters: false,
      empty: EmptyView(
        key: const ValueKey('title-grid-empty'),
        icon: PhosphorIconsRegular.heart,
        headline: AppStrings.of(context).liked_emptyTitle,
        body: AppStrings.of(context).liked_emptyBody,
        primaryLabel: AppStrings.of(context).liked_browseMovies,
        onPrimary: () => AppShellScope.selectOf(context)?.call('movies'),
      ),
      onItemTap: widget.onItemTap,
      autofocus: false,
    );
  }
}

class TmdbSearchView extends StatefulWidget {
  const TmdbSearchView({
    required this.catalogue,
    required this.onItemTap,
    this.onPersonTap,
    super.key,
  });
  final TmdbCatalogue catalogue;
  final ValueChanged<MediaItem> onItemTap;
  final ValueChanged<CastMember>? onPersonTap;

  @override
  State<TmdbSearchView> createState() => _TmdbSearchViewState();
}

class _TmdbSearchViewState extends State<TmdbSearchView> {
  final Map<String, CastMember> _castByPersonId = <String, CastMember>{};

  List<MediaItem> _localPrefixMatches(String query) {
    final hits = widget.catalogue.client.cachedPrefixMatches(query, limit: 8);
    return <MediaItem>[
      for (final hit in hits) widget.catalogue.titleItem(hit),
    ];
  }

  Future<TitlePage> _pageSource(TitleQuery query, int page) =>
      loadTmdbTitlePage(
        widget.catalogue,
        query,
        page,
        logger: InputTiming.logger,
      );

  Future<List<UiPerson>> _searchPeople(
    String query, {
    RequestCancelToken? cancel,
  }) async {
    final people = await widget.catalogue.client.searchPeople(
      query,
      cancel: cancel,
    );
    final results = <UiPerson>[];
    for (final p in people) {
      final id = p.imdbId ?? '${p.id ?? p.name}';
      final photoUri = genoImageUri(p.profilePath, TmdbImageSize.profile);
      _castByPersonId[id] = CastMember(
        id: p.id,
        name: p.name,
        role: p.role,
        isCrew: p.isCrew,
        photo: photoUri,
      );
      results.add(
        UiPerson(
          id: id,
          name: p.name,
          role: p.role,
          photoUrl: photoUri?.toString(),
        ),
      );
    }
    return results;
  }

  @override
  Widget build(BuildContext context) => _CatalogueOptionsView(
    catalogue: widget.catalogue,
    builder: (options, _) => SearchScreen(
      debounce: LibrarySearchController.defaultDebounce,
      localSearch: _localPrefixMatches,
      source: _pageSource,
      peopleSearch: _searchPeople,
      onPersonTap: widget.onPersonTap == null
          ? null
          : (person) {
              final member =
                  _castByPersonId[person.id] ??
                  CastMember(name: person.name, role: person.role);
              widget.onPersonTap!(member);
            },
      genresByKind: options.genres,
      countries: options.countries,
      onItemTap: widget.onItemTap,
    ),
  );
}

typedef _CatalogueOptions = ({
  TitleKind kind,
  Map<TitleKind, List<TitleFilterOption<int>>> genres,
  List<TitleFilterOption<String>> countries,
});

class _CatalogueOptionsView extends StatefulWidget {
  const _CatalogueOptionsView({
    required this.catalogue,
    required this.builder,
    this.person,
  });
  final TmdbCatalogue catalogue;
  final CastMember? person;
  final Widget Function(
    _CatalogueOptions options,
    Future<void> Function() reload,
  )
  builder;
  @override
  State<_CatalogueOptionsView> createState() => _CatalogueOptionsViewState();
}

class _CatalogueOptionsViewState extends State<_CatalogueOptionsView> {
  late Future<_CatalogueOptions> _options = _load();

  /// Pull-to-refresh: the old options stay on screen until the new ones are
  /// in; a failure is shown by the page's own error view (the awaited future).
  Future<void> _reload() async {
    final next = _load();
    try {
      await next;
    } on Object {
      // Shown by the FutureBuilder below once [next] is the current future.
    }
    if (mounted) setState(() => _options = next);
  }

  Future<_CatalogueOptions> _load() async {
    final client = widget.catalogue.client;
    var genres = await Future.wait([
      client.genres(isTv: false),
      client.genres(isTv: true),
    ]);
    // Cold/empty-cache boot (e.g. Apple TV initial launch) can return empty
    // genre lists on the first read; retry once automatically before rendering.
    if (genres[0].isEmpty && genres[1].isEmpty) {
      genres = await Future.wait([
        client.genres(isTv: false),
        client.genres(isTv: true),
      ]);
    }
    final countries = await client.countries();
    final person = widget.person;
    final ({int movies, int tv})? counts;
    if (person == null || person.id == null) {
      counts = null;
    } else {
      ({int movies, int tv}) loaded;
      try {
        loaded = await client.personCreditCounts(
          person.id!,
          crew: person.isCrew,
        );
      } on AppFailure catch (failure, stack) {
        if (failure.code != 'provider.not_found') rethrow;
        InputTiming.logger?.warn(
          'personCreditCounts(${person.id}) not found',
          error: failure,
          stack: stack,
        );
        loaded = (movies: 0, tv: 0);
      }
      counts = loaded;
    }
    return (
      kind: counts != null && counts.tv > counts.movies
          ? TitleKind.tv
          : TitleKind.movie,
      genres: {
        for (final kind in TitleKind.values)
          kind: [
            for (final genre in genres[kind.index])
              TitleFilterOption(genre.id, genre.name),
          ],
      },
      countries: [
        for (final country in countries)
          TitleFilterOption(country.code, country.name),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).scaffoldBackgroundColor,
    child: FutureBuilder<_CatalogueOptions>(
      future: _options,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return ErrorView(
            failure: snapshot.error is AppFailure
                ? snapshot.error! as AppFailure
                : UnexpectedFailure(
                    cause: snapshot.error,
                    stack: snapshot.stackTrace,
                  ),
            onRetry: () => setState(() => _options = _load()),
            fullScreen: true,
          );
        }
        if (!snapshot.hasData) return const LoadingView(fullScreen: true);
        return widget.builder(snapshot.data!, _reload);
      },
    ),
  );
}

/// Announces that playback saved a position (see [TmdbHomeView.libraryChanged]).
final class LibraryChanges extends ChangeNotifier {
  void announce() => notifyListeners();
}
