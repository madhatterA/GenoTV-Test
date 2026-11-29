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
    this.logger,
    this.prefetch,
    this.routes,
    this.forgetSaved,
    this.savedHealth,
    this.saveHealth,
    this.checkLink = checkStreamLink,
    this.initialProviderId,
    this.onLogin,
    super.key,
  });

  final MediaItem media;
  final List<PlayProviderEntry> providers;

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

  /// The provider that last played something: its streams open straight away.
  final String? initialProviderId;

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
  int _requestId = 0;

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
    _prefetched.addAll(prefetched);
    for (final MapEntry(key: id, value: result) in prefetched.entries) {
      _states[id] = UiProviderState.loading;
      result.then<void>(
        (_) {
          if (mounted && _selectedId != id) {
            setState(() => _states[id] = UiProviderState.ready);
          }
        },
        onError: (Object error) {
          if (mounted && _selectedId != id) {
            setState(() {
              _states[id] = UiProviderState.failed;
              if (_isAuth(error)) _signedOut.add(id);
              _messages[id] = error is ProviderFailure
                  ? error.message
                  : AppStrings.of(context).play_providerUnavailable;
            });
          }
        },
      );
    }
    final last = widget.providers
        .where((e) => e.id == widget.initialProviderId && e.provider != null)
        .firstOrNull;
    // The provider that opens first is the first reachable one: when the last
    // used is blocked, the first other provider that is not.
    final remembered = last == null || last.isReachable
        ? last
        : widget.providers
              .where((e) => e.provider != null && e.isReachable)
              .firstOrNull;
    if (remembered != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _selectedId == null) unawaited(_select(remembered.id));
      });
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
    unawaited(_arrivalsSub?.cancel());
    for (final checker in _checkers.values) {
      checker.dispose();
    }
    super.dispose();
  }

  /// Prefetched results, used once each: a Retry resolves afresh.
  final Map<String, Future<List<SourceSpec>>> _prefetched =
      <String, Future<List<SourceSpec>>>{};

  Future<void> _select(String id, {bool fresh = false}) async {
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
        final saved = await widget.savedHealth?.call(entry.provider!.id, widget.media);
        checker.seed({
          for (final e in (saved ?? const <String, String>{}).entries)
            e.key: ?StreamHealth.values.asNameMap()[e.value],
        });
      }
      final streams = await (fresh || prefetched == null
          ? entry.provider!.resolve(widget.media)
          : prefetched);
      if (!mounted || requestId != _requestId) return;
      await _arrivalsSub?.cancel();
      _arrivalsSub = null;
      checker?.add(streams);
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
      setState(() {
        _states[id] = UiProviderState.failed;
        if (_isAuth(error)) _signedOut.add(id);
        _messages[id] = error.message;
        _streams = UiStreamListFailed(
          error.message,
          needsLogin: _isAuth(error),
        );
      });
    } catch (error, stack) {
      widget.logger?.warn(
        'play-flow resolve ${entry.id} ${widget.media.id} failed',
        error: error,
        stack: stack,
      );
      if (!mounted || requestId != _requestId) return;
      final message = AppStrings.of(context).play_providerUnavailable;
      setState(() {
        _states[id] = UiProviderState.failed;
        _messages[id] = message;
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

  Widget _screen() => PlaySourceScreen(
    title: widget.media.title,
    subtitle: widget.media.subtitle,
    providers: <UiProviderOption>[
      for (final entry in widget.providers)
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
