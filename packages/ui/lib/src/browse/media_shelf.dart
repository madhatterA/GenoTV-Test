import '../components/app_toast.dart';
import '../l10n_gen/app_strings.dart';
import '../platform/app_haptics.dart';

import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart'
    show KeyDownEvent, KeyUpEvent, LogicalKeyboardKey;

import '../focus/focus_memory.dart';
import '../focus/focusable_action.dart';
import '../focus/focusable_card.dart';
import '../focus/row_focus_policy.dart';
import '../l10n/app_text.dart';
import '../platform/adaptive_behavior.dart';
import '../platform/form_factor.dart';
import '../theme/rivulet_tokens.dart';
import 'continue_card.dart';
import 'media_actions.dart';
import 'media_context_menu.dart';
import 'media_row.dart' show RowMetrics, rowHeaderHeight;
import 'poster_card.dart';

import 'package:phosphor_flutter/phosphor_flutter.dart';

/// Fixed-pitch shelf row of title cards (DESIGN_SPEC §8.1, §9.5). Owns its
/// own horizontal [ScrollController] and an id-keyed [FocusNode] map so
/// append/removal never recreates a surviving item's focus or scroll
/// position. Card size, gap and gutter come from [RowMetrics].
class MediaShelf extends StatefulWidget {
  const MediaShelf({
    required this.title,
    required this.items,
    required this.memory,
    required this.onFocused,
    this.onHovered,
    this.isContinueRow = false,
    this.surfaceId,
    this.progress = const <String, PlaybackProgress>{},
    this.watched = const <String>{},
    this.unwatchedCounts = const <String, int>{},
    this.onItemTap,
    this.onLoadMore,
    this.onRemove,
    this.onUndoRemove,
    this.autofocus = true,
    this.firstFocusNode,
    this.keyPrefix,
    this.enableHero = true,
    super.key,
  });

  /// Enables unique surface-scoped Hero tags (`'$_surfaceId:${item.id}'`) on
  /// non-TV surfaces with animations enabled.
  final bool enableHero;

  /// Names each card's contract key `<keyPrefix>-item-<i>`; none without it.
  final String? keyPrefix;

  final String title;
  final List<MediaItem> items;
  final FocusMemory memory;
  final ValueChanged<MediaItem> onFocused;
  final ValueChanged<MediaItem>? onHovered;

  /// Whether this row grabs keyboard focus on mount. A page with several
  /// shelves stacked (e.g. search's grouped results — Rivulet's `searchGrid`
  /// sections use this same row layout, `PlexHomeViewController.swift:2112`)
  /// sets this `false` on every row but the first.
  final bool autofocus;

  /// External [FocusNode] for the row's first tile, so a caller elsewhere on
  /// the page (a search field's arrow-down handoff) can target it directly
  /// — same contract as `MediaGrid.firstFocusNode`.
  final FocusNode? firstFocusNode;

  /// Continue Watching uses [ContinueCard] (16:9) and its pitch; every other
  /// shelf uses [PosterCard] (2:3) and the poster pitch.
  final bool isContinueRow;

  /// Focus-memory surface key. Defaults to [title] (matches `MediaRow`'s
  /// existing convention).
  final String? surfaceId;
  final Map<String, PlaybackProgress> progress;
  final Set<String> watched;
  final Map<String, int> unwatchedCounts;

  /// Select / tap / physical Play-Pause on the focused tile.
  final ValueChanged<MediaItem>? onItemTap;

  /// Fired at most once per distinct item count, the first time focus or
  /// scroll lands within the final five loaded items (phase step 6).
  final VoidCallback? onLoadMore;

  /// Continue Watching removal. Optimistic: the tile disappears
  /// immediately; a `false`/thrown result restores it at its original
  /// index and refocuses it (phase step 5).
  final Future<bool> Function(MediaItem item)? onRemove;

  /// Re-saves a removed item's progress. The toast offers Undo only when this
  /// is given, because an Undo that restored just the card would not persist.
  final Future<bool> Function(MediaItem item)? onUndoRemove;

  @override
  State<MediaShelf> createState() => _MediaShelfState();
}

class _MediaShelfState extends State<MediaShelf> {
  late List<MediaItem> _items = List<MediaItem>.of(widget.items);
  final Map<String, FocusNode> _focusNodes = <String, FocusNode>{};
  late final RowFocusPolicy _policy = RowFocusPolicy(
    _items.map((i) => i.id).toList(),
  );
  final ScrollController _scroll = ScrollController();
  int? _paginatedAtCount;
  RowMetrics? _metrics;
  String? _pendingFocusId;

  String get _surfaceId => widget.surfaceId ?? widget.title;

  @override
  void didUpdateWidget(MediaShelf old) {
    super.didUpdateWidget(old);
    if (widget.items == old.items) return;
    setState(() {
      _items = List<MediaItem>.of(widget.items);
      _policy.updateItems(_items.map((i) => i.id).toList());
      _focusNodes.removeWhere((id, node) {
        final stillPresent = _items.any((item) => item.id == id);
        if (!stillPresent) node.dispose();
        return !stillPresent;
      });
      if (_pendingFocusId != null &&
          !_items.any((item) => item.id == _pendingFocusId)) {
        _pendingFocusId = null;
      }
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    for (final node in _focusNodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  FocusNode _focusNodeFor(String id) {
    if (widget.firstFocusNode != null &&
        _items.isNotEmpty &&
        id == _items.first.id) {
      return widget.firstFocusNode!;
    }
    return _focusNodes.putIfAbsent(id, () => FocusNode(debugLabel: id));
  }

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final metrics = RowMetrics.of(context, continueRow: widget.isContinueRow);
    _metrics = metrics;
    // An empty title means the caller renders its own heading above the
    // shelf (search's grouped results, which need the heading excluded
    // from focus traversal in a way this row's own title never is) —
    // the shelf then contributes no header band of its own.
    final showHeader = widget.title.isNotEmpty;
    final header = showHeader ? rowHeaderHeight(context) : 0.0;
    return Focus(
      canRequestFocus: false,
      onKeyEvent: _onKeyEvent,
      onFocusChange: (focused) {
        if (focused &&
            focusRingVisibleFor(AdaptiveBehavior.of(context).inputMode)) {
          FocusableCard.revealSection(context);
        }
      },
      child: SizedBox(
        height: (showHeader ? header + RivuletSpacing.s12 : 0) + metrics.height,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (showHeader) ...<Widget>[
              SizedBox(
                height: header,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: metrics.gutter),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: AppText(
                      widget.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: tokens.typeStyles.headline,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: RivuletSpacing.s12),
            ],
            Expanded(
              child: Stack(
                clipBehavior: Clip.none,
                children: <Widget>[
                  Positioned(
                    top: -FocusableCard.glowInset,
                    bottom: -FocusableCard.glowInset,
                    left: 0,
                    right: 0,
                    child: ListView.builder(
                      controller: _scroll,
                      scrollDirection: Axis.horizontal,
                      itemCount: _items.length,
                      itemExtent: metrics.pitch,
                      scrollCacheExtent: ScrollCacheExtent.pixels(
                        metrics.pitch,
                      ),
                      padding: EdgeInsets.symmetric(
                        horizontal: metrics.gutter,
                        vertical: FocusableCard.glowInset,
                      ),
                      // Keyed reconciliation: an item removed from the middle
                      // moves its surviving neighbors' Elements (and their
                      // FocusableCard state) by key instead of by position,
                      // so an unrelated removal never disposes/recreates a
                      // surviving tile's focus.
                      findChildIndexCallback: (key) {
                        final id = (key as _TileKey).id;
                        final index = _items.indexWhere(
                          (item) => item.id == id,
                        );
                        return index == -1 ? null : index;
                      },
                      itemBuilder: (context, index) =>
                          _tile(context, _items[index], index, metrics),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tile(
    BuildContext context,
    MediaItem item,
    int index,
    RowMetrics metrics,
  ) {
    return Padding(
      // Distinct key type from `FocusableCard`'s own internal
      // `ValueKey<String>(itemId)` (on its GestureDetector), so `find.byKey`
      // in tests can address one or the other unambiguously.
      key: _TileKey(item.id),
      padding: EdgeInsets.only(right: metrics.gap),
      child: Align(
        alignment: Alignment.topLeft,
        child: GestureDetector(
          onLongPress: () => _openContextMenu(context, item, null),
          child: FocusableCard(
            surfaceId: _surfaceId,
            itemId: item.id,
            memory: widget.memory,
            focusNode: _focusNodeFor(item.id),
            autofocus: widget.autofocus && index == 0,
            revealAncestors:
                !(AdaptiveBehavior.formFactorOf(context) == FormFactor.tv),
            focusKey: widget.keyPrefix == null
                ? null
                : ValueKey<String>('${widget.keyPrefix}-item-$index'),
            onSecondaryTap: (point) => _openContextMenu(context, item, point),
            semanticLabel: item.title,
            width: metrics.width,
            height: metrics.height,
            onFixedFocus:
                (AdaptiveBehavior.formFactorOf(context) == FormFactor.tv)
                ? () => _fixFocus(item.id, metrics.pitch)
                : null,
            onFocused: () => _handleFocus(item),
            onHovered: widget.onHovered == null
                ? null
                : (hovered) {
                    if (hovered) widget.onHovered!(item);
                  },
            onTap: () => widget.onItemTap?.call(item),
            child: widget.isContinueRow
                ? ContinueCard(
                    item: item,
                    progress: widget.progress[item.id],
                    heroTag: widget.enableHero
                        ? '$_surfaceId:${item.id}'
                        : null,
                  )
                : PosterCard(
                    item: item,
                    progress: widget.progress[item.id],
                    watched: widget.watched.contains(item.id),
                    unwatchedCount: widget.unwatchedCounts[item.id],
                    heroTag: widget.enableHero
                        ? '$_surfaceId:${item.id}'
                        : null,
                  ),
          ),
        ),
      ),
    );
  }

  /// TV fixed-focus (DESIGN_SPEC §6.4 rule 8): the focused tile goes to the
  /// row's first slot, `fast`/easeOut; the end of the row clamps.
  void _fixFocus(String id, double pitch) {
    if (!_scroll.hasClients) return;
    final policy = RowFocusPolicy(_items.map((i) => i.id).toList())..select(id);
    scrollPositionTo(
      _scroll.position,
      policy
          .targetScrollOffset(pitch)
          .clamp(0.0, _scroll.position.maxScrollExtent),
      duration: effectiveDuration(context, RivuletMotion.fast),
      curve: RivuletMotion.easeOut,
    );
  }

  void _handleFocus(MediaItem item) {
    // A tile mid-removal can still report a stray focus-change notification
    // as its FocusNode detaches from the tree (`_removeOptimistically`
    // already dropped it from `_items`/`_policy`); ignore it rather than
    // asserting on a stale id.
    if (!_items.any((i) => i.id == item.id)) return;
    _policy.select(item.id);
    widget.onFocused(item);
    final index = _items.indexWhere((i) => i.id == item.id);
    if (widget.onLoadMore != null &&
        _items.isNotEmpty &&
        index >= _items.length - 5 &&
        _paginatedAtCount != _items.length) {
      _paginatedAtCount = _items.length;
      widget.onLoadMore!();
    }
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.mediaPlayPause) {
      if (event is! KeyDownEvent) return KeyEventResult.ignored;
      final id = _policy.selectedId;
      final item = id == null
          ? null
          : _items.firstWhere((i) => i.id == id, orElse: () => _items.first);
      if (item == null) return KeyEventResult.ignored;
      widget.onItemTap?.call(item);
      return KeyEventResult.handled;
    }
    // TV directional movement steps exactly one item pitch at a time
    // (phase step 1) via `RowFocusPolicy.moveFocus` rather than any
    // geometric scroll math; handle KeyRepeatEvent for hold-to-scroll.
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final forward =
        event.logicalKey ==
        (rtl ? LogicalKeyboardKey.arrowLeft : LogicalKeyboardKey.arrowRight);
    final backward =
        event.logicalKey ==
        (rtl ? LogicalKeyboardKey.arrowRight : LogicalKeyboardKey.arrowLeft);
    if (!forward && !backward) return KeyEventResult.ignored;
    if (!_policy.moveFocus(forward)) return KeyEventResult.ignored;
    final nextId = _policy.selectedId;
    if (nextId == null) return KeyEventResult.ignored;
    final nextNode = _focusNodeFor(nextId);
    if (nextNode.context != null && nextNode.canRequestFocus) {
      _pendingFocusId = null;
      nextNode.requestFocus();
    } else {
      _pendingFocusId = nextId;
      _scrollToAndFocus(nextId);
    }
    return KeyEventResult.handled;
  }

  void _scrollToAndFocus(String id) {
    final metrics = _metrics;
    if (metrics == null || !_scroll.hasClients) return;
    final index = _items.indexWhere((i) => i.id == id);
    if (index < 0) return;
    final target = (index * metrics.pitch).clamp(
      0.0,
      _scroll.position.maxScrollExtent,
    );
    _scroll.jumpTo(target);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _pendingFocusId != id) return;
      _pendingFocusId = null;
      final node = _focusNodeFor(id);
      if (node.context != null && node.canRequestFocus) {
        node.requestFocus();
      }
    });
  }

  Future<void> _openContextMenu(
    BuildContext context,
    MediaItem item,
    Offset? anchor,
  ) {
    final strings = AppStrings.of(context);
    AppHaptics.light(context);
    return showMediaActionsMenu(
      context,
      item,
      onDetails: widget.onItemTap,
      progress: widget.progress[item.id],
      anchor: anchor,
      returnFocusTo: _focusNodeFor(item.id),
      extra: <MediaContextAction>[
        if (widget.isContinueRow && widget.onRemove != null)
          MediaContextAction(
            label: strings.shelf_removeContinue,
            icon: PhosphorIconsRegular.x,
            onSelected: () => _removeOptimistically(item),
          ),
      ],
    );
  }

  Future<void> _removeOptimistically(MediaItem item) async {
    final index = _items.indexWhere((i) => i.id == item.id);
    if (index == -1) return;
    final strings = AppStrings.of(context);
    setState(() {
      _items.removeAt(index);
      _policy.updateItems(_items.map((i) => i.id).toList());
    });
    try {
      final succeeded = await widget.onRemove!(item);
      if (!mounted) return;
      if (!succeeded) {
        _restore(item, index);
        _toastSaveFailed(strings);
        return;
      }
      showAppToast(
        context,
        PhosphorIconsRegular.x,
        strings.toast_removedContinue,
        actionLabel: widget.onUndoRemove == null ? null : strings.toast_undo,
        onAction: widget.onUndoRemove == null
            ? null
            : () => _undoRemove(item, index),
      );
    } catch (_) {
      if (mounted) {
        _restore(item, index);
        _toastSaveFailed(strings);
      }
      rethrow;
    }
  }

  void _toastSaveFailed(AppStrings strings) => showAppToast(
    context,
    PhosphorIconsRegular.warning,
    strings.toast_saveFailed,
  );

  // Puts the card back at its old index, once, and only if it was re-saved.
  Future<void> _undoRemove(MediaItem item, int index) async {
    if (_items.any((i) => i.id == item.id)) return;
    final strings = AppStrings.of(context);
    bool ok;
    try {
      ok = await widget.onUndoRemove!(item);
    } on Object {
      ok = false;
    }
    if (!mounted) return;
    if (!ok) return _toastSaveFailed(strings);
    if (!_items.any((i) => i.id == item.id)) _restore(item, index);
  }

  void _restore(MediaItem item, int index) {
    setState(() => _items.insert(index.clamp(0, _items.length), item));
    _policy.updateItems(_items.map((i) => i.id).toList());
    _focusNodeFor(item.id).requestFocus();
  }
}

class _TileKey extends LocalKey {
  const _TileKey(this.id);

  final String id;

  @override
  bool operator ==(Object other) => other is _TileKey && other.id == id;

  @override
  int get hashCode => id.hashCode;
}
