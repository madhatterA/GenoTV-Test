import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import 'content_source_failure.dart';

/// Title source with fallback (Part 06): [sources] in priority order (TMDB,
/// MovieJavan, CCloud). A call goes to the active source; a timeout or network
/// failure moves on to the next one. While degraded, the first source is probed
/// in the background every [recheck] and becomes active again as soon as it
/// answers, so screens never wait on it. A "not found" is an answer, not a
/// cutoff, and is passed on unchanged. TMDB direct vs. proxy is already tried
/// inside the HTTP layer, so one TMDB failure here means both paths failed.
class FallbackCatalogue implements SourceProvider {
  FallbackCatalogue({
    required this.sources,
    // 12 s: a slow TV box needed 5.5 s for one TMDB call and fell into Limited mode at 5 s.
    this.timeout = const Duration(seconds: 12),
    this.recheck = const Duration(seconds: 60),
    this.logger,
    this.externalRouteChecks = false,
  }) : assert(sources.isNotEmpty);

  List<SourceProvider> sources;
  final Duration timeout;
  final Duration recheck;
  final AppLogger? logger;
  final bool externalRouteChecks;

  /// Failures of the active source in a row; the catalogue switches at this many.
  static const switchAfter = 2;
  int _failures = 0;
  int _active = 0;
  bool _databaseReachable = true;
  Timer? _probe;
  final _changes = StreamController<String>.broadcast();

  @override
  String get id => 'catalogue';
  @override
  String get displayName => 'Catalogue';

  /// Applies the user's Title API order (ids not listed keep their place at
  /// the end); the first source becomes active again (phase 14).
  void reorder(List<String> ids) {
    final rank = {for (var i = 0; i < ids.length; i++) ids[i]: i};
    sources = [...sources]
      ..sort((a, b) => (rank[a.id] ?? 99).compareTo(rank[b.id] ?? 99));
    _active = 0;
    _probe?.cancel();
    _probe = null;
    _changes.add(activeId);
  }

  /// Follow the checked database routes without changing a user-selected order.
  void databaseReachable(bool reachable) {
    _databaseReachable = reachable;
    if (!externalRouteChecks || sources.first.id != 'tmdb') return;
    if (reachable && _active != 0) _use(0);
    if (!reachable && _active == 0 && sources.length > 1) _use(1);
  }

  /// Id of the source titles currently come from.
  String get activeId => sources[_active].id;

  /// True when titles come from a fallback (shows the "Limited mode" notice).
  bool get limited => _active != 0;

  /// Emits the new [activeId] whenever the source changes.
  Stream<String> get changes => _changes.stream;

  @override
  Future<MediaPage> browse(BrowseQuery query) => _run((s) => s.browse(query));

  @override
  Future<MediaPage> search(String query, {int limit = 50}) =>
      _run((s) => s.search(query, limit: limit));

  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async => const [];

  Future<T> _run<T>(Future<T> Function(SourceProvider) call) async {
    // From the active source down, then the ones above it.
    final order = [
      if (externalRouteChecks &&
          !_databaseReachable &&
          _active != 0 &&
          sources.first.id == 'tmdb')
        0,
      for (var i = 0; i < sources.length; i++)
        if (!(externalRouteChecks &&
            !_databaseReachable &&
            _active != 0 &&
            sources.first.id == 'tmdb' &&
            (_active + i) % sources.length == 0))
          (_active + i) % sources.length,
    ];
    Object? last;
    for (final i in order) {
      try {
        final result = await call(sources[i]).timeout(
          timeout,
          onTimeout: () {
            logger?.warn('Catalogue ${sources[i].id} timeout after $timeout');
            throw ContentSourceFailure.network('timeout');
          },
        );
        // One failure only serves this call from the next source; the
        // active source changes after [switchAfter] failures in a row.
        final offlineCache =
            externalRouteChecks &&
            !_databaseReachable &&
            i == 0 &&
            sources.first.id == 'tmdb';
        if (!offlineCache && (i == _active || _failures >= switchAfter))
          _use(i);
        return result;
      } on ContentSourceFailure catch (error) {
        if (error.code == 'provider.not_found') rethrow;
        last = error;
        if (i == _active) _failures++;
      } on Object catch (error) {
        last = error;
        if (i == _active) _failures++;
      }
    }
    throw last!;
  }

  void _use(int index) {
    _failures = 0;
    if (index == _active) return;
    logger?.warn(
      index == 0
          ? 'Catalogue back on ${sources[0].id} (was ${sources[_active].id})'
          : 'Catalogue switched ${sources[_active].id} -> ${sources[index].id} '
                'after $switchAfter failures in a row',
    );
    _active = index;
    _changes.add(activeId);
    if (index == 0) {
      _probe?.cancel();
      _probe = null;
    } else {
      if (!externalRouteChecks)
        _probe ??= Timer.periodic(recheck, (_) => _probeFirst());
    }
  }

  bool _probing = false;

  Future<void> _probeFirst() async {
    if (_probing || _active == 0) return;
    _probing = true;
    try {
      await sources.first.browse(const BrowseQuery(limit: 1)).timeout(timeout);
      _use(0);
    } on Object {
      // Still cut off: stay on the fallback; the next tick tries again.
    } finally {
      _probing = false;
    }
  }

  @override
  Future<void> dispose() async {
    _probe?.cancel();
    await _changes.close();
  }
}
