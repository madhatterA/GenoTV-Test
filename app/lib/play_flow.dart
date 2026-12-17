import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:ui/ui.dart';

import 'provider_accounts.dart' show providerBuyUrls;
import 'source_prefetch.dart';
import 'stream_health.dart';

/// One row of the play-flow provider list: a stable id/display name plus
/// either a real resolver or a permanent failure message. A null [provider]
/// renders as a `failed` row that never becomes selectable-and-loading —
/// e.g. MovieJavan while ch02-p04 stays blocked (ESCALATIONS.md): the row
/// still appears, first, with "MovieJavan login is not set up yet.".
class PlayProviderEntry {
  const PlayProviderEntry({
    required this.id,
    required this.name,
    this.provider,
    this.unavailableMessage,
    this.progress,
    this.cancel,
    this.checkLinks,
    this.arrivals,
    this.reachable,
  }) : assert(
         provider != null || unavailableMessage != null,
         'a provider-less entry needs a message to show',
       );

  final String id;
  final String name;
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

  /// False when the route checks found this provider's hosts blocked (null:
  /// unknown, shown as reachable).
  final bool Function()? reachable;

  bool get isReachable => reachable?.call() ?? true;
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
    this.resolveTimeout = const Duration(seconds: 15),
    this.logger,
    this.prefetch,
    this.routes,
    this.forgetSaved,
    this.savedHealth,
    this.saveHealth,
    this.checkLink = checkStreamLink,
    this.onLogin,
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
  /// or surfacing an error.
  final Duration resolveTimeout;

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

  @override
  State<PlayFlowRoute> createState() => _PlayFlowRouteState();
}

class _PlayFlowRouteState extends State<PlayFlowRoute> {
  String? _selectedId;
  UiStreamList _streams = const UiStreamListNone();
  final Map<String, UiProviderState> _states = <String, UiProviderState>{};
  final Map<String, String?> _messages = <String, String?>{};
  // Providers that failed because the user is not signed in.
  final Set<String> _signedOut = <String>{};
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

  /// Sorts ready/authenticated/anonymous providers ahead of unreachable/failed,
  /// signed-out (`provider.auth_required`), and disabled providers, preserving
  /// original relative order within each tier.
  List<PlayProviderEntry> _orderedProviders() {
    int rank(PlayProviderEntry entry) {
      if (entry.provider == null) return 4;
      if (_signedOut.contains(entry.id)) return 3;
      final state = _states[entry.id] ?? UiProviderState.idle;
      if (state == UiProviderState.ready) return 0;
      if (state == UiProviderState.failed || !entry.isReachable) return 2;
      return 1;
    }

    final indexed = widget.providers.indexed.toList()
      ..sort((a, b) {
        final byRank = rank(a.$2).compareTo(rank(b.$2));
        return byRank != 0 ? byRank : a.$1.compareTo(b.$1);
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
    bool trackAsActive = false,
  }) {
    final completer = Completer<List<SourceSpec>>();
    late final Timer timer;
    timer = Timer(widget.resolveTimeout, () {
      _timers.remove(timer);
      if (_activeSelectTimer == timer) _activeSelectTimer = null;
      if (!completer.isCompleted) {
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
    for (final entry in widget.providers) {
      if (entry.provider == null) {
        _states[entry.id] = UiProviderState.failed;
        _messages[entry.id] = entry.unavailableMessage;
      } else {
        _states[entry.id] = UiProviderState.idle;
      }
    }
    final prefetched = widget.prefetch?.media.id == widget.media.id
        ? widget.prefetch!.results
        : const <String, Future<List<SourceSpec>>>{};
    for (final MapEntry(key: id, value: rawResult) in prefetched.entries) {
      final entry = _entryById(id);
      final result = _withTimeout(rawResult, onTimeout: entry?.cancel);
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
    setState(() => _states[id] = UiProviderState.ready);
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
  void dispose() {
    _cancelActiveSelectTimer();
    for (final timer in _timers) {
      timer.cancel();
    }
    _timers.clear();
    unawaited(_arrivalsSub?.cancel());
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
    try {
      final prefetched = _prefetched.remove(id);
      if (fresh) {
        await widget.forgetSaved?.call(entry.provider!.id, widget.media);
      }
      final checker = _checkerFor(entry, fresh: fresh);
      await _arrivalsSub?.cancel();
      _arrivalsSub = checker == null
          ? null
          : entry.arrivals?.listen((spec) => checker.add([spec]));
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
      final Future<List<SourceSpec>> resolveFuture =
          fresh || prefetched == null
          ? _withTimeout(
              entry.provider!.resolve(widget.media),
              onTimeout: entry.cancel,
              trackAsActive: true,
            )
          : prefetched;
      final streams = await resolveFuture;
      if (!mounted || requestId != _requestId) return;
      await _arrivalsSub?.cancel();
      _arrivalsSub = null;
      checker?.add(streams);
      if (streams.isEmpty &&
          _autoSelected &&
          !_rememberedSelection &&
          widget.autoSelectFirstReady) {
        _states[id] = UiProviderState.ready;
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
        _messages[id] = null;
        _signedOut.remove(id);
        _streams = UiStreamListReady(streams);
      });
    } on ProviderFailure catch (error) {
      widget.logger?.warn(
        'play-flow resolve ${entry.id} ${widget.media.id}: ${error.code}',
      );
      if (!mounted || requestId != _requestId) return;
      final authFailure = _isAuth(error);
      _states[id] = UiProviderState.failed;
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
      widget.logger?.warn(
        'play-flow resolve ${entry.id} ${widget.media.id} failed',
        error: error,
        stack: stack,
      );
      if (!mounted || requestId != _requestId) return;
      final message = AppStrings.of(context).play_providerUnavailable;
      _states[id] = UiProviderState.failed;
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
    final ordered = _orderedProviders();
    return PlaySourceScreen(
      title: widget.media.title,
      subtitle: widget.media.subtitle,
      providers: <UiProviderOption>[
        for (final entry in ordered)
          UiProviderOption(
            id: entry.id,
            name: entry.name,
            state: _states[entry.id] ?? UiProviderState.idle,
            message: _messages[entry.id],
            progress: _progressOf(entry),
            unreachable: !entry.isReachable,
            needsLogin:
                _signedOut.contains(entry.id) &&
                providerBuyUrls.containsKey(entry.id),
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
        UiStreamListReady(:final streams) when _checkers[_selectedId] != null =>
          UiStreamListReady(
            streams,
            health: Map.of(_checkers[_selectedId]!.health),
          ),
        final streams => streams,
      },
      onLogin: widget.onLogin == null
          ? null
          : () async {
              await widget.onLogin!();
              if (mounted && _selectedId != null) {
                unawaited(_select(_selectedId!, fresh: true));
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
