import '../l10n_gen/app_strings.dart';

import 'dart:async';
import 'dart:math' as math;

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:skeletonizer/skeletonizer.dart';

import '../components/ambient_background.dart';
import '../components/pull_refresh.dart';
import '../components/artwork.dart';
import '../components/hints_scope.dart';
import '../focus/focus_memory.dart';
import '../focus/focusable_action.dart';
import '../navigation/back_dispatcher.dart';
import '../navigation/page_entry_focus.dart';
import '../platform/adaptive_behavior.dart';
import '../platform/form_factor.dart';
import '../navigation/app_shell.dart';
import '../theme/rivulet_tokens.dart';
import '../states/empty_view.dart';
import '../states/error_view.dart';
import 'hero_backdrop.dart';
import 'home_view_model.dart';
import 'lookahead_precacher.dart';
import 'media_row.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    required this.viewModel,
    this.progress = const <String, PlaybackProgress>{},
    this.onRowBuild,
    this.onItemTap,
    this.onItemFocused,
    this.onItemHovered,
    this.onSeeAll,
    this.onRetry,
    this.onRemove,
    this.onUndoRemove,
    this.logger,
    super.key,
  });

  final HomeViewModel viewModel;
  final Map<String, PlaybackProgress> progress;
  final ValueChanged<String>? onRowBuild;
  final ValueChanged<MediaItem>? onItemTap;

  /// Fired when a shelf card receives focus (drives `S46` focus-dwell prefetch).
  final ValueChanged<MediaItem>? onItemFocused;

  /// Fired when a pointer hovers a shelf card (drives predictive metadata prefetch).
  final ValueChanged<MediaItem>? onItemHovered;
  final ValueChanged<HomeRow>? onSeeAll;
  final VoidCallback? onRetry;

  /// Continue Watching removal and its Undo (see [MediaRow.onRemove]).
  final Future<bool> Function(MediaItem item)? onRemove;
  final Future<bool> Function(MediaItem item)? onUndoRemove;
  final AppLogger? logger;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

/// Index of the first/second "deferred" shelf within `viewModel.rows` — the
/// fakeable 2s/3s staged-reveal gate from the Phase file's step 7. Matches
/// Rivulet's staging of secondary shelves behind the always-ready hero +
/// primary rows.

/// On TV only the first hero pictures are loaded ahead (memory is tight).
const int _tvHeroPreloadCount = 3;

class _HomeScreenState extends State<HomeScreen> {
  final FocusMemory _memory = FocusMemory();
  final ScrollController _scroll = ScrollController();
  final LookaheadPrecacher _heroPrecacher = LookaheadPrecacher();

  /// Row titles already drawn; a row that shows up later (its data arrived)
  /// fades in instead of popping.
  final Set<String> _shownTitles = <String>{};

  BackDispatcher? _backDispatcher;
  VoidCallback? _unregisterBack;
  late HomeLoadState _lastLoadState = widget.viewModel.loadState;

  // Part B: secondary-action gate + hero collapse/Back-staging focus plumbing.
  //
  // `_heroFocusScope` wraps the hero button row; its `hasFocus` is true
  // whenever Play/Watchlist/Info/Next holds focus (`FocusScopeNode.hasFocus`
  // is true for the scope itself or any descendant — see Flutter's
  // `focus_manager.dart` docs on `FocusScopeNode`). `_firstRowFocusScope`
  // wraps the first shelf row only, matching
  // `PlexHomeViewController.swift:5453-5460`'s "the first row under the hero
  // collapses the hero ... deeper rows [do something else]" — only the first
  // row triggers hero collapse.
  final FocusScopeNode _heroFocusScope = FocusScopeNode(debugLabel: 'hero');
  final FocusScopeNode _firstRowFocusScope = FocusScopeNode(
    debugLabel: 'first-shelf-row',
  );
  final FocusNode _heroPlayFocusNode = FocusNode(debugLabel: 'hero-play');
  final FocusNode _heroDetailsFocusNode = FocusNode(debugLabel: 'hero-details');
  PageEntry? _entry;

  /// True once the first content frame has been built: only rows that mount
  /// before it play the first-load entry animation (DESIGN_SPEC §5.2).
  bool _entered = false;

  /// The hero action focus should land on when focus returns to the hero
  /// (Back from the first row, or the scope regaining focus generally) —
  /// `HeroButtonRowView.swift:143-151`'s `preferredFocusEnvironments`
  /// defaults to Play, but once a different hero button has been focused
  /// this remembers it instead, same idea as `FocusMemory` for shelves.
  FocusNode? _lastHeroFocusNode;

  /// True once focus has entered the hero at least once while it currently
  /// still lives somewhere in the hero. Gates the secondary hero buttons:
  /// `HeroButtonRowView.swift:124,153-157` — "while focus lives outside the
  /// hero, the secondary buttons are removed from focus candidacy and Play
  /// is the only possible landing. The hero overlay re-enables them once
  /// focus is inside." Play itself is never gated (`heroPlayFocusNode`
  /// always has `canRequestFocus: true`).
  bool _heroFocusEntered = false;

  /// True while focus lives in the first shelf row — drives the hero
  /// collapse (`PlexHomeViewController.swift:5453` comment: "the first row
  /// under the hero collapses the hero to a FIXED, hero-derived band").
  bool _firstRowFocused = false;

  /// True once the hero has held focus at least once in this session. Guards
  /// the collapse below against the pre-existing "Continue watching"
  /// autofocus-on-mount workaround (`MediaRow`'s
  /// `autofocus: index == 0 && title == 'Continue watching'`, Part A):
  /// that autofocus lands directly in the first shelf row without the hero
  /// ever holding focus, and it must not be read as "focus entered the
  /// first shelf" — the hero starts expanded, exactly as before Part B.
  /// Collapse only applies once a real hero-to-shelf transition has
  /// happened.
  bool _heroEverFocused = false;

  /// One-time gesture hint: TV teaches the menu key, phone the long-press.
  void _showFirstVisitHint() {
    final strings = AppStrings.of(context);
    switch (AdaptiveBehavior.formFactorOf(context)) {
      case FormFactor.tv:
        showHintOnce(context, 'tvHomeMenu', strings.hint_tvMenu);
      case FormFactor.phone:
        showHintOnce(context, 'phoneHold', strings.hint_phoneHold);
      case FormFactor.desktop:
        break;
    }
  }

  @override
  void initState() {
    super.initState();
    widget.viewModel.addListener(_onViewModelChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _precacheHero();
      if (mounted) _showFirstVisitHint();
    });
    _entry = PageEntryFocus.register(context, _heroPlayFocusNode);
    _heroFocusScope.addListener(_onHeroFocusScopeChanged);
    _firstRowFocusScope.addListener(_onFirstRowFocusScopeChanged);
    for (final node in <FocusNode>[_heroPlayFocusNode, _heroDetailsFocusNode]) {
      node.addListener(() {
        if (node.hasFocus) _lastHeroFocusNode = node;
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final dispatcher = AppShellScope.maybeOf(context);
    if (dispatcher != _backDispatcher) {
      _unregisterBack?.call();
      _backDispatcher = dispatcher;
      _unregisterBack = dispatcher?.register(_handleBack);
    }
  }

  void _scheduleHeroFocusAfterLoad() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || widget.viewModel.loadState != HomeLoadState.content) {
        return;
      }
      if (!TickerMode.valuesOf(context).enabled) return;
      if (ModalRoute.of(context)?.isCurrent == false) return;
      if (!focusRingVisibleFor(AdaptiveBehavior.of(context).inputMode)) {
        return;
      }
      final current = FocusManager.instance.primaryFocus;
      final currentContext = current?.context;
      final focusLost =
          current == null ||
          current == FocusManager.instance.rootScope ||
          current is FocusScopeNode ||
          currentContext == null;
      final insideHome =
          currentContext != null &&
          currentContext.findAncestorStateOfType<_HomeScreenState>() == this;
      if (!focusLost && !insideHome) return;
      if (_heroPlayFocusNode.context != null &&
          _heroPlayFocusNode.canRequestFocus) {
        _heroPlayFocusNode.requestFocus();
      }
    });
  }

  /// Fetches and decodes the hero items' pictures (the same provider the
  /// hero paints with, so the image-cache key matches), first item first, so
  /// paging the hero never waits on the network. TV loads the first
  /// [_tvHeroPreloadCount] only. The image-cache limit set at startup is
  /// never raised here. A failed picture is logged
  /// and left to the hero's own fallback; there is no retry.
  Future<void> _precacheHero() async {
    final model = widget.viewModel;
    if (model.loadState != HomeLoadState.content) return;
    final resolve = ArtworkResolverScope.of(context);
    final width = MediaQuery.sizeOf(context).width;
    final height = AdaptiveBehavior.sizesOf(context).heroHeight;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final items = AdaptiveBehavior.formFactorOf(context) == FormFactor.tv
        ? model.heroItems.take(_tvHeroPreloadCount)
        : model.heroItems;
    for (final item in items) {
      final url = model.heroArtwork[item.id] ?? item.artwork;
      if (url == null) continue;
      await precacheImage(
        ArtworkView.sized(
          resolve(url.toString()),
          width,
          dpr,
          logicalHeight: height,
        ),
        context,
        onError: (error, stack) => widget.logger?.warn(
          'Hero artwork failed to load: $url',
          error: error,
          stack: stack,
        ),
      );
      if (!mounted || widget.viewModel != model) return;
    }
  }

  void _precacheHeroNeighbors(int currentIndex) {
    final model = widget.viewModel;
    final heroItems = model.heroItems;
    if (!mounted || heroItems.length <= 1) return;
    final width = MediaQuery.sizeOf(context).width;
    final height = AdaptiveBehavior.sizesOf(context).heroHeight;
    _heroPrecacher.precacheNeighbors(
      context,
      currentIndex: currentIndex,
      itemCount: heroItems.length,
      urlForIndex: (index) {
        final item = heroItems[index];
        return model.heroArtwork[item.id] ?? item.artwork;
      },
      logicalWidth: width,
      logicalHeight: height,
    );
  }

  void _onHeroFocusScopeChanged() {
    if (!mounted) return;
    var entered = _heroFocusScope.hasFocus;
    // TV: focus that leaves for the menu panel (outside this page) keeps the
    // hero reachable, so closing the panel can put focus back on it.
    final away = FocusManager.instance.primaryFocus?.context;
    if (!entered &&
        _heroFocusEntered &&
        (AdaptiveBehavior.formFactorOf(context) == FormFactor.tv) &&
        away != null &&
        away.findAncestorStateOfType<_HomeScreenState>() != this) {
      entered = true;
    }
    if (entered && !_heroEverFocused) _heroEverFocused = true;
    if (entered == _heroFocusEntered) return;
    setState(() => _heroFocusEntered = entered);
  }

  void _onFirstRowFocusScopeChanged() {
    if (!mounted) return;
    // Gated on `_heroEverFocused` — see its doc comment.
    final focused = _firstRowFocusScope.hasFocus && _heroEverFocused;
    if (focused == _firstRowFocused) return;
    setState(() => _firstRowFocused = focused);
  }

  bool _isShelfFocused() {
    if (_firstRowFocused) return true;
    final current = FocusManager.instance.primaryFocus;
    if (current == null || _heroFocusScope.hasFocus) return false;
    final ctx = current.context;
    if (ctx == null) return false;
    if (ctx.findAncestorStateOfType<_HomeScreenState>() != this) return false;
    return ctx.findAncestorWidgetOfExactType<MediaRow>() != null;
  }

  bool _handleBack() {
    if (!mounted) return false;
    if (!TickerMode.valuesOf(context).enabled) return false;
    if (ModalRoute.of(context)?.isCurrent == false) return false;
    if (widget.viewModel.loadState != HomeLoadState.content) return false;
    if (!_isShelfFocused()) return false;
    _returnToHero(preferPlay: false);
    return true;
  }

  void _focusHeroTarget(FocusNode target) {
    if (!mounted) return;
    final targetCtx = target.context;
    final resolved =
        (targetCtx != null && targetCtx.mounted && target.canRequestFocus)
        ? target
        : _heroPlayFocusNode;
    final ctx = resolved.context;
    if (ctx != null && ctx.mounted && resolved.canRequestFocus) {
      FocusTraversalPolicy.defaultTraversalRequestFocusCallback(resolved);
    }
  }

  void _returnToHero({required bool preferPlay}) {
    if (_firstRowFocused || !_heroFocusEntered) {
      setState(() {
        _firstRowFocused = false;
        _heroFocusEntered = true;
      });
    }
    final target = preferPlay
        ? _heroPlayFocusNode
        : (_lastHeroFocusNode ?? _heroPlayFocusNode);
    if (_scroll.hasClients && _scroll.offset > 0) {
      final duration = effectiveDuration(context, RivuletMotion.base);
      if (duration == Duration.zero) {
        _scroll.jumpTo(0);
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _focusHeroTarget(target),
        );
      } else {
        unawaited(
          _scroll
              .animateTo(0, duration: duration, curve: RivuletMotion.easeOut)
              .whenComplete(() {
                WidgetsBinding.instance.addPostFrameCallback(
                  (_) => _focusHeroTarget(target),
                );
              }),
        );
        final ctx = target.context;
        if (ctx != null && ctx.mounted) {
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => _focusHeroTarget(target),
          );
        }
      }
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _focusHeroTarget(target),
    );
  }

  /// Back-staging: pressing Back while focus is in any shelf row (`row 0..N`)
  /// scrolls back to top and returns focus to the hero (the previously-focused
  /// action, defaulting to Play) instead of leaving the screen. A second Back
  /// — focus already in the hero — declines so it reaches the shell/exit.
  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final up = event.logicalKey == LogicalKeyboardKey.arrowUp;
    // Android remote Back also sends a pop route handled via BackDispatcher.
    final isBack =
        event.logicalKey == LogicalKeyboardKey.escape ||
        event.logicalKey == LogicalKeyboardKey.backspace;
    // Up from the first row goes to the hero's buttons, which the collapsed
    // hero has moved out of the traversal geometry (DESIGN_SPEC §6.4 rule 4).
    if (up && _firstRowFocused) {
      _returnToHero(preferPlay: true);
      return KeyEventResult.handled;
    }
    if (isBack && _isShelfFocused()) {
      _returnToHero(preferPlay: false);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  void didUpdateWidget(HomeScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.viewModel != widget.viewModel) {
      // Home session changed identity: rows of the new session fade in fresh.
      oldWidget.viewModel.removeListener(_onViewModelChanged);
      widget.viewModel.addListener(_onViewModelChanged);
      _shownTitles.clear();
      final becameContent =
          _lastLoadState == HomeLoadState.loading &&
          widget.viewModel.loadState == HomeLoadState.content;
      _lastLoadState = widget.viewModel.loadState;
      if (becameContent) _scheduleHeroFocusAfterLoad();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _precacheHero();
      });
    }
  }

  void _onViewModelChanged() {
    if (!mounted) return;
    final loadStateChanged = _lastLoadState != widget.viewModel.loadState;
    final becameContent =
        _lastLoadState == HomeLoadState.loading &&
        widget.viewModel.loadState == HomeLoadState.content;
    _lastLoadState = widget.viewModel.loadState;
    final changed =
        loadStateChanged || !identical(_shownRows, widget.viewModel.rows);
    if (changed) setState(() {});
    if (becameContent) _scheduleHeroFocusAfterLoad();
  }

  Object? _rowsKey;
  List<Widget> _rowWidgets = const <Widget>[];

  /// The rows list last built, to notice an in-place [HomeViewModel.replaceRows].
  late List<HomeRow> _shownRows = widget.viewModel.rows;

  @override
  void dispose() {
    _heroPrecacher.dispose();
    _unregisterBack?.call();
    _unregisterBack = null;
    _backDispatcher = null;
    widget.viewModel.removeListener(_onViewModelChanged);
    _entry?.release(_heroPlayFocusNode);
    _heroFocusScope.removeListener(_onHeroFocusScopeChanged);
    _firstRowFocusScope.removeListener(_onFirstRowFocusScopeChanged);
    _scroll.dispose();
    _heroFocusScope.dispose();
    _firstRowFocusScope.dispose();
    _heroPlayFocusNode.dispose();
    _heroDetailsFocusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    switch (widget.viewModel.loadState) {
      case HomeLoadState.loading:
        return _page(context, loading: true);
      case HomeLoadState.error:
        return ErrorView(
          key: const ValueKey<String>('home-error'),
          failure: widget.viewModel.failure!,
          onRetry: widget.onRetry,
          fullScreen: true,
        );
      case HomeLoadState.empty:
        return _empty(context);
      case HomeLoadState.content:
        break;
    }
    _shownRows = widget.viewModel.rows;
    if (widget.viewModel.rows.isEmpty) {
      return _empty(context);
    }
    return _page(context, loading: false);
  }

  Widget _empty(BuildContext context) {
    final strings = AppStrings.of(context);
    final openSettings = AppShellScope.selectOf(context);
    return EmptyView(
      key: const ValueKey<String>('home-empty'),
      headline: strings.state_emptyTitle,
      body: strings.home_emptyBody,
      fullScreen: true,
      autofocusPrimary: true,
      primaryLabel: openSettings == null ? null : strings.home_openSettings,
      onPrimary: openSettings == null ? null : () => openSettings('settings'),
      secondaryLabel: strings.common_retry,
      onSecondary: widget.onRetry,
    );
  }

  /// The real Home layout; while [loading] it is fed placeholder rows and
  /// drawn as bones, so the content replaces it with no layout shift
  /// (DESIGN_SPEC §9.10).
  Widget _page(BuildContext context, {required bool loading}) {
    final formFactor = AdaptiveBehavior.formFactorOf(context);
    final tv = formFactor == FormFactor.tv;
    final colors = RivuletTokens.of(context).colors;
    final still = tv || MediaQuery.disableAnimationsOf(context);
    final model = widget.viewModel;
    final rows = loading ? _placeholderRows : model.rows;
    // Rows that mount in the first content frame animate in; later ones
    // (deferred rows, a refreshed list) appear at once.
    final play = !loading && !_entered && !still;
    if (!loading && !_entered) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _entered = true);
    }
    // The shelves are rebuilt only when what they show changes: a focus move
    // between the hero and the first shelf flips hero state only, and
    // rebuilding every mounted card for it cost ~170 ms on the TV.
    final rowsKey = (
      loading,
      rows,
      model.rowsRevision,
      play,
      formFactor,
      Localizations.localeOf(context),
      widget.progress,
      widget.onRowBuild,
      widget.onItemTap,
      widget.onSeeAll,
    );
    if (_rowsKey != rowsKey) {
      _rowsKey = rowsKey;
      // Rows whose data arrives after the first ones fade in; none on TV.
      final lateTitles = <String>{
        if (!loading && !still && _shownTitles.isNotEmpty)
          for (final row in rows)
            if (!_shownTitles.contains(row.title)) row.title,
      };
      if (!loading) _shownTitles.addAll(rows.map((row) => row.title));
      _rowWidgets = <Widget>[
        // Number the rendered shelves, so an empty leading row cannot
        // leave the first real shelf without a row-0 navigation target.
        for (final (index, row)
            in rows.where((row) => row.items.isNotEmpty).indexed)
          _RowEntry(
            key: ValueKey<String>(
              loading ? 'skeleton-row-$index' : 'entry-${row.title}',
            ),
            index: index,
            play: play || lateTitles.contains(row.title),
            child: Padding(
              padding: EdgeInsets.only(top: RivuletSpacing.rowGap(formFactor)),
              child: _buildRow(row, index, loading: loading, first: index == 0),
            ),
          ),
      ];
    }
    final rowGap = RivuletSpacing.rowGap(formFactor);
    final sizes = AdaptiveBehavior.sizesOf(context);
    final shelfCacheExtent = math.max(250.0, sizes.posterHeight + rowGap);
    final totalItems = _rowWidgets.length + 2;
    return Focus(
      canRequestFocus: false,
      // Back-staging key handler — see `_onKeyEvent`. Wraps the whole
      // screen so it sits on every focused descendant's ancestor chain
      // without needing focus itself (`Focus.onKeyEvent` is consulted for
      // any key event bubbling up from a focused child).
      onKeyEvent: _onKeyEvent,
      child: AmbientBackground(
        key: const ValueKey<String>('home-screen'),
        child: ExcludeFocus(
          excluding: loading,
          child: Skeletonizer(
            enabled: loading,
            effect: still
                ? SolidColorEffect(color: colors.tintFill)
                : PulseEffect(
                    from: colors.tintFill,
                    to: colors.tintFillHover,
                    duration: RivuletMotion.skeletonPulse,
                  ),
            enableSwitchAnimation: !still,
            switchAnimationConfig: const SwitchAnimationConfig(
              duration: RivuletMotion.base,
              switchInCurve: RivuletMotion.easeOut,
              switchOutCurve: RivuletMotion.easeOut,
            ),
            child: PullRefresh(
              onRefresh: () async => widget.onRetry?.call(),
              child: ListView.builder(
                key: const ValueKey<String>('home-scroll'),
                controller: _scroll,
                padding: EdgeInsets.zero,
                cacheExtent: shelfCacheExtent,
                itemCount: totalItems,
                itemBuilder: (context, index) {
                  if (index == 0) {
                    return ListenableBuilder(
                      listenable: model,
                      builder: (_, _) =>
                          loading ? _skeletonHero() : _hero(context),
                    );
                  }
                  if (index == totalItems - 1) {
                    return SizedBox(height: rowGap);
                  }
                  return _rowWidgets[index - 1];
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _skeletonHero() => const HeroBackdrop(
    item: MediaItem(
      id: 'skeleton-hero',
      title: _skeletonHeroTitle,
      kind: MediaKind.movie,
      year: 2024,
      duration: Duration(hours: 1, minutes: 52),
    ),
  );

  Widget _hero(BuildContext context) {
    final model = widget.viewModel;
    // Page dots track the curated, stable `heroItems` list (capped at
    // `heroItemCap`), not a raw row — see HomeViewModel.
    final heroItems = model.heroItems;
    final heroIndex = model.hero == null ? 0 : heroItems.indexOf(model.hero!);
    final currentIndex = heroIndex < 0 ? 0 : heroIndex;
    final remote = (AdaptiveBehavior.formFactorOf(context) == FormFactor.tv);
    final hidden = remote
        ? _heroEverFocused && !_heroFocusEntered
        : _firstRowFocused;
    return FocusScope(
      node: _heroFocusScope,
      child: ExcludeFocus(
        excluding: hidden,
        child: HeroBackdrop(
          item: model.hero,
          artworkOverride: model.heroArtwork[model.hero?.id],
          pageCount: heroItems.length,
          pageIndex: currentIndex,
          playFocusNode: _heroPlayFocusNode,
          detailsFocusNode: _heroDetailsFocusNode,
          detailsEnabled: _heroFocusEntered,
          onPlay: model.hero == null
              ? null
              : () => widget.onItemTap?.call(model.hero!),
          onDetails: model.hero == null
              ? null
              : () => widget.onItemTap?.call(model.hero!),
          onPage: (index) {
            model.focus(heroItems[index]);
            _precacheHeroNeighbors(index);
          },
          onNext: heroItems.length > 1
              ? () {
                  final nextIndex = (currentIndex + 1) % heroItems.length;
                  model.focus(heroItems[nextIndex]);
                  _precacheHeroNeighbors(nextIndex);
                }
              : null,
        ),
      ),
    );
  }

  Widget _buildRow(
    HomeRow row,
    int index, {
    required bool loading,
    required bool first,
  }) {
    final widgetRow = MediaRow(
      key: ValueKey<String>(loading ? 'skeleton-$index' : 'row-${row.title}'),
      title: row.titleIn(context),
      items: row.items,
      memory: _memory,
      progress: widget.progress,
      onBuild: loading ? null : () => widget.onRowBuild?.call(row.title),
      onItemTap: loading ? null : widget.onItemTap,
      onSeeAll: !loading && row.query != null && widget.onSeeAll != null
          ? () => widget.onSeeAll!(row)
          : null,
      onFocused: (item) {
        widget.viewModel.focus(item);
        widget.onItemFocused?.call(item);
      },
      onHovered: widget.onItemHovered,
      rowIndex: index,
      isContinue: row.isContinue,
      onRemove: loading ? null : widget.onRemove,
      onUndoRemove: loading ? null : widget.onUndoRemove,
    );
    // Only the first shelf row is wrapped in `_firstRowFocusScope` — that's
    // the one whose focus collapses the hero and whose Back returns to it
    // (Phase file step 6 / `PlexHomeViewController.swift:5453`). Deeper rows
    // are unwrapped and behave exactly as Part A left them.
    if (!first || loading) return widgetRow;
    return FocusScope(node: _firstRowFocusScope, child: widgetRow);
  }
}

/// Placeholder rows the loading skeleton is drawn from: 3 rows of 8 cards
/// with realistic title lengths, so the bones match the real layout.
/// Sizing text under the loading skeleton; never readable.
const String _skeletonRowTitle = 'Placeholder row title';
const String _skeletonFilmTitle = 'Placeholder film title';
const String _skeletonHeroTitle = 'Placeholder title of a featured film';

final List<HomeRow> _placeholderRows = <HomeRow>[
  for (var row = 0; row < 3; row++)
    HomeRow(
      title: _skeletonRowTitle,
      items: <MediaItem>[
        for (var item = 0; item < 8; item++)
          MediaItem(
            id: 'skeleton-$row-$item',
            title: _skeletonFilmTitle,
            kind: MediaKind.movie,
            year: 2024,
          ),
      ],
    ),
];

/// First-load entry of one Home row (DESIGN_SPEC §5.2): fade and rise 8 px
/// over `base`, 40 ms stagger, the first five rows only (the rest start with
/// the fifth). One controller per row drives opacity and a paint transform
/// only. Whether it plays is fixed when the row mounts, so a rebuild never
/// replays it.
class _RowEntry extends StatefulWidget {
  const _RowEntry({
    required this.index,
    required this.play,
    required this.child,
    super.key,
  });

  static const Duration stagger = Duration(milliseconds: 40);
  static const double rise = 8;

  final int index;
  final bool play;
  final Widget child;

  @override
  State<_RowEntry> createState() => _RowEntryState();
}

class _RowEntryState extends State<_RowEntry>
    with SingleTickerProviderStateMixin {
  late final bool _play = widget.play;
  late final Duration _delay = _RowEntry.stagger * math.min(widget.index, 4);
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: _delay + RivuletMotion.base,
  );
  late final Animation<double> _progress = CurvedAnimation(
    parent: _controller,
    curve: Interval(
      _delay.inMicroseconds / _controller.duration!.inMicroseconds,
      1,
      curve: RivuletMotion.easeOut,
    ),
  );

  @override
  void initState() {
    super.initState();
    if (_play) _controller.forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => !_play
      ? widget.child
      : FadeTransition(
          opacity: _progress,
          // The row is there for assistive technology from the first frame.
          alwaysIncludeSemantics: true,
          child: AnimatedBuilder(
            animation: _progress,
            builder: (_, child) => Transform.translate(
              offset: Offset(0, _RowEntry.rise * (1 - _progress.value)),
              child: child,
            ),
            child: widget.child,
          ),
        );
}
