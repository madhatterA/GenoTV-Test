import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart'
    show AppFailure, RequestCancelToken, RequestCancelledException;
import 'package:flutter/foundation.dart';

import '../navigation/input_timing.dart';

/// One search request. `search_view_model.dart`'s `SearchFunction` typedef
/// is reused so callers already wired to it (e.g. `SearchScreen`) do not
/// need a second function shape.
typedef LibrarySearchFunction = Future<List<MediaItem>> Function(String query);

/// Synchronous local prefix-match callback queried immediately while the
/// debounced live search is pending (`S43`).
typedef LibraryLocalSearchFunction = List<MediaItem> Function(String query);

/// A results group keyed by [MediaKind] — `PlexHomeViewController.swift`'s
/// search flow sections its hub results by kind (Movies / Shows / Episodes).
/// The key is the [kind] itself (stable across rebuilds/re-sorts), never a
/// list index, so headers/dividers built from it never move under a
/// concurrent update — `phase-03` step 4: "a new query must not briefly show
/// the old query's group title."
@immutable
class SearchResultGroup {
  const SearchResultGroup({required this.kind, required this.items});

  final MediaKind kind;
  final List<MediaItem> items;

  String get title => switch (kind) {
    MediaKind.movie => 'Movies',
    MediaKind.episode => 'Episodes',
    MediaKind.other => 'Other',
  };
}

enum LibrarySearchStatus { prompt, recents, loading, results, noResults, error }

/// Race-safe, threshold/debounced search over a library, matching
/// `SearchCells`/`PlexHomeViewController`'s recent-search UX (Decisions
/// table in `phase-03-library-search.md`):
///
/// - Below 2 trimmed characters: no request; show the prompt state, or up
///   to 10 deduplicated recents if any exist.
/// - At/above 2 characters: 350ms after the last keystroke, issue a search
///   tagged with a monotonically increasing request token. A result (or
///   error) is only applied if its token is still the latest AND the
///   normalized query it was issued for still matches the current input —
///   together these reject both an out-of-order completion (A→B, A lands
///   last) and a stale error arriving after a newer request.
/// - Activating a recent term runs immediately (no debounce) with a fresh
///   token.
/// - Retry re-issues the current query with a fresh token.
class LibrarySearchController extends ChangeNotifier {
  LibrarySearchController({
    required this.search,
    this.localSearch,
    Duration debounce = defaultDebounce,
    this._recentCapacity = 10,
  }) : _debounceDuration = debounce;

  /// Default typing debounce (`180 ms`) for responsive typeahead (`S43`).
  static const Duration defaultDebounce = Duration(milliseconds: 180);

  /// Maximum query length (in Unicode runes) forwarded to search backends so
  /// oversized inputs (e.g. 200+ char pastes) never stall or fail (`S21`).
  static const int maxQueryLength = 120;

  /// Trims, collapses internal whitespace, and safely clamps [value] to
  /// [maxQueryLength] Unicode runes without splitting multibyte UTF-8 runes or
  /// UTF-16 surrogate pairs (`S21`).
  static String clampQuery(String value) {
    final cleaned = value.trim().replaceAll(RegExp(r'\s+'), ' ');
    final runes = cleaned.runes;
    if (runes.length <= maxQueryLength) return cleaned;
    return String.fromCharCodes(runes.take(maxQueryLength)).trimRight();
  }

  /// Canonical query key used for deduplication, recents, and request matching.
  static String normalizeQuery(String value) => clampQuery(value).toLowerCase();

  final LibrarySearchFunction search;
  final LibraryLocalSearchFunction? localSearch;
  final Duration _debounceDuration;
  final int _recentCapacity;

  Timer? _debounceTimer;
  int _token = 0;
  RequestCancelToken? _activeCancel;
  bool _activeSearchIsFull = false;
  String? _pendingNormalized;
  String? _inFlightNormalized;
  bool _inFlightWasFull = false;
  String? _lastCompletedNormalized;
  bool _lastCompletedWasFull = false;
  bool _upgradingToFull = false;
  bool _showingLocalMatches = false;

  String _query = '';
  LibrarySearchStatus _status = LibrarySearchStatus.prompt;
  List<SearchResultGroup> _groups = const <SearchResultGroup>[];
  Object? _error;
  final List<String> _recents = <String>[];

  String get query => _query;
  LibrarySearchStatus get status => _status;
  bool get isBusy =>
      _status == LibrarySearchStatus.loading || _upgradingToFull;
  bool get isShowingLocalMatches => _showingLocalMatches;
  bool get activeSearchIsFull => _activeSearchIsFull;
  RequestCancelToken? get activeCancelToken => _activeCancel;
  bool get lastSearchWasFull => _lastCompletedWasFull;
  List<SearchResultGroup> get groups =>
      List<SearchResultGroup>.unmodifiable(_groups);
  Object? get error => _error;
  List<String> get recents => List<String>.unmodifiable(_recents);

  /// Total result count across all groups — for callers that only need a
  /// flat count/list without caring about section boundaries.
  List<MediaItem> get flatResults =>
      _groups.expand((group) => group.items).toList(growable: false);

  void _cancelActiveRequest() {
    _activeCancel?.cancel();
    _activeCancel = null;
    _inFlightNormalized = null;
    _inFlightWasFull = false;
    _upgradingToFull = false;
  }

  void updateQuery(String value) {
    _query = value;
    final normalized = _normalize(value);
    if (normalized.length < 2) {
      _debounceTimer?.cancel();
      _pendingNormalized = null;
      _cancelActiveRequest();
      _lastCompletedNormalized = null;
      _lastCompletedWasFull = false;
      _showingLocalMatches = false;
      _token++; // invalidate any in-flight request
      _groups = const <SearchResultGroup>[];
      _error = null;
      _status = _recents.isEmpty
          ? LibrarySearchStatus.prompt
          : LibrarySearchStatus.recents;
      notifyListeners();
      return;
    }
    if (_status != LibrarySearchStatus.error &&
        _status != LibrarySearchStatus.prompt &&
        _status != LibrarySearchStatus.recents) {
      if (_debounceTimer?.isActive == true && _pendingNormalized == normalized) {
        return;
      }
      if (_inFlightNormalized == normalized) {
        return;
      }
      if (!_showingLocalMatches &&
          _lastCompletedNormalized == normalized &&
          (_status == LibrarySearchStatus.results ||
              _status == LibrarySearchStatus.noResults)) {
        return;
      }
    }
    _debounceTimer?.cancel();
    _cancelActiveRequest();
    _pendingNormalized = normalized;
    _lastCompletedNormalized = null;
    _lastCompletedWasFull = false;
    _error = null;
    InputTiming.flowBegin('search'); // the last key press
    final localMatches = localSearch?.call(normalized) ?? const <MediaItem>[];
    if (localMatches.isNotEmpty) {
      _groups = _groupResults(localMatches);
      _showingLocalMatches = true;
      _upgradingToFull = true;
      _status = LibrarySearchStatus.results;
      InputTiming.flowMark('search', 'local');
    } else {
      _showingLocalMatches = false;
      _status = LibrarySearchStatus.loading;
    }
    notifyListeners();
    final requestToken = ++_token;
    _debounceTimer = Timer(_debounceDuration, () {
      _pendingNormalized = null;
      unawaited(_run(normalized, requestToken, full: false));
    });
  }

  /// Runs an explicit full search immediately without debounce, upgrading
  /// typeahead or local prefix results when the user submits (`0 ms`).
  void submit() {
    _debounceTimer?.cancel();
    _pendingNormalized = null;
    final normalized = _normalize(_query);
    if (normalized.length < 2) return;
    if (_status == LibrarySearchStatus.error) {
      retry();
      return;
    }
    if (_status != LibrarySearchStatus.prompt &&
        _status != LibrarySearchStatus.recents) {
      if (_inFlightNormalized == normalized && _inFlightWasFull) return;
      if (!_showingLocalMatches &&
          _lastCompletedNormalized == normalized &&
          _lastCompletedWasFull &&
          (_status == LibrarySearchStatus.results ||
              _status == LibrarySearchStatus.noResults)) {
        return;
      }
    }
    final keepVisible =
        (_lastCompletedNormalized == normalized || _showingLocalMatches) &&
        _status == LibrarySearchStatus.results;
    _cancelActiveRequest();
    _upgradingToFull = keepVisible;
    if (!keepVisible) {
      _status = LibrarySearchStatus.loading;
    }
    _error = null;
    InputTiming.flowBegin('search');
    notifyListeners();
    unawaited(_run(normalized, ++_token, full: true));
  }

  /// Activates a recent term: populates [query] and runs immediately with
  /// no debounce (`phase-03` step 5).
  void activateRecent(String term) {
    _debounceTimer?.cancel();
    _pendingNormalized = null;
    _cancelActiveRequest();
    _query = term;
    final normalized = _normalize(term);
    if (normalized.length < 2) return;
    _lastCompletedNormalized = null;
    _lastCompletedWasFull = false;
    _status = LibrarySearchStatus.loading;
    _error = null;
    InputTiming.flowBegin('search');
    notifyListeners();
    unawaited(_run(normalized, ++_token, full: true));
  }

  /// Re-issues the current query with a fresh token.
  void retry() {
    final normalized = _normalize(_query);
    if (normalized.length < 2) return;
    _debounceTimer?.cancel();
    _pendingNormalized = null;
    _cancelActiveRequest();
    _lastCompletedNormalized = null;
    _lastCompletedWasFull = false;
    _status = LibrarySearchStatus.loading;
    _error = null;
    InputTiming.flowBegin('search');
    notifyListeners();
    unawaited(_run(normalized, ++_token, full: true));
  }

  Future<void> _run(
    String normalized,
    int requestToken, {
    required bool full,
  }) async {
    final cancelToken = RequestCancelToken();
    _activeCancel = cancelToken;
    _activeSearchIsFull = full;
    _inFlightNormalized = normalized;
    _inFlightWasFull = full;
    try {
      final results = await search(normalized);
      if (cancelToken.isCancelled || !_isCurrent(requestToken, normalized)) {
        return;
      }
      _inFlightNormalized = null;
      _inFlightWasFull = false;
      _upgradingToFull = false;
      _lastCompletedNormalized = normalized;
      _lastCompletedWasFull = full;
      _applyResults(normalized, results);
    } on RequestCancelledException catch (error) {
      if (cancelToken.isCancelled || !_isCurrent(requestToken, normalized)) {
        return;
      }
      _applyError(error);
    } catch (error) {
      if (cancelToken.isCancelled || !_isCurrent(requestToken, normalized)) {
        return;
      }
      if (error is AppFailure && error.code == 'provider.not_found') {
        _inFlightNormalized = null;
        _inFlightWasFull = false;
        _upgradingToFull = false;
        _lastCompletedNormalized = normalized;
        _lastCompletedWasFull = full;
        _applyResults(normalized, const <MediaItem>[]);
        return;
      }
      _applyError(error);
    }
  }

  void _applyError(Object error) {
    _inFlightNormalized = null;
    _inFlightWasFull = false;
    _upgradingToFull = false;
    _showingLocalMatches = false;
    _lastCompletedNormalized = null;
    _lastCompletedWasFull = false;
    _error = error;
    _status = LibrarySearchStatus.error;
    notifyListeners();
  }

  bool _isCurrent(int requestToken, String normalized) =>
      requestToken == _token && normalized == _normalize(_query);

  List<SearchResultGroup> _groupResults(List<MediaItem> results) {
    final seen = <String>{};
    final byKind = <MediaKind, List<MediaItem>>{};
    for (final item in results) {
      if (!seen.add(item.id)) continue;
      (byKind[item.kind] ??= <MediaItem>[]).add(item);
    }
    // Stable kind order so a group's position never depends on which items
    // happened to arrive first.
    const order = <MediaKind>[
      MediaKind.movie,
      MediaKind.episode,
      MediaKind.other,
    ];
    return <SearchResultGroup>[
      for (final kind in order)
        if (byKind[kind] case final items?)
          SearchResultGroup(kind: kind, items: items),
    ];
  }

  void _applyResults(String normalized, List<MediaItem> results) {
    InputTiming.flowMark('search', 'results');
    _showingLocalMatches = false;
    _remember(normalized);
    if (results.isEmpty) {
      _groups = const <SearchResultGroup>[];
      _status = LibrarySearchStatus.noResults;
      notifyListeners();
      return;
    }
    _groups = _groupResults(results);
    _status = LibrarySearchStatus.results;
    notifyListeners();
  }

  void _remember(String normalized) {
    _recents.remove(normalized);
    _recents.insert(0, normalized);
    if (_recents.length > _recentCapacity) {
      _recents.removeRange(_recentCapacity, _recents.length);
    }
  }

  String _normalize(String value) => normalizeQuery(value);

  @override
  void dispose() {
    _debounceTimer?.cancel();
    _cancelActiveRequest();
    super.dispose();
  }
}
