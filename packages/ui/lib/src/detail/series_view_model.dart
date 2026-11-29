import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:contracts/contracts.dart';

class SeriesEpisode {
  const SeriesEpisode({
    required this.season,
    required this.episode,
    required this.title,
    required this.duration,
    required this.description,
    this.still,
    this.progress,
  });

  final int season;
  final int episode;
  final String title;
  final Duration duration;
  final String description;
  final Uri? still;

  /// Watched fraction (0-1) of a partly watched episode; null otherwise.
  final double? progress;
}

class SeriesSeason {
  const SeriesSeason({
    required this.number,
    required this.title,
    required this.episodes,
    this.loaded = true,
  });

  final int number;
  final String title;
  final List<SeriesEpisode> episodes;

  /// False while the season's episodes have not been fetched yet (SPEED_PLAN P6).
  final bool loaded;
}

class SeriesViewModel extends ChangeNotifier {
  SeriesViewModel({
    required List<SeriesSeason> seasons,
    this.nextUpRepository,
    this.seriesId,
    this.loadSeason,
    this.onLoadError,
    int? initialSeason,
  }) : _seasons = List<SeriesSeason>.of(seasons),
       _selectedSeason =
           initialSeason ?? (seasons.isEmpty ? null : seasons.first.number),
       assert(
         nextUpRepository == null || seriesId != null,
         'seriesId is required when nextUpRepository is provided',
       );

  List<SeriesSeason> _seasons;
  List<SeriesSeason> get seasons => List<SeriesSeason>.unmodifiable(_seasons);

  /// Fetches one season's episodes when its tab is chosen; null = every
  /// season arrives loaded.
  final Future<List<SeriesEpisode>> Function(int number)? loadSeason;
  final void Function(Object error, StackTrace stack)? onLoadError;
  final _loading = <int>{};
  final NextUpRepository? nextUpRepository;
  final String? seriesId;
  int? _selectedSeason;
  SeriesEpisode? _focusedEpisode;
  SeriesEpisode? _nextUp;

  int? get selectedSeason => _selectedSeason;
  SeriesEpisode? get focusedEpisode => _focusedEpisode;
  SeriesEpisode? get nextUp => _nextUp;
  SeriesSeason? get season => seasons.cast<SeriesSeason?>().firstWhere(
    (value) => value?.number == _selectedSeason,
    orElse: () => null,
  );

  /// True while the selected season's episodes are being fetched.
  bool get seasonLoading => _loading.contains(_selectedSeason);

  /// Choosing the selected season again retries a failed fetch.
  void selectSeason(int number) {
    if (_selectedSeason != number) {
      _selectedSeason = number;
      _focusedEpisode = season?.episodes.firstOrNull;
      notifyListeners();
    }
    unawaited(ensureLoaded(number));
  }

  /// Fetches [number]'s episodes once; a failure goes to [onLoadError] and
  /// leaves the season not loaded.
  Future<void> ensureLoaded(int number) async {
    final index = _seasons.indexWhere((s) => s.number == number);
    final load = loadSeason;
    if (index < 0 || load == null || _seasons[index].loaded) return;
    if (!_loading.add(number)) return;
    notifyListeners();
    try {
      final episodes = await load(number);
      final old = _seasons[index];
      _seasons = List<SeriesSeason>.of(_seasons)
        ..[index] = SeriesSeason(
          number: old.number,
          title: old.title,
          episodes: episodes,
        );
      if (_selectedSeason == number) _focusedEpisode = episodes.firstOrNull;
    } on Object catch (error, stack) {
      onLoadError?.call(error, stack);
    } finally {
      _loading.remove(number);
      notifyListeners();
    }
  }

  void focusEpisode(SeriesEpisode episode) {
    if (_focusedEpisode == episode) return;
    _focusedEpisode = episode;
    notifyListeners();
  }

  Future<void> loadNextUp() async {
    final repository = nextUpRepository;
    final id = seriesId;
    if (repository == null || id == null) return;
    final entry = await repository.forSeries(id);
    _nextUp = entry == null ? null : _episode(entry.season, entry.episode);
    notifyListeners();
  }

  Future<void> setNextUp(SeriesEpisode episode, {String? mediaId}) async {
    _nextUp = episode;
    notifyListeners();
    final repository = nextUpRepository;
    final id = seriesId;
    if (repository == null || id == null) return;
    await repository.set(
      NextUpEntry(
        seriesId: id,
        mediaId: mediaId ?? '$id-s${episode.season}e${episode.episode}',
        season: episode.season,
        episode: episode.episode,
        updatedAt: DateTime.now().toUtc(),
      ),
    );
  }

  Future<void> clearNextUp() async {
    _nextUp = null;
    notifyListeners();
    final repository = nextUpRepository;
    final id = seriesId;
    if (repository == null || id == null) return;
    await repository.clear(id);
  }

  SeriesEpisode? _episode(int season, int episode) => _seasons
      .firstWhere(
        (value) => value.number == season,
        orElse: () => const SeriesSeason(number: -1, title: '', episodes: []),
      )
      .episodes
      .cast<SeriesEpisode?>()
      .firstWhere((value) => value?.episode == episode, orElse: () => null);
}
