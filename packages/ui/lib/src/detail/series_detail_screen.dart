import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../components/ambient_background.dart';
import '../components/app_chip.dart';
import '../components/app_icon_button.dart';
import '../focus/focus_memory.dart';
import '../l10n/app_text.dart' show isFarsi;
import '../l10n_gen/app_strings.dart';
import '../navigation/page_entry_focus.dart';
import '../navigation/page_back_button.dart';
import '../platform/adaptive_behavior.dart';
import '../theme/rivulet_tokens.dart';
import 'detail_hero.dart';
import 'detail_skeleton.dart';
import 'detail_sections.dart';
import 'episode_row.dart';
import 'movie_detail_presentation.dart';
import 'season_selector.dart';
import 'series_view_model.dart';

/// Series detail (DESIGN_SPEC §8.5): the [DetailHero], the season chips, the
/// selected season's episode rows, then People and the other sections, in
/// one scroll. Choosing a season swaps the rows in place.
class SeriesDetailScreen extends StatefulWidget {
  const SeriesDetailScreen({
    required this.presentation,
    required this.viewModel,
    required this.onPlay,
    this.onShowEpisodeDetails,
    this.onToggleWatched,
    this.onToggleEpisodeWatched,
    this.onMarkSeasonWatched,
    this.onToggleWatchlist,
    this.onInfo,
    this.onTrailerTap,
    this.onLinkTap,
    this.onCastTap,
    this.loading = false,
    this.heroTag,
    super.key,
  });

  final MovieDetailPresentation presentation;

  /// Optional unique route-scoped Hero tag for non-TV poster transitions.
  final String? heroTag;
  final SeriesViewModel viewModel;
  final ValueChanged<SeriesEpisode> onPlay;
  final ValueChanged<SeriesEpisode>? onShowEpisodeDetails;

  /// Null disables/dims/unfocuses the action, same contract as
  /// `MovieDetailScreen` (`movie_detail_screen.dart:39-42`) — series detail
  /// shares the same resting-state rule, not a series-specific dim.
  final VoidCallback? onToggleWatched;
  final ValueChanged<SeriesEpisode>? onToggleEpisodeWatched;
  final ValueChanged<int>? onMarkSeasonWatched;
  final VoidCallback? onToggleWatchlist;
  final VoidCallback? onInfo;
  final ValueChanged<MediaItem>? onTrailerTap;
  final ValueChanged<DetailLink>? onLinkTap;
  final ValueChanged<CastMember>? onCastTap;

  /// True while details and episodes are on their way (see
  /// `MovieDetailScreen.loading`); Play does nothing meanwhile.
  final bool loading;

  @override
  State<SeriesDetailScreen> createState() => SeriesDetailScreenState();
}

class SeriesDetailScreenState extends State<SeriesDetailScreen> {
  final FocusMemory _detailMemory = FocusMemory();
  final ScrollController _scroll = ScrollController();
  final FocusNode _playFocusNode = FocusNode(debugLabel: 'detail-play');
  final FocusNode _scrollScopeNode = FocusNode(
    debugLabel: 'series-scroll-scope',
    canRequestFocus: false,
    skipTraversal: true,
  );
  final GlobalKey<SeasonSelectorState> _seasonSelectorKey =
      GlobalKey<SeasonSelectorState>();
  PageEntry? _entry;
  final FocusNode _chipsNode = FocusNode(
    debugLabel: 'season-chips',
    canRequestFocus: false,
    skipTraversal: true,
  );

  /// The playback-return refresh record: item id, so a refreshed
  /// [presentation]/[viewModel] never loses the season the user was on.
  String? recordedItemId;

  @override
  void initState() {
    super.initState();
    _entry = PageEntryFocus.register(context, _playFocusNode);
    widget.viewModel.loadNextUp();
    unawaited(widget.viewModel.ensureLoaded(widget.viewModel.selectedSeason ?? -1));
  }

  @override
  void didUpdateWidget(SeriesDetailScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.viewModel != widget.viewModel) widget.viewModel.loadNextUp();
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
    _chipsNode.dispose();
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

  bool _focusSelectedSeasonChip() {
    if (_seasonSelectorKey.currentState?.focusSelected() == true) {
      final scope =
          _chipsNode.nearestScope ?? FocusManager.instance.primaryFocus?.nearestScope;
      if (scope != null) {
        FocusTraversalGroup.maybeOf(context)?.invalidateScopeData(scope);
      }
      return true;
    }
    final selected = _chipsNode.descendants.where(
      (d) =>
          d.canRequestFocus &&
          d.context?.findAncestorWidgetOfExactType<AppChip>()?.selected == true,
    );
    if (selected.isEmpty) return false;
    selected.first.requestFocus();
    final scope =
        _chipsNode.nearestScope ?? FocusManager.instance.primaryFocus?.nearestScope;
    if (scope != null) {
      FocusTraversalGroup.maybeOf(context)?.invalidateScopeData(scope);
    }
    return true;
  }

  /// Up from any season chip returns to the hero actions (`_playFocusNode` if
  /// no button sits directly in-band above the focused chip).
  KeyEventResult _exitChipsUp(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent ||
        event.logicalKey != LogicalKeyboardKey.arrowUp) {
      return KeyEventResult.ignored;
    }
    final primary = FocusManager.instance.primaryFocus;
    final scope = node.nearestScope ??
        _chipsNode.nearestScope ??
        _playFocusNode.nearestScope;
    if (scope != null) {
      FocusTraversalGroup.maybeOf(context)?.invalidateScopeData(scope);
    }
    if (primary != null && primary.focusInDirection(TraversalDirection.up)) {
      FocusManager.instance.applyFocusChangesIfNeeded();
      final next = FocusManager.instance.primaryFocus;
      if (next != null && next != primary && !_chipsNode.hasFocus) {
        return KeyEventResult.handled;
      }
    }
    if (_playFocusNode.context != null && _playFocusNode.canRequestFocus) {
      _playFocusNode.requestFocus();
      if (scope != null) {
        FocusTraversalGroup.maybeOf(context)?.invalidateScopeData(scope);
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Down from the hero's buttons enters the season chips on the selected
  /// chip, not on whichever chip lies under the button.
  KeyEventResult _enterChips(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent ||
        event.logicalKey != LogicalKeyboardKey.arrowDown) {
      return KeyEventResult.ignored;
    }
    return _focusSelectedSeasonChip()
        ? KeyEventResult.handled
        : KeyEventResult.ignored;
  }

  void _handlePlayTop() {
    if (widget.loading) return;
    recordedItemId = widget.presentation.item.id;
    final target =
        widget.viewModel.nextUp ??
        widget.viewModel.season?.episodes.firstOrNull;
    if (target != null) widget.onPlay(target);
  }

  @override
  Widget build(BuildContext context) {
    final presentation = widget.presentation;
    final formFactor = AdaptiveBehavior.formFactorOf(context);
    final gutter = RivuletSpacing.gutterOf(context);
    final rowGap = RivuletSpacing.rowGap(formFactor);
    final trailer = presentation.trailers.firstOrNull;

    return PopOnEscape(
      child: AmbientBackground(
        key: const ValueKey<String>('series-detail-page'),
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
                      'series-detail-scroll-${presentation.item.id}',
                    ),
                    controller: _scroll,
                    slivers: <Widget>[
                    SliverToBoxAdapter(
                      child: Focus(
                        canRequestFocus: false,
                        skipTraversal: true,
                        includeSemantics: false,
                        onKeyEvent: _enterChips,
                        child: DetailHero(
                          presentation: presentation,
                          heroTag: widget.heroTag,
                          playFocusNode: _playFocusNode,
                          onPlay: _handlePlayTop,
                          onTrailer:
                              trailer == null || widget.onTrailerTap == null
                              ? null
                              : () => widget.onTrailerTap!(trailer),
                          onLinkTap: widget.onLinkTap,
                        ),
                      ),
                    ),
                    SliverToBoxAdapter(child: SizedBox(height: rowGap)),
                    ListenableBuilder(
                      listenable: widget.viewModel,
                      builder: (_, _) {
                        final selectedSeason = widget.viewModel.season;
                        final showMarkButton =
                            widget.onMarkSeasonWatched != null &&
                            widget.viewModel.selectedSeason != null;
                        final allWatched = selectedSeason?.allWatched ?? false;
                        final canToggleSeason =
                            !widget.viewModel.seasonLoading &&
                            selectedSeason != null &&
                            selectedSeason.loaded &&
                            selectedSeason.episodes.isNotEmpty;
                        final strings = AppStrings.of(context);
                        return SliverMainAxisGroup(
                          slivers: <Widget>[
                            SliverToBoxAdapter(
                              child: Focus(
                                canRequestFocus: false,
                                skipTraversal: true,
                                includeSemantics: false,
                                onKeyEvent: _exitChipsUp,
                                child: Row(
                                  children: <Widget>[
                                    Expanded(
                                      child: SeasonSelector(
                                        key: _seasonSelectorKey,
                                        seasons: widget.viewModel.seasons,
                                        selected:
                                            widget.viewModel.selectedSeason,
                                        onSelected:
                                            widget.viewModel.selectSeason,
                                        padding: EdgeInsetsDirectional.only(
                                          start: gutter,
                                          end: showMarkButton ? 0 : gutter,
                                        ),
                                        groupNode: _chipsNode,
                                      ),
                                    ),
                                    if (showMarkButton) ...<Widget>[
                                      const SizedBox(width: RivuletSpacing.s8),
                                      Padding(
                                        padding: EdgeInsetsDirectional.only(
                                          end: gutter,
                                        ),
                                        child: AppIconButton(
                                          key: const ValueKey<String>(
                                            'mark-season-watched',
                                          ),
                                          icon: allWatched
                                              ? PhosphorIconsRegular.eyeSlash
                                              : PhosphorIconsRegular.eye,
                                          size: RivuletControlSize.s,
                                          semanticLabel: allWatched
                                              ? strings.menu_markUnwatched
                                              : strings
                                                    .detail_markSeasonWatched,
                                          onActivate: canToggleSeason
                                              ? () => widget
                                                    .onMarkSeasonWatched!(
                                                  selectedSeason.number,
                                                )
                                              : null,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                            const SliverToBoxAdapter(
                              child: SizedBox(height: RivuletSpacing.s12),
                            ),
                            _EpisodeList(
                              season: selectedSeason,
                              loading: widget.viewModel.seasonLoading,
                              gutter: gutter,
                              onFocused: widget.viewModel.focusEpisode,
                              onPlay: widget.onPlay,
                              onShowDetails: widget.onShowEpisodeDetails,
                              onToggleWatched: widget.onToggleEpisodeWatched,
                              onUpFromFirst: _focusSelectedSeasonChip,
                            ),
                          ],
                        );
                      },
                    ),
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.only(
                          top: rowGap,
                          bottom: RivuletSpacing.s48,
                        ),
                        child: DetailSections(
                          presentation: presentation,
                          memory: _detailMemory,
                          onTrailerTap: widget.onTrailerTap,
                          onLinkTap: widget.onLinkTap,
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

/// The selected season's episodes, built as they scroll into view.
class _EpisodeList extends StatelessWidget {
  const _EpisodeList({
    required this.season,
    required this.loading,
    required this.gutter,
    required this.onFocused,
    required this.onPlay,
    required this.onShowDetails,
    this.onToggleWatched,
    this.onUpFromFirst,
  });

  final SeriesSeason? season;

  /// The season's episodes are being fetched: bones for three rows.
  final bool loading;
  final double gutter;
  final ValueChanged<SeriesEpisode> onFocused;
  final ValueChanged<SeriesEpisode> onPlay;
  final ValueChanged<SeriesEpisode>? onShowDetails;
  final ValueChanged<SeriesEpisode>? onToggleWatched;
  final bool Function()? onUpFromFirst;

  @override
  Widget build(BuildContext context) {
    if (loading) {
      return SliverPadding(
        padding: EdgeInsets.symmetric(horizontal: gutter),
        sliver: SliverToBoxAdapter(
          child: DetailSkeleton(
            loading: true,
            ignorePointers: true,
            child: Column(
              children: <Widget>[
                for (var i = 0; i < 3; i++) ...<Widget>[
                  EpisodeRow(
                    episode: SeriesEpisode(
                      season: season?.number ?? 0,
                      episode: i + 1,
                      title: 'Episode title',
                      duration: RivuletMotion.skeletonEpisode,
                      description: '',
                    ),
                    onFocused: () {},
                    onPlay: () {},
                  ),
                  const SizedBox(height: RivuletSpacing.s8),
                ],
              ],
            ),
          ),
        ),
      );
    }
    final episodes = season?.episodes ?? const <SeriesEpisode>[];
    return SliverPadding(
      padding: EdgeInsets.symmetric(horizontal: gutter),
      sliver: SliverList.separated(
        key: ValueKey<String>('episodes-${season?.number}'),
        itemCount: episodes.length,
        separatorBuilder: (_, _) => const SizedBox(height: RivuletSpacing.s8),
        itemBuilder: (_, index) {
          final episode = episodes[index];
          final row = EpisodeRow(
            key: ValueKey<String>('episode-$index'),
            episode: episode,
            onFocused: () => onFocused(episode),
            onPlay: () {
              onFocused(episode);
              onPlay(episode);
            },
            onShowDetails: onShowDetails == null
                ? null
                : () => onShowDetails!(episode),
            onToggleWatched: onToggleWatched == null
                ? null
                : () => onToggleWatched!(episode),
          );
          if (index != 0 || onUpFromFirst == null) return row;
          return Focus(
            canRequestFocus: false,
            skipTraversal: true,
            includeSemantics: false,
            onKeyEvent: (_, event) {
              if (event is KeyUpEvent ||
                  event.logicalKey != LogicalKeyboardKey.arrowUp) {
                return KeyEventResult.ignored;
              }
              return onUpFromFirst!()
                  ? KeyEventResult.handled
                  : KeyEventResult.ignored;
            },
            child: row,
          );
        },
      ),
    );
  }
}
