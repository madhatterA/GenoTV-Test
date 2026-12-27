import '../l10n_gen/app_strings.dart';
import '../l10n/formatters.dart';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/gestures.dart' show kBackMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter_thinking_orbs/flutter_thinking_orbs.dart' show OrbState;
import 'package:flutter/services.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../browse/choice_dialog.dart';
import '../browse/hero_backdrop.dart';
import '../components/ambient_background.dart';
import '../components/app_chip.dart';
import '../components/buy_button.dart';
import '../components/app_dialog.dart';
import '../components/app_icon_button.dart';
import '../components/app_row.dart';
import '../components/app_sheet.dart';
import '../components/orb_loader.dart';
import '../components/tinted_surface.dart';
import '../focus/focusable_action.dart';
import '../l10n/app_text.dart';
import '../navigation/app_shell.dart';
import '../navigation/back_dispatcher.dart';
import '../navigation/page_back_button.dart';
import '../navigation/page_entry_focus.dart';
import '../navigation/page_top_inset.dart';
import '../platform/adaptive_behavior.dart';
import '../platform/form_factor.dart';
import '../navigation/input_timing.dart';
import '../states/error_view.dart';
import '../theme/rivulet_tokens.dart';
import 'play_flow_models.dart';
import 'stream_display.dart';

/// Provider list, then that provider's stream list — the screen between
/// picking "play" on a title and handing a [SourceSpec] to the player
/// (DESIGN_SPEC §8.6). Renders only what the caller hands it: no resolving,
/// no provider knowledge; the caller remembers the last provider.
class PlaySourceScreen extends StatefulWidget {
  const PlaySourceScreen({
    required this.title,
    this.subtitle,
    required this.providers,
    this.selectedProviderId,
    required this.streams,
    required this.onProviderSelected,
    required this.onStreamSelected,
    required this.onBack,
    this.onInsertLink,
    this.onRetry,
    this.onRefresh,
    this.onOtherSources,
    this.backdropArtwork,
    this.onLogin,
    this.onProviderLogin,
    super.key,
  });

  final String title;
  final String? subtitle;
  final List<UiProviderOption> providers;
  final String? selectedProviderId;
  final UiStreamList streams;
  final ValueChanged<String> onProviderSelected;
  final ValueChanged<SourceSpec> onStreamSelected;
  final VoidCallback onBack;

  /// Adds a final "Insert link…" row to the source list when set (shown even
  /// when the title has no providers).
  final VoidCallback? onInsertLink;

  /// The failed state's Retry button; without it the failed state offers Back.
  final VoidCallback? onRetry;

  /// Loads the selected provider's streams afresh (skips the saved list).
  final VoidCallback? onRefresh;

  /// Phone only: the stream list's "Other sources" chip, back to the provider
  /// list. Without it the chip is not shown.
  final VoidCallback? onOtherSources;

  /// The title's artwork URL, painted behind the top of the page with the
  /// detail hero's backdrop and fade. Null paints no backdrop.
  final String? backdropArtwork;

  /// Opens Settings → Providers; with it, a signed-out provider row and its failed panel show Login.
  final VoidCallback? onLogin;

  /// Opens Settings → Providers focused on a specific provider ID when supplied.
  /// Falls back to [onLogin] when null.
  final ValueChanged<String>? onProviderLogin;

  @override
  State<PlaySourceScreen> createState() => _PlaySourceScreenState();
}

class _PlaySourceScreenState extends State<PlaySourceScreen> {
  final Map<String, FocusNode> _providerNodes = <String, FocusNode>{};
  final FocusNode _insertLinkNode = FocusNode(
    debugLabel: 'play-source-insert-link',
  );
  final FocusNode _firstStreamNode = FocusNode(
    debugLabel: 'play-source-first-stream',
  );
  final FocusScopeNode _providerScopeNode = FocusScopeNode(
    debugLabel: 'play-source-provider-scope',
  );
  final FocusScopeNode _streamScopeNode = FocusScopeNode(
    debugLabel: 'play-source-stream-scope',
  );
  final FocusNode _errorFocusNode = FocusNode(
    debugLabel: 'play-source-error-focus',
  );
  final FocusNode _backButtonNode = FocusNode(
    debugLabel: 'play-source-back-button',
  );

  BackDispatcher? _backDispatcher;
  VoidCallback? _unregisterBack;
  PageEntry? _pageEntry;
  FocusNode? _registeredEntryNode;

  FocusNode _providerNodeFor(String id) => _providerNodes.putIfAbsent(
    id,
    () => FocusNode(debugLabel: 'play-source-provider-$id'),
  );

  void _syncProviderNodes() {
    final activeIds = <String>{
      for (final provider in widget.providers) provider.id,
    };
    final removed = <String>[
      for (final id in _providerNodes.keys)
        if (!activeIds.contains(id)) id,
    ];
    for (final id in removed) {
      final node = _providerNodes.remove(id);
      if (node != null) {
        if (_registeredEntryNode == node) {
          _pageEntry?.release(node);
          _registeredEntryNode = null;
        }
        node.dispose();
      }
    }
    for (final provider in widget.providers) {
      _providerNodeFor(provider.id);
    }
  }

  FocusNode? _activeProviderNode() {
    final selectedId = widget.selectedProviderId;
    if (selectedId != null) {
      final selected = _providerNodes[selectedId];
      if (selected != null) return selected;
    }
    if (widget.providers.isNotEmpty) {
      return _providerNodeFor(widget.providers.first.id);
    }
    if (widget.onInsertLink != null) return _insertLinkNode;
    return null;
  }

  FocusNode? _entryNode() {
    final streams = widget.streams;
    if (streams is UiStreamListReady && streams.streams.isNotEmpty) {
      return _firstStreamNode;
    }
    return _activeProviderNode();
  }

  void _registerPageEntry() {
    final target = _entryNode();
    if (target == _registeredEntryNode) return;
    if (_registeredEntryNode != null) {
      _pageEntry?.release(_registeredEntryNode!);
    }
    _registeredEntryNode = target;
    if (target != null) {
      _pageEntry = PageEntryFocus.register(context, target);
    }
  }

  /// Width below which the side-by-side split collapses into single-pane
  /// master-detail (providers list -> selected provider's streams with back).
  static const double _narrowBreakpoint = 720;

  /// Responsive width for the providers pane in the side-by-side split layout.
  /// Shrinks smoothly both in pixels and as a fraction of [availableWidth]
  /// (28% on wide desktop down to 22% at medium widths, clamped to [220, 360])
  /// so provider names remain legible while the stream list keeps the majority
  /// of horizontal space.
  static double _providersPaneWidth(double availableWidth) {
    final t = ((availableWidth - 600) / (1200 - 600)).clamp(0.0, 1.0);
    final fraction = 0.22 + (0.28 - 0.22) * t;
    return (availableWidth * fraction).clamp(220.0, 360.0);
  }

  /// Tracks whether the user backed out to the providers list while in narrow
  /// mode when the caller keeps `selectedProviderId` populated (for example,
  /// after resizing a desktop window down to phone width without clearing state).
  bool _narrowShowProviders = false;

  bool _isNarrowFor(BuildContext context) {
    final sizes = AdaptiveBehavior.sizesOf(context);
    return sizes.formFactor == FormFactor.phone ||
        MediaQuery.sizeOf(context).width < _narrowBreakpoint;
  }

  bool _isViewingStreams(BuildContext context) =>
      _isNarrowFor(context) &&
      widget.selectedProviderId != null &&
      !_narrowShowProviders;

  bool _rtlBack(BuildContext context) =>
      isFarsi(context) || Directionality.of(context) == TextDirection.rtl;

  void _selectProvider(String id) {
    if (_narrowShowProviders) {
      setState(() => _narrowShowProviders = false);
    }
    widget.onProviderSelected(id);
  }

  bool _handleBack() {
    if (!mounted) return false;
    if (_isViewingStreams(context)) {
      if (widget.onOtherSources != null) {
        widget.onOtherSources!();
      }
      setState(() => _narrowShowProviders = true);
      return true;
    }
    widget.onBack();
    return true;
  }

  bool _focusActiveProvider() {
    final target = _activeProviderNode();
    if (target == null || target.context == null || !target.canRequestFocus) {
      return false;
    }
    target.requestFocus();
    return true;
  }

  bool _focusStreamPane() {
    switch (widget.streams) {
      case UiStreamListReady(:final streams):
        if (streams.isNotEmpty &&
            _firstStreamNode.context != null &&
            _firstStreamNode.canRequestFocus) {
          _firstStreamNode.requestFocus();
          return true;
        }
        final fallback = _firstFocusableDescendant(_streamScopeNode);
        if (fallback != null) {
          fallback.requestFocus();
          return true;
        }
        return false;
      case UiStreamListFailed():
        final action =
            _firstFocusableDescendant(_errorFocusNode) ??
            _firstFocusableDescendant(_streamScopeNode);
        if (action != null) {
          action.requestFocus();
          return true;
        }
        return false;
      case UiStreamListNone() || UiStreamListLoading():
        final control = _firstFocusableDescendant(_streamScopeNode);
        if (control != null) {
          control.requestFocus();
          return true;
        }
        return false;
    }
  }

  bool _focusBackButton() {
    final back = _firstFocusableDescendant(_backButtonNode);
    if (back == null) return false;
    back.requestFocus();
    return true;
  }

  @override
  void dispose() {
    _unregisterBack?.call();
    _unregisterBack = null;
    _backDispatcher = null;
    if (_registeredEntryNode != null) {
      _pageEntry?.release(_registeredEntryNode!);
      _registeredEntryNode = null;
    }
    for (final node in _providerNodes.values) {
      node.dispose();
    }
    _providerNodes.clear();
    _insertLinkNode.dispose();
    _firstStreamNode.dispose();
    _providerScopeNode.dispose();
    _streamScopeNode.dispose();
    _errorFocusNode.dispose();
    _backButtonNode.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _syncProviderNodes();
    _registerPageEntry();
    if (widget.streams is UiStreamListReady) _focusStreamsAfterFrame();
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

  void _focusStreamsAfterFrame() {
    final streams = widget.streams;
    if (streams is! UiStreamListReady || streams.streams.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final mode = AdaptiveBehavior.of(context).inputMode;
      if (!focusRingVisibleFor(mode)) return;
      final current = widget.streams;
      if (current is! UiStreamListReady || current.streams.isEmpty) return;
      if (_firstStreamNode.context != null &&
          _firstStreamNode.canRequestFocus) {
        _firstStreamNode.requestFocus();
      }
    });
  }

  @override
  void didUpdateWidget(PlaySourceScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncProviderNodes();
    _registerPageEntry();
    if (oldWidget.selectedProviderId != widget.selectedProviderId &&
        widget.selectedProviderId != null) {
      _narrowShowProviders = false;
    }
    final becameReady =
        widget.streams is UiStreamListReady &&
        (oldWidget.selectedProviderId != widget.selectedProviderId ||
            oldWidget.streams is! UiStreamListReady);
    if (becameReady) _focusStreamsAfterFrame();
  }

  String get _providerName =>
      widget.providers
          .where((p) => p.id == widget.selectedProviderId)
          .firstOrNull
          ?.name ??
      '';

  @override
  Widget build(BuildContext context) {
    final inSheet = AppSheet.contains(context);
    final sizes = AdaptiveBehavior.sizesOf(context);
    final backdrop = widget.backdropArtwork;
    final backOnRight = _rtlBack(context);
    return PopScope<void>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _handleBack();
      },
      child: Shortcuts(
        shortcuts: const <ShortcutActivator, Intent>{
          SingleActivator(LogicalKeyboardKey.escape): _BackIntent(),
          // Backspace pops here too, matching the detail pages' `PopOnEscape`.
          SingleActivator(LogicalKeyboardKey.backspace): _BackIntent(),
          SingleActivator(LogicalKeyboardKey.goBack): _BackIntent(),
          SingleActivator(LogicalKeyboardKey.browserBack): _BackIntent(),
          SingleActivator(LogicalKeyboardKey.gameButtonB): _BackIntent(),
        },
        child: Actions(
          actions: <Type, Action<Intent>>{
            _BackIntent: CallbackAction<_BackIntent>(
              onInvoke: (_) {
                _handleBack();
                return null;
              },
            ),
          },
          child: Focus(
            canRequestFocus: false,
            child: Listener(
              // A mouse's dedicated back button surfaces as a pointer button
              // (`kBackMouseButton`), not a `LogicalKeyboardKey` — needs its
              // own listener rather than the `Shortcuts` map above.
              onPointerDown: (event) {
                if (event.buttons & kBackMouseButton != 0) _handleBack();
              },
              child: Builder(
                builder: (context) {
                  final content = Material(
                    color: Colors.transparent,
                    child: Stack(
                      fit: StackFit.expand,
                      children: <Widget>[
                        if (!inSheet && backdrop != null)
                          Positioned(
                            top: 0,
                            left: 0,
                            right: 0,
                            height: sizes.heroHeight,
                            child: RepaintBoundary(
                              child: AmbientFade(
                                child: HeroBackdropArt(
                                  artwork: Uri.parse(backdrop),
                                  kind: MediaKind.movie,
                                  height: sizes.heroHeight,
                                ),
                              ),
                            ),
                          ),
                        SafeArea(
                          top: false,
                          child: _body(
                            context,
                            inSheet,
                            sizes,
                            overMedia: !inSheet && backdrop != null,
                          ),
                        ),
                        if (!inSheet)
                          Positioned(
                            top: 0,
                            left: 0,
                            right: backOnRight ? 0 : null,
                            child: Focus(
                              focusNode: _backButtonNode,
                              canRequestFocus: false,
                              skipTraversal: true,
                              onKeyEvent: (_, event) {
                                if (event is KeyDownEvent &&
                                    event.logicalKey ==
                                        LogicalKeyboardKey.arrowDown) {
                                  final moved = _isViewingStreams(context)
                                      ? _focusStreamPane()
                                      : _focusActiveProvider();
                                  return moved
                                      ? KeyEventResult.handled
                                      : KeyEventResult.ignored;
                                }
                                return KeyEventResult.ignored;
                              },
                              child: PageBackButton(onPressed: _handleBack),
                            ),
                          ),
                      ],
                    ),
                  );
                  return inSheet ? content : AmbientBackground(child: content);
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _body(
    BuildContext context,
    bool inSheet,
    RivuletSizes sizes, {
    required bool overMedia,
  }) {
    final gutter = RivuletSpacing.gutterOf(context);
    final size = MediaQuery.sizeOf(context);
    final isPhone = sizes.formFactor == FormFactor.phone;
    final isNarrow = isPhone || size.width < _narrowBreakpoint;
    final viewingStreams =
        isNarrow && widget.selectedProviderId != null && !_narrowShowProviders;
    final focusRingVisible = focusRingVisibleFor(
      AdaptiveBehavior.of(context).inputMode,
    );
    final hasReadyStreams =
        widget.streams is UiStreamListReady &&
        (widget.streams as UiStreamListReady).streams.isNotEmpty;
    final focusStreamsOnMount = hasReadyStreams && focusRingVisible;
    final providers = _paneKey(
      scope: _providerScopeNode,
      autofocusScope: !focusStreamsOnMount,
      crossPaneKey: isNarrow ? null : LogicalKeyboardKey.arrowRight,
      onCrossPane: isNarrow ? null : _focusStreamPane,
      onArrowUp: inSheet ? null : _focusBackButton,
      child: _ProviderList(
        overMedia: overMedia,
        providers: widget.providers,
        selectedId: widget.selectedProviderId,
        onSelected: _selectProvider,
        nodeFor: _providerNodeFor,
        insertLinkNode: _insertLinkNode,
        autofocusProvider: !focusStreamsOnMount,
        onInsertLink: widget.onInsertLink,
        onLogin: widget.onProviderLogin ??
            (widget.onLogin == null ? null : (_) => widget.onLogin!()),
      ),
    );
    Widget streams(bool Function() onArrowLeft) => _paneKey(
      scope: _streamScopeNode,
      autofocusScope: isNarrow || focusStreamsOnMount,
      crossPaneKey: LogicalKeyboardKey.arrowLeft,
      onCrossPane: onArrowLeft,
      onArrowUp: inSheet ? null : _focusBackButton,
      child: _StreamPanel(
        overMedia: overMedia,
        streams: widget.streams,
        providerName: _providerName,
        onSelected: widget.onStreamSelected,
        onRetry: widget.onRetry,
        onLogin: widget.selectedProviderId != null &&
                widget.onProviderLogin != null
            ? () => widget.onProviderLogin!(widget.selectedProviderId!)
            : widget.onLogin,
        onRefresh: widget.onRefresh,
        onOtherSources: isNarrow ? widget.onOtherSources : null,
        onBack: () => _handleBack(),
        firstFocusNode: _firstStreamNode,
        errorFocusNode: _errorFocusNode,
        autofocusFirstStream: focusStreamsOnMount,
      ),
    );
    final Widget panes;
    if (isNarrow) {
      panes = viewingStreams
          ? streams(_handleBack)
          : providers;
    } else {
      final availableWidth =
          size.width - 2 * gutter - RivuletSpacing.s24;
      final providersWidth = _providersPaneWidth(availableWidth);
      panes = Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            key: const ValueKey<String>('play-source-providers-pane'),
            width: providersWidth,
            child: providers,
          ),
          const SizedBox(width: RivuletSpacing.s24),
          Expanded(
            key: const ValueKey<String>('play-source-streams-pane'),
            child: streams(_focusActiveProvider),
          ),
        ],
      );
    }
    // Short landscape phone: the title takes a side column (about a third) and the list gets the rest of the
    // height, instead of a full-width header eating a third of a 390 px screen.
    if (sizes.formFactor == FormFactor.phone && size.height < 500) {
      return Padding(
        padding: EdgeInsets.fromLTRB(gutter, 0, gutter, 0),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SizedBox(
              key: const ValueKey<String>('play-source-side-title'),
              width: size.width * 0.3,
              child: Padding(
                padding: EdgeInsets.only(
                  top: inSheet ? 0 : RivuletSpacing.s48,
                  right: RivuletSpacing.s16,
                ),
                child: _Header(
                  title: widget.title,
                  subtitle: widget.subtitle,
                  inSheet: true,
                  wrap: true,
                ),
              ),
            ),
            Expanded(child: panes),
          ],
        ),
      );
    }
    return Padding(
      padding: EdgeInsets.fromLTRB(
        gutter,
        0,
        gutter,
        inSheet ? 0 : RivuletSpacing.s24,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          _Header(
            title: widget.title,
            subtitle: widget.subtitle,
            inSheet: inSheet,
          ),
          Expanded(child: panes),
        ],
      ),
    );
  }
}

class _BackIntent extends Intent {
  const _BackIntent();
}

/// The title and subtitle. On a pushed page it sits beside the back button in
/// the menu row; in the phone sheet there is no back arrow and no page inset,
/// so it starts 16 px under the sheet handle.
class _Header extends StatelessWidget {
  const _Header({
    required this.title,
    required this.subtitle,
    required this.inSheet,
    this.wrap = false,
  });

  final String title;
  final String? subtitle;
  final bool inSheet;

  /// Side-column use: the title may take several lines instead of one.
  final bool wrap;

  @override
  Widget build(BuildContext context) {
    final styles = RivuletTokens.of(context).typeStyles;
    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        AppText.content(
          title,
          key: const ValueKey<String>('play-source-title'),
          maxLines: wrap ? 3 : 1,
          overflow: TextOverflow.ellipsis,
          style: styles.headline,
        ),
        if (subtitle != null)
          AppText.content(
            subtitle!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: styles.caption,
          ),
      ],
    );
    if (inSheet) {
      return Padding(
        padding: const EdgeInsets.only(
          top: RivuletSpacing.s16,
          bottom: RivuletSpacing.s16,
        ),
        child: SizedBox(width: double.infinity, child: text),
      );
    }
    final pill = menuSlotOf(context);
    final rtlBack =
        isFarsi(context) || Directionality.of(context) == TextDirection.rtl;
    final gutter = RivuletSpacing.gutterOf(context);
    final trailingInset =
        (pageHeaderTrailingInsetOf(context, showBackButton: rtlBack) - gutter)
            .clamp(0.0, double.infinity)
            .toDouble();
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: pageTopInsetOf(context)),
      child: Align(
        alignment: Alignment.topLeft,
        child: Padding(
          padding: EdgeInsets.only(
            top: pill.top,
            left: pill.right + RivuletSpacing.s16 - gutter,
            right: trailingInset,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: pill.height),
            child: Align(alignment: Alignment.centerLeft, child: text),
          ),
        ),
      ),
    );
  }
}

FocusNode? _firstFocusableDescendant(FocusNode node) {
  for (final child in node.traversalDescendants) {
    if (child is! FocusScopeNode &&
        child.canRequestFocus &&
        !child.skipTraversal &&
        child.context != null) {
      return child;
    }
  }
  return null;
}

FocusNode? _enclosingFocusableAncestor(
  FocusNode node, {
  required FocusNode stopAt,
}) {
  for (
    var parent = node.parent;
    parent != null && parent != stopAt;
    parent = parent.parent
  ) {
    if (parent is! FocusScopeNode &&
        parent.canRequestFocus &&
        !parent.skipTraversal &&
        parent.context != null) {
      return parent;
    }
  }
  return null;
}

bool _moveInnerHorizontal(
  FocusNode primary,
  TraversalDirection direction, {
  required FocusScopeNode scope,
}) {
  if (primary.focusInDirection(direction)) return true;
  if (direction == TraversalDirection.right) {
    final child = _firstFocusableDescendant(primary);
    if (child != null) {
      child.requestFocus();
      return true;
    }
  } else if (direction == TraversalDirection.left) {
    final ancestor = _enclosingFocusableAncestor(primary, stopAt: scope);
    if (ancestor != null) {
      ancestor.requestFocus();
      return true;
    }
  }
  return false;
}

/// Wraps a pane in its own [FocusScope] so horizontal keys try inner
/// traversal first (reaching trailing `BuyButton` / `stream-info` controls and
/// sibling chips) and jump across panes only when inner traversal returns
/// `false`. Returns [KeyEventResult.ignored] if the target pane has no
/// focusable control.
Widget _paneKey({
  required FocusScopeNode scope,
  required bool autofocusScope,
  required Widget child,
  LogicalKeyboardKey? crossPaneKey,
  bool Function()? onCrossPane,
  bool Function()? onArrowUp,
}) => Focus(
  canRequestFocus: false,
  skipTraversal: true,
  onKeyEvent: (_, event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final primary = FocusManager.instance.primaryFocus;
    if (primary == null) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.arrowLeft) {
      final direction = key == LogicalKeyboardKey.arrowRight
          ? TraversalDirection.right
          : TraversalDirection.left;
      if (_moveInnerHorizontal(primary, direction, scope: scope)) {
        return KeyEventResult.handled;
      }
      if (key == crossPaneKey && onCrossPane != null) {
        return onCrossPane()
            ? KeyEventResult.handled
            : KeyEventResult.ignored;
      }
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.arrowUp && onArrowUp != null) {
      if (primary.focusInDirection(TraversalDirection.up)) {
        return KeyEventResult.handled;
      }
      return onArrowUp() ? KeyEventResult.handled : KeyEventResult.ignored;
    }
    return KeyEventResult.ignored;
  },
  child: FocusScope(
    node: scope,
    autofocus: autofocusScope,
    child: child,
  ),
);

class _ProviderList extends StatelessWidget {
  const _ProviderList({
    required this.overMedia,
    required this.providers,
    required this.selectedId,
    required this.onSelected,
    required this.nodeFor,
    required this.insertLinkNode,
    required this.autofocusProvider,
    this.onInsertLink,
    this.onLogin,
  });

  final bool overMedia;
  final List<UiProviderOption> providers;
  final String? selectedId;
  final ValueChanged<String> onSelected;
  final FocusNode Function(String id) nodeFor;
  final FocusNode insertLinkNode;
  final bool autofocusProvider;

  /// Adds the final "Insert link…" row when set.
  final VoidCallback? onInsertLink;
  final ValueChanged<String>? onLogin;

  @override
  Widget build(BuildContext context) {
    final colors = RivuletTokens.of(context).colors;
    final caption = RivuletTokens.of(context).typeStyles.caption;
    final strings = AppStrings.of(context);
    final hasSelected =
        selectedId != null && providers.any((p) => p.id == selectedId);
    final rows = <Widget>[
      for (var i = 0; i < providers.length; i++)
        Builder(
          builder: (context) {
            final provider = providers[i];
            final failed =
                provider.state == UiProviderState.failed || provider.unreachable;
            final muted = provider.needsLogin || failed;
            final statusText = provider.needsLogin
                ? strings.providers_signedOut
                : provider.message ??
                      (provider.unreachable
                          ? strings.play_providerUnreachable
                          : null);
            final subtitleText = provider.subtitle;
            final descriptionText = switch ((subtitleText, statusText)) {
              (final sub?, final st?) when sub.isNotEmpty && st.isNotEmpty =>
                '$sub • $st',
              (final sub?, _) when sub.isNotEmpty => sub,
              (_, final st?) => st,
              _ => null,
            };
            return AppRow(
              key: ValueKey<String>('provider-row-${provider.id}'),
              label: provider.name,
              labelMaxLines: 1,
              muted: muted,
              descriptionWidget: descriptionText == null
                  ? null
                  : AppText(
                      descriptionText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: caption.copyWith(color: colors.textSecondary),
                    ),
              leading: failed
                  ? Icon(
                      PhosphorIconsRegular.warningCircle,
                      size: AdaptiveBehavior.sizesOf(context).iconGlyph,
                      color: provider.needsLogin
                          ? colors.textSecondary
                          : colors.danger,
                    )
                  : null,
              trailing: provider.state != UiProviderState.loading
                  ? (!provider.needsLogin || onLogin == null
                        ? null
                        : BuyButton(
                            key: ValueKey<String>(
                              'provider-login-${provider.id}',
                            ),
                            login: true,
                            onActivate: () => onLogin!(provider.id),
                          ))
                  : provider.progress != null
                  ? AppText(
                      formatPercent(context, provider.progress!),
                      key: const ValueKey<String>('provider-progress'),
                      style: caption,
                    )
                  : const OrbLoader.small(
                      key: ValueKey<String>('provider-loading'),
                      state: OrbState.searching,
                    ),
              selected: provider.id == selectedId,
              highlightSelected: true,
              autofocus:
                  autofocusProvider &&
                  (hasSelected ? provider.id == selectedId : i == 0),
              focusNode: nodeFor(provider.id),
              onActivate: () => onSelected(provider.id),
            );
          },
        ),
      if (onInsertLink != null)
        AppRow(
          key: const ValueKey<String>('provider-row-insert-link'),
          icon: PhosphorIconsRegular.link,
          label: AppStrings.of(context).play_insertLink,
          labelMaxLines: 1,
          autofocus: autofocusProvider && providers.isEmpty,
          focusNode: insertLinkNode,
          onActivate: onInsertLink,
        ),
    ];
    return ListView(
      key: const ValueKey<String>('play-source-providers'),
      children: <Widget>[AppRowGroup(overMedia: overMedia, children: rows)],
    );
  }
}

class _StreamPanel extends StatefulWidget {
  const _StreamPanel({
    required this.overMedia,
    required this.streams,
    required this.providerName,
    required this.onSelected,
    required this.onRetry,
    required this.onLogin,
    required this.onRefresh,
    required this.onOtherSources,
    required this.onBack,
    required this.firstFocusNode,
    required this.errorFocusNode,
    required this.autofocusFirstStream,
  });

  final bool overMedia;
  final UiStreamList streams;
  final String providerName;
  final ValueChanged<SourceSpec> onSelected;
  final VoidCallback? onRetry;
  final VoidCallback? onLogin;
  final VoidCallback? onRefresh;
  final VoidCallback? onOtherSources;
  final VoidCallback onBack;
  final FocusNode firstFocusNode;
  final FocusNode errorFocusNode;
  final bool autofocusFirstStream;

  @override
  State<_StreamPanel> createState() => _StreamPanelState();
}

enum _StreamSort { none, size, seeds }

class _StreamPanelState extends State<_StreamPanel> {
  _StreamSort _sort = _StreamSort.none;
  final Map<String, FocusNode> _streamNodes = <String, FocusNode>{};

  FocusNode _nodeForStream(SourceSpec spec) {
    final key = '${spec.kind.name}|${spec.uri}';
    return _streamNodes.putIfAbsent(
      key,
      () => FocusNode(debugLabel: 'play-source-stream-$key'),
    );
  }

  void _syncStreamNodes(List<SourceSpec> visible) {
    final active = <String>{
      for (final spec in visible) '${spec.kind.name}|${spec.uri}',
    };
    final stale = <String>[
      for (final key in _streamNodes.keys)
        if (!active.contains(key)) key,
    ];
    for (final key in stale) {
      _streamNodes.remove(key)?.dispose();
    }
  }

  @override
  void dispose() {
    for (final node in _streamNodes.values) {
      node.dispose();
    }
    _streamNodes.clear();
    super.dispose();
  }

  @override
  void didUpdateWidget(_StreamPanel old) {
    super.didUpdateWidget(old);
    if (old.providerName != widget.providerName) _sort = _StreamSort.none;
  }

  int? _seeders(SourceSpec spec) =>
      parseStreamDisplay(spec, providerName: widget.providerName).seeders;

  /// Default keeps the provider's order; Size and Seeds list the biggest
  /// first, streams without the value last.
  List<SourceSpec> _sorted(List<SourceSpec> streams) {
    if (_sort == _StreamSort.none) return streams;
    int? key(SourceSpec spec) =>
        _sort == _StreamSort.size ? spec.expectedBytes : _seeders(spec);
    final indexed = streams.indexed.toList()
      ..sort((a, b) {
        final x = key(a.$2), y = key(b.$2);
        if (x == null && y == null) return a.$1.compareTo(b.$1);
        if (x == null) return 1;
        if (y == null) return -1;
        final byValue = y.compareTo(x);
        return byValue != 0 ? byValue : a.$1.compareTo(b.$1);
      });
    return [for (final entry in indexed) entry.$2];
  }

  Future<void> _pickSort(bool hasSeeders) async {
    final picked = await showChoiceDialog<_StreamSort>(
      context,
      title: AppStrings.of(context).play_sortStreams,
      current: _sort,
      options: <Choice<_StreamSort>>[
        (value: _StreamSort.none, label: AppStrings.of(context).common_default),
        (value: _StreamSort.size, label: AppStrings.of(context).play_sortSize),
        if (hasSeeders)
          (
            value: _StreamSort.seeds,
            label: AppStrings.of(context).play_sortSeeds,
          ),
      ],
    );
    if (picked != null && mounted) setState(() => _sort = picked);
  }

  Widget _sortControl(bool hasSeeders) {
    final label = switch (_sort) {
      _StreamSort.none => AppStrings.of(context).common_default,
      _StreamSort.size => AppStrings.of(context).play_sortSize,
      _StreamSort.seeds => AppStrings.of(context).play_sortSeeds,
    };
    return AppChip(
      key: const ValueKey<String>('stream-sort'),
      icon: PhosphorIconsRegular.sortAscending,
      label: AppStrings.of(context).filter_sortBy(label),
      onActivate: () => _pickSort(hasSeeders),
    );
  }

  Widget _readyTimed(List<SourceSpec> all) {
    if (all.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => InputTiming.flowMark('sources', 'first_list'));
    }
    return _ready(all);
  }

  Widget _ready(List<SourceSpec> all) {
    final (health, loadingMore) = switch (widget.streams) {
      UiStreamListReady(:final health, :final loadingMore) => (
        health,
        loadingMore,
      ),
      _ => (const <String, StreamHealth>{}, false),
    };
    final collapsed = collapseHls(all);
    final visible = _sorted(collapsed);
    _syncStreamNodes(visible);
    final hasSeeders = collapsed.any((spec) => _seeders(spec) != null);
    final best = bestStream(collapsed, providerName: widget.providerName);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (collapsed.length > 1 ||
            widget.onRefresh != null ||
            widget.onOtherSources != null) ...<Widget>[
          Wrap(
            spacing: RivuletSpacing.s8,
            children: <Widget>[
              if (widget.onOtherSources case final other?)
                _otherSources(context, other),
              if (collapsed.length > 1) _sortControl(hasSeeders),
              if (widget.onRefresh case final refresh?)
                AppChip(
                  key: const ValueKey<String>('stream-refresh'),
                  icon: PhosphorIconsRegular.arrowClockwise,
                  label: AppStrings.of(context).play_refresh,
                  onActivate: refresh,
                ),
            ],
          ),
          const SizedBox(height: RivuletSpacing.s8),
        ],
        Expanded(
          child: ListView(
            key: const ValueKey<String>('play-source-streams'),
            children: <Widget>[
              AppRowGroup(
                overMedia: widget.overMedia,
                children: <Widget>[
                  if (best != null)
                    AppRow(
                      key: const ValueKey<String>('stream-play-best'),
                      icon: PhosphorIconsRegular.play,
                      label: AppStrings.of(context).play_best,
                      caret: true,
                      autofocus: widget.autofocusFirstStream,
                      focusNode: widget.firstFocusNode,
                      onActivate: () => widget.onSelected(best),
                    ),
                  for (var i = 0; i < visible.length; i++)
                    _StreamRow(
                      key: ValueKey<String>('stream-row-$i'),
                      spec: visible[i],
                      health: health[visible[i].uri.toString()],
                      providerName: widget.providerName,
                      autofocus:
                          widget.autofocusFirstStream &&
                          best == null &&
                          i == 0,
                      focusNode: best == null && i == 0
                          ? widget.firstFocusNode
                          : _nodeForStream(visible[i]),
                      onTap: () => widget.onSelected(visible[i]),
                    ),
                ],
              ),
              if (loadingMore)
                ExcludeFocus(
                  child: Padding(
                    key: const ValueKey<String>('play-source-loading-more'),
                    padding: const EdgeInsets.symmetric(
                      vertical: RivuletSpacing.s12,
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: <Widget>[
                        const OrbLoader.small(state: OrbState.searching),
                        const SizedBox(width: RivuletSpacing.s8),
                        AppText(
                          AppStrings.of(context).play_finding,
                          style: RivuletTokens.of(context).typeStyles.caption
                              .copyWith(
                                color: RivuletTokens.of(
                                  context,
                                ).colors.textSecondary,
                              ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _otherSources(BuildContext context, VoidCallback onActivate) =>
      AppChip(
        key: const ValueKey<String>('stream-other-sources'),
        icon: PhosphorIconsRegular.listBullets,
        label: AppStrings.of(context).play_otherSources,
        onActivate: onActivate,
      );

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final body = tokens.typeStyles.body.copyWith(
      color: tokens.colors.textSecondary,
    );
    final panel = switch (widget.streams) {
      UiStreamListNone() => Padding(
        padding: const EdgeInsets.symmetric(vertical: RivuletSpacing.s16),
        child: AppText(
          key: const ValueKey<String>('play-source-pick-provider'),
          AppStrings.of(context).play_pickProvider,
          style: body,
        ),
      ),
      UiStreamListLoading(:final progress) => Center(
        child: Column(
          key: const ValueKey<String>('play-source-loading'),
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const OrbLoader.medium(state: OrbState.searching),
            const SizedBox(height: RivuletSpacing.s16),
            AppText(AppStrings.of(context).play_finding, style: body),
            if (progress != null) ...<Widget>[
              const SizedBox(height: RivuletSpacing.s16),
              SizedBox(
                width: 240,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(RivuletRadius.full),
                  child: LinearProgressIndicator(
                    key: const ValueKey<String>('play-source-progress'),
                    value: progress,
                    minHeight: 6,
                    color: tokens.colors.accent,
                    backgroundColor: tokens.colors.textSecondary.withValues(
                      alpha: 0.2,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: RivuletSpacing.s8),
              AppText(formatPercent(context, progress), style: body),
            ],
          ],
        ),
      ),
      UiStreamListFailed(:final message, :final needsLogin) => Focus(
        focusNode: widget.errorFocusNode,
        canRequestFocus: false,
        skipTraversal: true,
        child: ErrorView(
          key: const ValueKey<String>('play-source-failed'),
          failure: UnexpectedFailure(cause: message),
          message: message,
          showDetails: false,
          title: needsLogin && widget.onLogin != null
              ? AppStrings.of(context).providers_loginRequired
              : null,
          primaryLabel: needsLogin && widget.onLogin != null
              ? AppStrings.of(context).providers_login
              : null,
          onRetry: needsLogin && widget.onLogin != null
              ? widget.onLogin
              : widget.onRetry,
          onBack: widget.onBack,
          fullScreen: false,
        ),
      ),
      UiStreamListReady(:final streams) => _readyTimed(streams),
    };
    if (widget.onOtherSources case final other?
        when widget.streams is UiStreamListLoading ||
            widget.streams is UiStreamListFailed) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _otherSources(context, other),
          Expanded(child: panel),
        ],
      );
    }
    return panel;
  }
}

/// One stream: quality badges, the name, size and seeds, then a caret. The
/// info button beside it shows the file name.
class _StreamRow extends StatelessWidget {
  const _StreamRow({
    required this.spec,
    required this.providerName,
    required this.autofocus,
    required this.onTap,
    this.health,
    this.focusNode,
    super.key,
  });

  final SourceSpec spec;
  final StreamHealth? health;
  final String providerName;
  final bool autofocus;
  final VoidCallback onTap;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final colors = tokens.colors;
    final caption = tokens.typeStyles.caption;
    final display = parseStreamDisplay(
      spec,
      providerName: providerName,
      torrentName: AppStrings.of(context).play_torrent,
    );
    final infoLabel = display.release
        ? AppStrings.of(context).play_infoRelease
        : AppStrings.of(context).play_infoFileName;
    final size = spec.expectedBytes == null
        ? null
        : formatFileSize(context, spec.expectedBytes!, decimalBytes: true);
    final isPhone = AdaptiveBehavior.formFactorOf(context) == FormFactor.phone;
    final fa = isFarsi(context);
    final badgeMetrics = _badgeMetrics(isPhone: isPhone, fa: fa);
    return AppRow(
      label: display.name,
      labelMaxLines: 1,
      description: health == null ? size : null,
      // The check mark sits on the description line: the trailing side has no
      // spare width on a phone.
      descriptionWidget: health == null
          ? null
          : Wrap(
              spacing: RivuletSpacing.s8,
              children: <Widget>[
                if (size != null)
                  AppText(
                    size,
                    style: caption.copyWith(color: colors.textSecondary),
                  ),
                AppText(
                  switch (health!) {
                    StreamHealth.checking =>
                      AppStrings.of(context).play_linkChecking,
                    StreamHealth.works => AppStrings.of(context).play_linkWorks,
                    StreamHealth.dead => AppStrings.of(context).play_linkDead,
                  },
                  key: ValueKey<String>('stream-health-${health!.name}'),
                  style: caption.copyWith(
                    color: switch (health!) {
                      StreamHealth.checking => colors.textTertiary,
                      StreamHealth.works => colors.success,
                      StreamHealth.dead => colors.danger,
                    },
                  ),
                ),
              ],
            ),
      caret: true,
      autofocus: autofocus,
      focusNode: focusNode,
      onActivate: onTap,
      // Keep badges at a legible, fixed size and let them flow into up to 2
      // rows inside the existing row height (40 desktop/TV, 48 phone).
      leading: display.badges.isEmpty
          ? null
          : Flexible(
              flex: 2,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: badgeMetrics.maxTwoRowHeight,
                ),
                child: ClipRect(
                  child: Wrap(
                    key: const ValueKey<String>('stream-badges-wrap'),
                    spacing: RivuletSpacing.s4,
                    runSpacing: badgeMetrics.runSpacing,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      for (final badge in display.badges)
                        _QualityBadge(badge, metrics: badgeMetrics),
                    ],
                  ),
                ),
              ),
            ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (display.seeders != null)
            Semantics(
              label: AppStrings.of(context).play_seeders(
                display.seeders!,
                formatCount(context, display.seeders!),
              ),
              excludeSemantics: true,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(
                    PhosphorIconsRegular.arrowDown,
                    size: caption.fontSize,
                    color: colors.success,
                  ),
                  AppText(
                    formatCount(context, display.seeders!),
                    style: caption.copyWith(color: colors.success),
                  ),
                ],
              ),
            ),
          if (display.seeders != null) const SizedBox(width: RivuletSpacing.s8),
          AppIconButton(
            key: const ValueKey<String>('stream-info'),
            icon: PhosphorIconsRegular.info,
            semanticLabel: infoLabel,
            onActivate: () => showAppDialog<void>(
              context: context,
              builder: (_) => ChoiceDialogShell(
                title: infoLabel,
                child: SelectableText(
                  display.fileName,
                  style: tokens.typeStyles.body,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

typedef _BadgeMetrics = ({
  double fontSize,
  double lineHeight,
  double verticalPadding,
  double runSpacing,
  double maxTwoRowHeight,
});

_BadgeMetrics _badgeMetrics({required bool isPhone, required bool fa}) {
  final fontSize = isPhone
      ? (fa ? 11.5 : 12.0)
      : (fa ? 11.0 : 11.5);
  final lineHeight = fa ? (isPhone ? 1.35 : 1.3) : 1.2;
  final verticalPadding = isPhone ? 3.0 : 2.0;
  final runSpacing = isPhone ? 3.0 : 2.0;
  final rowHeight = fontSize * lineHeight + verticalPadding * 2;
  return (
    fontSize: fontSize,
    lineHeight: lineHeight,
    verticalPadding: verticalPadding,
    runSpacing: runSpacing,
    maxTwoRowHeight: rowHeight * 2 + runSpacing,
  );
}

/// One spec badge: a small non-interactive chip (`tintFill`, `caption` 600).
/// Captions are the closed-caption glyph, everything else is its standard
/// mark ("4K", "HDR", "DV", ...).
class _QualityBadge extends StatelessWidget {
  const _QualityBadge(this.text, {required this.metrics});

  final String text;
  final _BadgeMetrics metrics;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final caption = tokens.typeStyles.caption;
    final glyphSize = metrics.fontSize * metrics.lineHeight;
    return TintedSurface(
      radius: RivuletRadius.xs,
      padding: EdgeInsets.symmetric(
        horizontal: 6,
        vertical: metrics.verticalPadding,
      ),
      child: text == 'CC'
          ? Icon(
              PhosphorIconsRegular.closedCaptioning,
              key: const ValueKey<String>('badge-cc'),
              size: glyphSize,
              color: tokens.colors.textPrimary,
            )
          : AppText(
              switch (text) {
                'Dubbed' => AppStrings.of(context).play_badgeDubbed,
                'HardSub' => AppStrings.of(context).play_badgeHardSub,
                'SoftSub' => AppStrings.of(context).play_badgeSoftSub,
                'Original' => AppStrings.of(context).play_badgeOriginal,
                'Audio' => AppStrings.of(context).play_badgeAudio,
                'Persian Sub' => AppStrings.of(context).play_badgePersianSub,
                'Fast' => AppStrings.of(context).play_badgeFast,
                _ => text,
              },
              maxLines: 1,
              softWrap: false,
              style: caption.copyWith(
                fontSize: metrics.fontSize,
                height: metrics.lineHeight,
                fontWeight: FontWeight.w600,
                color: tokens.colors.textPrimary,
              ),
            ),
    );
  }
}
