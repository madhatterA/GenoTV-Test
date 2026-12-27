import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../components/ambient_background.dart';
import '../focus/focus_memory.dart';
import '../l10n/app_text.dart' show isFarsi;
import '../navigation/page_entry_focus.dart';
import '../navigation/page_back_button.dart';
import '../platform/adaptive_behavior.dart';
import '../theme/rivulet_tokens.dart';
import 'detail_hero.dart';
import 'detail_skeleton.dart';
import 'detail_sections.dart';
import 'movie_detail_presentation.dart';

/// Movie detail (DESIGN_SPEC §8.5): the [DetailHero], then the People,
/// "More like this" and other sections, in one scroll.
///
/// Scroll position is kept across rebuilds via [PageStorageKey] (Flutter's
/// standard mechanism: "PageStorageKey persists the widget state in storage
/// after the widget is destroyed and restores state when recreated" —
/// flutter/website `ui/adaptive-responsive/best-practices.md`, Context7
/// `/flutter/website`), keyed by item id so a different item gets a fresh
/// scroll position while the same item's re-render (e.g. a playback-return
/// refresh) keeps it.
///
/// Playback-return refresh (step 5): this widget is a single [StatefulWidget]
/// whose focus nodes and [FocusMemory] live in [State] — feeding it an
/// updated [MovieDetailPresentation] (same item id, new progress/watch
/// flags) only runs `build` again; it never remounts the page or moves
/// focus, because nothing here is keyed by presentation content.
class MovieDetailScreen extends StatefulWidget {
  const MovieDetailScreen({
    required this.presentation,
    this.onPlay,
    this.onToggleWatched,
    this.onToggleWatchlist,
    this.onInfo,
    this.onCollectionTap,
    this.onRelatedTap,
    this.onTrailerTap,
    this.onLinkTap,
    this.onTagTap,
    this.onCastTap,
    this.loading = false,
    this.heroTag,
    super.key,
  });

  final MovieDetailPresentation presentation;

  /// Optional unique route-scoped Hero tag for non-TV poster transitions.
  final String? heroTag;

  /// Null disables/dims/unfocuses the Play action (step 3).
  final VoidCallback? onPlay;
  final VoidCallback? onToggleWatched;
  final VoidCallback? onToggleWatchlist;
  final VoidCallback? onInfo;
  final ValueChanged<MediaItem>? onCollectionTap;
  final ValueChanged<MediaItem>? onRelatedTap;
  final ValueChanged<MediaItem>? onTrailerTap;
  final ValueChanged<DetailLink>? onLinkTap;
  final ValueChanged<String>? onTagTap;
  final ValueChanged<CastMember>? onCastTap;

  /// True while the details are still on their way: bones instead of text,
  /// the card's title and year stay (SPEED_PLAN P5). The caller passes a null
  /// [onPlay] meanwhile.
  final bool loading;

  @override
  State<MovieDetailScreen> createState() => MovieDetailScreenState();
}

/// Public so tests can assert the *same* [State] instance survives a
/// presentation update (proof the page was not recreated).
class MovieDetailScreenState extends State<MovieDetailScreen> {
  final FocusMemory _memory = FocusMemory();
  final ScrollController _scroll = ScrollController();
  final FocusNode _playFocusNode = FocusNode(debugLabel: 'detail-play');
  final FocusNode _scrollScopeNode = FocusNode(
    debugLabel: 'detail-scroll-scope',
    canRequestFocus: false,
    skipTraversal: true,
  );

  /// Recorded by [_handlePlay] right before opening the player — step 5:
  /// "records item ID and current focus".
  String? recordedItemId;
  FocusNode? recordedFocusNode;

  PageEntry? _entry;

  @override
  void initState() {
    super.initState();
    _entry = PageEntryFocus.register(context, _playFocusNode);
  }

  @override
  void didUpdateWidget(MovieDetailScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.loading && !widget.loading) {
      focusPlayIfNoFocus(_playFocusNode);
    }
  }

  @override
  void dispose() {
    _entry?.release(_playFocusNode);
    _scroll.dispose();
    _scrollScopeNode.dispose();
    _playFocusNode.dispose();
    super.dispose();
  }

  bool _hasScrollableNeighbor(
    FocusNode primary,
    TraversalDirection direction,
  ) {
    final rect = primary.rect;
    for (final candidate in _scrollScopeNode.traversalDescendants) {
      if (candidate == primary ||
          !candidate.canRequestFocus ||
          candidate.skipTraversal) {
        continue;
      }
      final cRect = candidate.rect;
      if (cRect.isEmpty) continue;
      if (direction == TraversalDirection.down &&
          cRect.center.dy > rect.bottom - 1) {
        return true;
      }
      if (direction == TraversalDirection.up &&
          cRect.center.dy < rect.top + 1) {
        return true;
      }
    }
    return false;
  }

  KeyEventResult _onScrollKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final direction = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowDown => TraversalDirection.down,
      LogicalKeyboardKey.arrowUp => TraversalDirection.up,
      _ => null,
    };
    if (direction == null || !_scroll.hasClients) {
      return KeyEventResult.ignored;
    }
    final primary = FocusManager.instance.primaryFocus;
    if (primary == null) return KeyEventResult.ignored;
    if (_hasScrollableNeighbor(primary, direction)) {
      return KeyEventResult.ignored;
    }
    final pos = _scroll.position;
    final step = (pos.viewportDimension * 0.35).clamp(120.0, 320.0);
    final delta = direction == TraversalDirection.down ? step : -step;
    final target = (pos.pixels + delta).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if ((target - pos.pixels).abs() < 1.0) {
      return KeyEventResult.ignored;
    }
    scrollPositionTo(
      pos,
      target,
      duration: effectiveDuration(context, RivuletMotion.fast),
      curve: RivuletMotion.easeOut,
    );
    return KeyEventResult.handled;
  }

  void _handlePlay() {
    recordedItemId = widget.presentation.item.id;
    recordedFocusNode = FocusManager.instance.primaryFocus;
    widget.onPlay!();
  }

  @override
  Widget build(BuildContext context) {
    final presentation = widget.presentation;
    final trailer = presentation.trailers.firstOrNull;
    final formFactor = AdaptiveBehavior.formFactorOf(context);

    return PopOnEscape(
      child: AmbientBackground(
        key: const ValueKey<String>('detail-page'),
        child: Stack(
          children: <Widget>[
            Positioned.fill(
              child: DetailSkeleton(
                loading: widget.loading,
                child: Focus(
                  focusNode: _scrollScopeNode,
                  canRequestFocus: false,
                  skipTraversal: true,
                  includeSemantics: false,
                  onKeyEvent: _onScrollKey,
                  child: CustomScrollView(
                    key: PageStorageKey<String>(
                      'detail-scroll-${presentation.item.id}',
                    ),
                    controller: _scroll,
                    slivers: <Widget>[
                    SliverToBoxAdapter(
                      child: DetailHero(
                        presentation: presentation,
                        heroTag: widget.heroTag,
                        playFocusNode: _playFocusNode,
                        onPlay: widget.onPlay == null ? null : _handlePlay,
                        onTrailer:
                            trailer == null || widget.onTrailerTap == null
                            ? null
                            : () => widget.onTrailerTap!(trailer),
                        onLinkTap: widget.onLinkTap,
                      ),
                    ),
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.only(
                          top: RivuletSpacing.rowGap(formFactor),
                          bottom: RivuletSpacing.s48,
                        ),
                        child: DetailSections(
                          presentation: presentation,
                          memory: _memory,
                          onCollectionTap: widget.onCollectionTap,
                          onRelatedTap: widget.onRelatedTap,
                          onTrailerTap: widget.onTrailerTap,
                          onLinkTap: widget.onLinkTap,
                          onTagTap: widget.onTagTap,
                          onCastTap: widget.onCastTap,
                          onToggleWatched: widget.onToggleWatched,
                          onToggleWatchlist: widget.onToggleWatchlist,
                          onInfo: widget.onInfo,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: isFarsi(context) ? 0 : null,
              child: const PageBackButton(),
            ),
          ],
        ),
      ),
    );
  }
}
