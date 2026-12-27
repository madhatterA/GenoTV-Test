import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:ui/ui.dart';

import 'provider_accounts.dart' show loginCapableProviders, providerBuyUrls;
import 'source_cache.dart' show SourceResolveMetric;
import 'source_prefetch.dart';
import 'stream_health.dart';

/// Tracks rolling EWMA live resolve latency per provider ID (excluding 0 ms
/// cache hits so cached answers never skew live network speed).
class ProviderLatencyTracker {
  ProviderLatencyTracker({this.file, this.alpha = 0.35});

  final File? file;
  final double alpha;
  final Map<String, double> _ewmaMs = <String, double>{};

  double? latencyMs(String providerId) => _ewmaMs[providerId];

  Map<String, int> get snapshotMs => <String, int>{
    for (final entry in _ewmaMs.entries) entry.key: entry.value.round(),
  };

  void record(
    String providerId,
    Duration elapsed, {
    required bool fromCache,
  }) {
    if (fromCache) return;
    final ms = elapsed.inMilliseconds;
    if (ms <= 0) return;
    final prev = _ewmaMs[providerId];
    _ewmaMs[providerId] =
        prev == null ? ms.toDouble() : prev * (1 - alpha) + ms * alpha;
    _persist();
  }

  Future<void> load() async {
    final target = file;
    if (target == null || !await target.exists()) return;
    try {
      final decoded = jsonDecode(await target.readAsString());
      if (decoded is! Map) return;
      for (final entry in decoded.entries) {
        final v = entry.value;
        if (v is num && v > 0) {
          _ewmaMs[entry.key.toString()] = v.toDouble();
        }
      }
    } on Object {
      // Corrupt latency cache is non-fatal; start fresh.
    }
  }

  void _persist() {
    final target = file;
    if (target == null) return;
    unawaited(() async {
      try {
        await target.parent.create(recursive: true);
        await target.writeAsString(jsonEncode(_ewmaMs));
      } on Object {
        // Non-critical cache metadata.
      }
    }());
  }
}

/// Lightweight in-memory provider health, latency, route, and cache-hit
/// registry surfaced in Settings → Providers, Diagnostics, and log exports.
class ProviderHealthRegistry {
  ProviderHealthRegistry({
    required this.latency,
    this.routeTable,
    this.providerHosts = const <String, String>{},
  });

  final ProviderLatencyTracker latency;
  final RouteTable? routeTable;
  final Map<String, String> providerHosts;

  final Map<String, int> _cacheHits = <String, int>{};
  final Map<String, String> _lastOutcome = <String, String>{};

  void recordMetric(SourceResolveMetric metric) {
    if (metric.fromCache) {
      _cacheHits[metric.providerId] = (_cacheHits[metric.providerId] ?? 0) + 1;
    } else {
      latency.record(
        metric.providerId,
        Duration(milliseconds: metric.durationMs),
        fromCache: false,
      );
    }
    _lastOutcome[metric.providerId] = metric.outcome;
  }

  bool _usesProxy(String providerId) {
    final table = routeTable;
    final host = providerHosts[providerId];
    if (table == null || host == null) return false;
    final routes = table.routesFor(host);
    return routes.isNotEmpty && routes.first != 'direct';
  }

  UiProviderDiagnostics? diagnosticsFor(String providerId) {
    final outcome = _lastOutcome[providerId];
    final hits = _cacheHits[providerId] ?? 0;
    final ms = latency.latencyMs(providerId)?.round();
    final viaProxy = _usesProxy(providerId);
    if (outcome == null && hits == 0 && ms == null && !viaProxy) return null;
    final status = switch (outcome) {
      'provider.quota_reached' => UiProviderHealthStatus.rateLimited,
      'provider.auth_required' => UiProviderHealthStatus.signInNeeded,
      'provider.network' ||
      'provider.unavailable' ||
      'TimeoutException' => UiProviderHealthStatus.unreachable,
      _ =>
        viaProxy
            ? UiProviderHealthStatus.viaProxy
            : UiProviderHealthStatus.healthy,
    };
    return UiProviderDiagnostics(
      status: status,
      latencyMs: ms,
      viaProxy: viaProxy,
      cacheHits: hits,
    );
  }

  Map<String, UiProviderDiagnostics> snapshot() {
    final ids = <String>{
      ..._lastOutcome.keys,
      ..._cacheHits.keys,
      ...latency.snapshotMs.keys,
      ...providerHosts.keys,
    };
    return <String, UiProviderDiagnostics>{
      for (final id in ids) id: ?diagnosticsFor(id),
    };
  }

  Map<String, String> summaryRows() {
    final map = snapshot();
    return <String, String>{
      for (final entry in map.entries)
        entry.key: [
          entry.value.status.name,
          entry.value.viaProxy ? 'proxy' : 'direct',
          if (entry.value.latencyMs != null) '${entry.value.latencyMs}ms',
          'cache=${entry.value.cacheHits}',
        ].join(' · '),
    };
  }

  String exportSummary() {
    final rows = summaryRows();
    return rows.entries.map((e) => '${e.key}: ${e.value}').join('\n');
  }
}

/// Optional incremental resolver signature supporting early partial stream
/// delivery and cooperative cancellation via [RequestCancelToken].
typedef IncrementalResolver = Future<List<SourceSpec>> Function(
  MediaItem item, {
  void Function(List<SourceSpec> partial)? onPartial,
  RequestCancelToken? cancel,
});

/// One row of the play-flow provider list: a stable id/display name plus
/// either a real resolver or a permanent failure message. A null [provider]
/// renders as a `failed` row that never becomes selectable-and-loading —
/// e.g. MovieJavan while ch02-p04 stays blocked (ESCALATIONS.md): the row
/// still appears, first, with "MovieJavan login is not set up yet.".
class PlayProviderEntry {
  const PlayProviderEntry({
    required this.id,
    required this.name,
    this.subtitle,
    this.provider,
    this.unavailableMessage,
    this.progress,
    this.cancel,
    this.checkLinks,
    this.arrivals,
    this.partialBatches,
    this.resolveIncremental,
    this.reachable,
    this.signedIn,
  }) : assert(
         provider != null || unavailableMessage != null,
         'a provider-less entry needs a message to show',
       );

  final String id;
  final String name;
  final String? subtitle;
  final SourceProvider? provider;
  final String? unavailableMessage;

  /// 0..1 while this provider resolves (Playtorrio Direct's sites answered).
  final ValueListenable<double>? progress;

  /// Stops this provider's running resolve (leaving a movie page).
  final VoidCallback? cancel;

  /// How many of this provider's links are checked at once (null: not checked).
  final int? checkLinks;

  /// Links as each site reports them while the list is still resolving.
  final Stream<SourceSpec>? arrivals;

  /// Incremental stream batches emitted before full provider resolve finishes.
  final Stream<List<SourceSpec>>? partialBatches;

  /// Optional direct incremental resolver accepting [onPartial] and [cancel].
  final IncrementalResolver? resolveIncremental;

  /// False when the route checks found this provider's hosts blocked (null:
  /// unknown, shown as reachable).
  final bool Function()? reachable;

  /// Fast local session check (must not hit the network). Returns `false` when
  /// the provider definitely needs login before clicking, `true` when a saved
  /// session exists, or `null` when login does not apply or is unknown.
  final bool Function()? signedIn;

  bool get isReachable => reachable?.call() ?? true;

  bool? get isSignedIn => signedIn?.call();
}

/// App-owned play-flow screen: provider list -> stream list -> a chosen
/// [SourceSpec]. Resolves on every provider tap (links expire) and never
/// caches a stream list across taps.
class PlayFlowRoute extends StatefulWidget {
  const PlayFlowRoute({
    required this.media,
    required this.providers,
    required this.onStreamSelected,
    required this.onBack,
    required this.onPlayLink,
    required this.onLinkAccepted,
    required this.pickTorrent,
    this.initialProviderId,
    this.autoSelectFirstReady = false,
    this.resolveTimeout = const Duration(seconds: 12),
    this.latencyTracker,
    this.healthRegistry,
    this.logger,
    this.prefetch,
    this.routes,
    this.forgetSaved,
    this.savedHealth,
    this.saveHealth,
    this.checkLink = checkStreamLink,
    this.onLogin,
    this.onProviderLogin,
    super.key,
  });

  final MediaItem media;
  final List<PlayProviderEntry> providers;

  /// Previously used provider id to restore immediately on open when enabled
  /// and not signed out.
  final String? initialProviderId;

  /// When true and [initialProviderId] is absent (or requires login),
  /// automatically selects the first ready/usable provider instead of stalling
  /// on signed-out providers.
  final bool autoSelectFirstReady;

  /// Maximum time to wait for a single provider's resolve before failing over
  /// or surfacing an error (`12 s` default, cancelling in-flight HTTP sockets).
  final Duration resolveTimeout;

  /// Optional rolling EWMA latency tracker used to rank faster providers first.
  final ProviderLatencyTracker? latencyTracker;

  /// Optional live health registry updated as resolves complete.
  final ProviderHealthRegistry? healthRegistry;

  /// Called with the chosen stream and the provider row it came from.
  final void Function(SourceSpec spec, PlayProviderEntry entry)
  onStreamSelected;
  final VoidCallback onBack;

  /// "Insert link…": checks the link; returns an error message, or null when
  /// it is playable.
  final PlayLinkHandler onPlayLink;

  /// Called after the Insert-link dialog closed on a playable link.
  final VoidCallback onLinkAccepted;
  final Future<String?> Function()? pickTorrent;
  final AppLogger? logger;

  /// Route results; the provider marks follow it while the sheet is open.
  final Listenable? routes;

  /// Stream lists already loading for [media] (opened from its movie page).
  final SourcePrefetch? prefetch;

  /// Drops a provider's saved stream list for a title (Refresh / Retry).
  final Future<void> Function(String providerId, MediaItem item)? forgetSaved;

  /// The link-check marks saved with a stream list, and saving them again.
  final Future<Map<String, String>> Function(String providerId, MediaItem item)?
  savedHealth;
  final Future<void> Function(
    String providerId,
    MediaItem item,
    Map<String, String> health,
  )?
  saveHealth;

  /// Checks one link (tests replace it).
  final Future<bool> Function(SourceSpec spec) checkLink;

  /// Opens Settings → Providers for a signed-out provider; null hides Login.
  final Future<void> Function()? onLogin;

  /// Opens Settings → Providers focused directly on [providerId].
  final Future<void> Function(String providerId)? onProviderLogin;

  @override
  State<PlayFlowRoute> createState() => _PlayFlowRouteState();
}

class _PlayFlowRouteState extends State<PlayFlowRoute> {
  String? _selectedId;
  UiStreamList _streams = const UiStreamListNone();
  final Map<String, UiProviderState> _states = <String, UiProviderState>{};
  final Map<String, String?> _messages = <String, String?>{};
  final Map<String, bool> _hasStreams = <String, bool>{};
  final Map<String, RequestCancelToken> _cancelTokens =
      <String, RequestCancelToken>{};
  // Providers that failed because the user is not signed in.
  final Set<String> _signedOut = <String>{};
  // Locked display order established once on open so provider rows never
  // jump or reorder when clicked, switched, or when results arrive.
  late List<String> _lockedProviderIds;
  // Active timeout timers, cancelled on completion/switch/dispose so tests
  // and route exits never leak pending timers.
  final Set<Timer> _timers = <Timer>{};
  Timer? _activeSelectTimer;
  // Auto-selection tracking: cleared as soon as the user manually picks a
  // provider or taps "Other sources".
  bool _autoSelected = false;
  bool _autoSelectPending = false;
  bool _rememberedSelection = false;
  final Set<String> _autoTried = <String>{};
  int _requestId = 0;

  PlayProviderEntry? _entryById(String id) {
    for (final entry in widget.providers) {
      if (entry.id == id) return entry;
    }
    return null;
  }

  int _compareByLatencyAndIndex(
    (int, PlayProviderEntry) a,
    (int, PlayProviderEntry) b,
  ) {
    final latA = widget.latencyTracker?.latencyMs(a.$2.id);
    final latB = widget.latencyTracker?.latencyMs(b.$2.id);
    if (latA != null && latB != null) {
      final byLatency = latA.compareTo(latB);
      if (byLatency != 0) return byLatency;
    } else if (latA != null) {
      return -1;
    } else if (latB != null) {
      return 1;
    }
    return a.$1.compareTo(b.$1);
  }

  /// Computes the initial visual provider order once when the screen opens:
  /// usable providers ranked by already-known rolling latency, then known
  /// unreachable, known signed-out, and disabled providers, preserving
  /// original relative order on ties.
  List<String> _computeInitialProviderOrder() {
    int tier(PlayProviderEntry entry) {
      if (entry.provider == null) return 4;
      if (entry.isSignedIn == false) return 3;
      if (!entry.isReachable) return 2;
      return 1;
    }

    final indexed = widget.providers.indexed.toList()
      ..sort((a, b) {
        final byTier = tier(a.$2).compareTo(tier(b.$2));
        if (byTier != 0) return byTier;
        return _compareByLatencyAndIndex(a, b);
      });
    return <String>[for (final entry in indexed) entry.$2.id];
  }

  /// Returns providers in their locked display order so clicking, switching,
  /// or receiving resolve/prefetch/route results never reorders visible rows.
  List<PlayProviderEntry> _lockedProviders() {
    final byId = <String, PlayProviderEntry>{
      for (final entry in widget.providers) entry.id: entry,
    };
    final ordered = <PlayProviderEntry>[];
    for (final id in _lockedProviderIds) {
      final entry = byId.remove(id);
      if (entry != null) ordered.add(entry);
    }
    ordered.addAll(byId.values);
    return ordered;
  }

  /// Dynamic ranking used solely for auto-selection/failover candidates
  /// (never for visual row order): ready providers with streams first, then
  /// idle/loading by rolling latency, then empty/unreachable/failed,
  /// signed-out, and disabled providers.
  List<PlayProviderEntry> _orderedProviders() {
    int tier(PlayProviderEntry entry) {
      if (entry.provider == null) return 4;
      if (_signedOut.contains(entry.id)) return 3;
      final state = _states[entry.id] ?? UiProviderState.idle;
      if (state == UiProviderState.ready) {
        return (_hasStreams[entry.id] ?? true) ? 0 : 2;
      }
      if (state == UiProviderState.failed || !entry.isReachable) return 2;
      return 1;
    }

    final indexed = widget.providers.indexed.toList()
      ..sort((a, b) {
        final byTier = tier(a.$2).compareTo(tier(b.$2));
        if (byTier != 0) return byTier;
        return _compareByLatencyAndIndex(a, b);
      });
    return <PlayProviderEntry>[for (final entry in indexed) entry.$2];
  }

  PlayProviderEntry? _nextAutoCandidate() {
    for (final entry in _orderedProviders()) {
      if (entry.provider == null) continue;
      if (_signedOut.contains(entry.id)) continue;
      if (_autoTried.contains(entry.id)) continue;
      if (_states[entry.id] == UiProviderState.failed) continue;
      return entry;
    }
    return null;
  }

  Future<List<SourceSpec>> _withTimeout(
    Future<List<SourceSpec>> future, {
    VoidCallback? onTimeout,
    RequestCancelToken? cancelToken,
    bool trackAsActive = false,
  }) {
    final completer = Completer<List<SourceSpec>>();
    late final Timer timer;
    timer = Timer(widget.resolveTimeout, () {
      _timers.remove(timer);
      if (_activeSelectTimer == timer) _activeSelectTimer = null;
      if (!completer.isCompleted) {
        cancelToken?.cancel();
        onTimeout?.call();
        completer.completeError(
          TimeoutException(
            'Provider resolve timed out',
            widget.resolveTimeout,
          ),
        );
      }
    });
    _timers.add(timer);
    if (trackAsActive) {
      _cancelActiveSelectTimer();
      _activeSelectTimer = timer;
    }
    future.then(
      (value) {
        timer.cancel();
        _timers.remove(timer);
        if (_activeSelectTimer == timer) _activeSelectTimer = null;
        if (!completer.isCompleted) completer.complete(value);
      },
      onError: (Object error, StackTrace stack) {
        timer.cancel();
        _timers.remove(timer);
        if (_activeSelectTimer == timer) _activeSelectTimer = null;
        if (!completer.isCompleted) completer.completeError(error, stack);
      },
    );
    return completer.future;
  }

  void _cancelActiveSelectTimer() {
    final timer = _activeSelectTimer;
    if (timer != null) {
      timer.cancel();
      _timers.remove(timer);
      _activeSelectTimer = null;
    }
  }

  @override
  void initState() {
    super.initState();
    _lockedProviderIds = _computeInitialProviderOrder();
    widget.logger?.scoped('sources').info(
      'resolve_start ${widget.media.id} providers=${widget.providers.length}',
      data: <String, Object?>{
        'event': 'resolve_start',
        'mediaId': widget.media.id,
        'providerCount': widget.providers.length,
        'startedAt': DateTime.now().toUtc().toIso8601String(),
      },
    );
    for (final entry in widget.providers) {
      if (entry.provider == null) {
        _states[entry.id] = UiProviderState.failed;
        _messages[entry.id] = entry.unavailableMessage;
      } else {
        _states[entry.id] = UiProviderState.idle;
        if (entry.isSignedIn == false) {
          _signedOut.add(entry.id);
        }
      }
    }
    final prefetched = widget.prefetch?.media.id == widget.media.id
        ? widget.prefetch!.results
        : const <String, Future<List<SourceSpec>>>{};
    for (final MapEntry(key: id, value: rawResult) in prefetched.entries) {
      final entry = _entryById(id);
      final token = RequestCancelToken();
      _cancelTokens[id] = token;
      final result = _withTimeout(
        rawResult,
        onTimeout: entry?.cancel,
        cancelToken: token,
      );
      _prefetched[id] = result;
      _states[id] = UiProviderState.loading;
      result.then<void>(
        (streams) => _onPrefetchSucceeded(id, streams),
        onError: (Object error) => _onPrefetchFailed(id, error),
      );
    }

    final remembered = widget.initialProviderId == null
        ? null
        : _entryById(widget.initialProviderId!);
    if (remembered != null &&
        remembered.provider != null &&
        !_signedOut.contains(remembered.id)) {
      _startInitialAutoSelect(remembered.id, remembered: true);
    } else if (widget.autoSelectFirstReady) {
      if (_prefetched.isNotEmpty) {
        _autoSelectPending = true;
      } else {
        final first = _nextAutoCandidate();
        if (first != null) {
          _startInitialAutoSelect(first.id, remembered: false);
        }
      }
    }
  }

  void _startInitialAutoSelect(String id, {required bool remembered}) {
    _selectedId = id;
    _autoSelected = true;
    _rememberedSelection = remembered;
    _autoSelectPending = false;
    _autoTried.add(id);
    _states[id] = UiProviderState.loading;
    _streams = const UiStreamListLoading();
    final requestId = ++_requestId;
    unawaited(_resolveSelected(id, fresh: false, requestId: requestId));
  }

  void _onPrefetchSucceeded(String id, List<SourceSpec> streams) {
    if (!mounted || _selectedId == id) return;
    setState(() {
      _states[id] = UiProviderState.ready;
      _hasStreams[id] = streams.isNotEmpty;
    });
    if (_autoSelectPending) {
      if (streams.isNotEmpty) {
        _autoSelectPending = false;
        unawaited(_select(id, userInitiated: false));
      } else {
        _maybeFinishPendingPrefetch();
      }
    }
  }

  void _onPrefetchFailed(String id, Object error) {
    if (!mounted || _selectedId == id) return;
    setState(() {
      _states[id] = UiProviderState.failed;
      if (_isAuth(error)) _signedOut.add(id);
      _messages[id] = error is ProviderFailure
          ? error.message
          : AppStrings.of(context).play_providerUnavailable;
    });
    if (_autoSelectPending) {
      _maybeFinishPendingPrefetch();
    }
  }

  void _maybeFinishPendingPrefetch() {
    if (!_autoSelectPending || !mounted) return;
    final anyLoading = _prefetched.keys.any(
      (id) => _states[id] == UiProviderState.loading,
    );
    if (anyLoading) return;
    _autoSelectPending = false;
    final untried = _nextAutoCandidate();
    if (untried != null) {
      unawaited(_select(untried.id, userInitiated: false));
      return;
    }
    final ordered = _orderedProviders();
    if (ordered.isEmpty) return;
    final fallback = ordered.first;
    if (_states[fallback.id] == UiProviderState.failed) {
      setState(() {
        _selectedId = fallback.id;
        _autoSelected = true;
        _streams = UiStreamListFailed(
          _messages[fallback.id] ??
              AppStrings.of(context).play_providerUnavailable,
          needsLogin: _signedOut.contains(fallback.id),
        );
      });
    } else {
      unawaited(_select(fallback.id, userInitiated: false));
    }
  }

  /// Link checkers per checked provider row, kept while the screen is open.
  final Map<String, StreamHealthChecker> _checkers = {};
  StreamSubscription<SourceSpec>? _arrivalsSub;
  StreamSubscription<List<SourceSpec>>? _partialSub;

  /// Deduplicates and appends [incoming] streams after [existing] so active
  /// keyboard/TV focus on already-rendered rows never jumps.
  static List<SourceSpec> _mergeIncremental(
    List<SourceSpec> existing,
    List<SourceSpec> incoming,
  ) {
    final seen = <String>{
      for (final s in existing) '${s.kind.name}|${s.uri}',
    };
    final merged = List<SourceSpec>.of(existing);
    for (final s in incoming) {
      if (seen.add('${s.kind.name}|${s.uri}')) {
        merged.add(s);
      }
    }
    return merged;
  }

  StreamHealthChecker? _checkerFor(PlayProviderEntry entry, {bool fresh = false}) {
    final limit = entry.checkLinks;
    if (limit == null) return null;
    if (fresh) _checkers.remove(entry.id)?.dispose();
    return _checkers.putIfAbsent(entry.id, () {
      late final StreamHealthChecker checker;
      checker = StreamHealthChecker(
        concurrency: limit,
        check: widget.checkLink,
        onIdle: () => unawaited(
          widget.saveHealth
                  ?.call(entry.provider!.id, widget.media, {
                    for (final e in checker.health.entries)
                      if (e.value != StreamHealth.checking) e.key: e.value.name,
                  })
                  .catchError(
                    (Object error, StackTrace stack) => widget.logger?.warn(
                      'stream marks not saved',
                      error: error,
                      stack: stack,
                    ),
                  ) ??
              Future<void>.value(),
        ),
      )..addListener(() {
          if (mounted) setState(() {});
        });
      return checker;
    });
  }

  @override
  void didUpdateWidget(PlayFlowRoute oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.providers != widget.providers) {
      final currentIds = <String>{
        for (final entry in widget.providers) entry.id,
      };
      _lockedProviderIds = <String>[
        for (final id in _lockedProviderIds)
          if (currentIds.contains(id)) id,
        for (final entry in widget.providers)
          if (!_lockedProviderIds.contains(entry.id)) entry.id,
      ];
    }
  }

  @override
  void dispose() {
    _cancelActiveSelectTimer();
    for (final token in _cancelTokens.values) {
      token.cancel();
    }
    _cancelTokens.clear();
    for (final timer in _timers) {
      timer.cancel();
    }
    _timers.clear();
    unawaited(_arrivalsSub?.cancel());
    unawaited(_partialSub?.cancel());
    for (final checker in _checkers.values) {
      checker.dispose();
    }
    super.dispose();
  }

  /// Prefetched results, used once each: a Retry resolves afresh.
  final Map<String, Future<List<SourceSpec>>> _prefetched =
      <String, Future<List<SourceSpec>>>{};

  Future<void> _select(
    String id, {
    bool fresh = false,
    bool userInitiated = true,
  }) async {
    if (userInitiated) {
      _autoSelected = false;
      _autoSelectPending = false;
      _rememberedSelection = false;
    } else {
      _autoSelected = true;
      _autoSelectPending = false;
      _autoTried.add(id);
    }
    final entry = widget.providers.firstWhere((e) => e.id == id);
    if (entry.provider == null) {
      setState(() {
        _selectedId = id;
        _streams = UiStreamListFailed(entry.unavailableMessage!);
      });
      return;
    }
    final requestId = ++_requestId;
    setState(() {
      _selectedId = id;
      _states[id] = UiProviderState.loading;
      _streams = const UiStreamListLoading();
    });
    await _resolveSelected(id, fresh: fresh, requestId: requestId);
  }

  Future<void> _resolveSelected(
    String id, {
    required bool fresh,
    required int requestId,
  }) async {
    final entry = widget.providers.firstWhere((e) => e.id == id);
    final clock = Stopwatch()..start();
    final cancelToken = RequestCancelToken();
    _cancelTokens[id]?.cancel();
    _cancelTokens[id] = cancelToken;
    var incremental = <SourceSpec>[];

    void handlePartial(List<SourceSpec> batch, StreamHealthChecker? checker) {
      if (!mounted || requestId != _requestId || batch.isEmpty) return;
      final next = _mergeIncremental(incremental, batch);
      if (next.length == incremental.length) return;
      incremental = next;
      checker?.add(batch);
      setState(() {
        _hasStreams[id] = true;
        _streams = UiStreamListReady(
          List<SourceSpec>.unmodifiable(incremental),
          loadingMore: true,
        );
      });
    }

    try {
      final prefetched = _prefetched.remove(id);
      if (fresh) {
        await widget.forgetSaved?.call(entry.provider!.id, widget.media);
      }
      final checker = _checkerFor(entry, fresh: fresh);
      await _arrivalsSub?.cancel();
      await _partialSub?.cancel();
      _arrivalsSub = entry.arrivals?.listen((spec) {
        checker?.add([spec]);
        handlePartial([spec], checker);
      });
      _partialSub = entry.partialBatches?.listen(
        (batch) => handlePartial(batch, checker),
      );
      if (checker != null && !fresh) {
        final saved = await widget.savedHealth?.call(
          entry.provider!.id,
          widget.media,
        );
        checker.seed({
          for (final e in (saved ?? const <String, String>{}).entries)
            e.key: ?StreamHealth.values.asNameMap()[e.value],
        });
      }
      final Future<List<SourceSpec>> resolveFuture;
      if (fresh || prefetched == null) {
        final Future<List<SourceSpec>> rawFuture =
            entry.resolveIncremental != null
            ? entry.resolveIncremental!(
                widget.media,
                onPartial: (batch) => handlePartial(batch, checker),
                cancel: cancelToken,
              )
            : entry.provider!.resolve(widget.media);
        resolveFuture = _withTimeout(
          rawFuture,
          onTimeout: entry.cancel,
          cancelToken: cancelToken,
          trackAsActive: true,
        );
      } else {
        resolveFuture = prefetched;
      }
      final streams = await resolveFuture;
      if (!mounted || requestId != _requestId) return;
      await _arrivalsSub?.cancel();
      _arrivalsSub = null;
      await _partialSub?.cancel();
      _partialSub = null;
      final finalStreams = incremental.isEmpty
          ? streams
          : _mergeIncremental(incremental, streams);
      widget.latencyTracker?.record(
        id,
        clock.elapsed,
        fromCache: clock.elapsedMilliseconds == 0,
      );
      checker?.add(finalStreams);
      if (finalStreams.isEmpty &&
          _autoSelected &&
          !_rememberedSelection &&
          widget.autoSelectFirstReady) {
        _states[id] = UiProviderState.ready;
        _hasStreams[id] = false;
        _messages[id] = null;
        _signedOut.remove(id);
        final next = _nextAutoCandidate();
        if (next != null) {
          await _select(next.id, userInitiated: false);
          return;
        }
      }
      setState(() {
        _states[id] = UiProviderState.ready;
        _hasStreams[id] = finalStreams.isNotEmpty;
        _messages[id] = null;
        _signedOut.remove(id);
        _streams = UiStreamListReady(finalStreams);
      });
    } on ProviderFailure catch (error) {
      await _arrivalsSub?.cancel();
      _arrivalsSub = null;
      await _partialSub?.cancel();
      _partialSub = null;
      widget.logger?.warn(
        'play-flow resolve ${entry.id} ${widget.media.id}: ${error.code}',
      );
      if (!mounted || requestId != _requestId) return;
      final authFailure = _isAuth(error);
      _states[id] = UiProviderState.failed;
      _hasStreams[id] = false;
      if (authFailure) _signedOut.add(id);
      _messages[id] = error.message;
      if (_autoSelected &&
          (authFailure ||
              (!_rememberedSelection && widget.autoSelectFirstReady))) {
        final next = _nextAutoCandidate();
        if (next != null) {
          _rememberedSelection = false;
          await _select(next.id, userInitiated: false);
          return;
        }
      }
      setState(() {
        _streams = UiStreamListFailed(error.message, needsLogin: authFailure);
      });
    } catch (error, stack) {
      await _arrivalsSub?.cancel();
      _arrivalsSub = null;
      await _partialSub?.cancel();
      _partialSub = null;
      widget.logger?.warn(
        'play-flow resolve ${entry.id} ${widget.media.id} failed',
        error: error,
        stack: stack,
      );
      if (!mounted || requestId != _requestId) return;
      final message = AppStrings.of(context).play_providerUnavailable;
      _states[id] = UiProviderState.failed;
      _hasStreams[id] = false;
      _messages[id] = message;
      if (_autoSelected &&
          !_rememberedSelection &&
          widget.autoSelectFirstReady) {
        final next = _nextAutoCandidate();
        if (next != null) {
          await _select(next.id, userInitiated: false);
          return;
        }
      }
      setState(() {
        _streams = UiStreamListFailed(message);
      });
    }
  }

  void _refreshSignedOutFlags() {
    setState(() {
      for (final entry in widget.providers) {
        final signedIn = entry.isSignedIn;
        if (signedIn == true) {
          _signedOut.remove(entry.id);
        } else if (signedIn == false) {
          _signedOut.add(entry.id);
        }
      }
    });
  }

  static bool _isAuth(Object error) =>
      error is ProviderFailure && error.code == 'provider.auth_required';

  Future<void> _insertLink() async {
    final accepted = await showPlayLinkDialog(
      context,
      onPlay: widget.onPlayLink,
      pickTorrent: widget.pickTorrent,
    );
    if (accepted == true) widget.onLinkAccepted();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge(<Listenable?>[
      for (final entry in widget.providers) entry.progress,
      widget.routes,
    ]),
    builder: (context, _) => _screen(),
  );

  double? _progressOf(PlayProviderEntry entry) =>
      _states[entry.id] == UiProviderState.loading
      ? entry.progress?.value
      : null;

  Widget _screen() {
    final ordered = _lockedProviders();
    return PlaySourceScreen(
      title: widget.media.title,
      subtitle: widget.media.subtitle,
      providers: <UiProviderOption>[
        for (final entry in ordered)
          UiProviderOption(
            id: entry.id,
            name: entry.name,
            subtitle: entry.subtitle,
            state: _states[entry.id] ?? UiProviderState.idle,
            message: _messages[entry.id],
            progress: _progressOf(entry),
            unreachable: !entry.isReachable,
            needsLogin:
                _signedOut.contains(entry.id) &&
                (providerBuyUrls.containsKey(entry.id) ||
                    loginCapableProviders.contains(entry.id)),
          ),
      ],
      selectedProviderId: _selectedId,
      streams: switch (_streams) {
        UiStreamListNone() when _autoSelectPending =>
          const UiStreamListLoading(),
        UiStreamListLoading() when _selectedId != null => UiStreamListLoading(
          progress: _progressOf(
            widget.providers.firstWhere((e) => e.id == _selectedId),
          ),
        ),
        UiStreamListReady(:final streams, :final loadingMore)
            when _checkers[_selectedId] != null =>
          UiStreamListReady(
            streams,
            health: Map.of(_checkers[_selectedId]!.health),
            loadingMore: loadingMore,
          ),
        final streams => streams,
      },
      onLogin: widget.onLogin == null && widget.onProviderLogin == null
          ? null
          : () async {
              final id = _selectedId;
              if (widget.onProviderLogin != null && id != null) {
                await widget.onProviderLogin!(id);
              } else if (widget.onLogin != null) {
                await widget.onLogin!();
              }
              if (!mounted) return;
              _refreshSignedOutFlags();
              if (_selectedId != null) {
                unawaited(_select(_selectedId!, fresh: true));
              }
            },
      onProviderLogin:
          widget.onProviderLogin == null && widget.onLogin == null
          ? null
          : (providerId) async {
              if (widget.onProviderLogin != null) {
                await widget.onProviderLogin!(providerId);
              } else if (widget.onLogin != null) {
                await widget.onLogin!();
              }
              if (!mounted) return;
              _refreshSignedOutFlags();
              final entry = _entryById(providerId);
              if (entry != null && entry.isSignedIn != false) {
                unawaited(_select(providerId, fresh: true));
              }
            },
      onProviderSelected: _select,
      onOtherSources: () => setState(() {
        _requestId++;
        _cancelActiveSelectTimer();
        _autoSelected = false;
        _autoSelectPending = false;
        _rememberedSelection = false;
        if (_streams is UiStreamListLoading && _selectedId != null) {
          _states[_selectedId!] = UiProviderState.idle;
        }
        unawaited(_arrivalsSub?.cancel());
        _arrivalsSub = null;
        unawaited(_partialSub?.cancel());
        _partialSub = null;
        if (_selectedId != null) {
          _cancelTokens.remove(_selectedId!)?.cancel();
        }
        _selectedId = null;
        _streams = const UiStreamListNone();
      }),
      onStreamSelected: (spec) => widget.onStreamSelected(
        spec,
        widget.providers.firstWhere((e) => e.id == _selectedId),
      ),
      onBack: widget.onBack,
      onInsertLink: _insertLink,
      onRetry: _selectedId == null
          ? null
          : () => _select(_selectedId!, fresh: true),
      onRefresh: _selectedId == null
          ? null
          : () => _select(_selectedId!, fresh: true),
      backdropArtwork: widget.media.artwork?.toString(),
    );
  }
}
