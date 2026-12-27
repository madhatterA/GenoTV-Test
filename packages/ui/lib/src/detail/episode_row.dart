import '../l10n_gen/app_strings.dart';
import '../l10n/formatters.dart';

import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../browse/poster_card.dart' show ProgressBar;
import '../components/app_icon_button.dart';
import '../components/artwork.dart';
import '../components/routed_network_image.dart';
import '../components/tinted_surface.dart';
import '../focus/focusable_action.dart';
import '../l10n/app_text.dart';
import '../platform/adaptive_behavior.dart';
import '../platform/form_factor.dart';
import '../theme/rivulet_tokens.dart';
import 'series_view_model.dart';

/// One episode (DESIGN_SPEC §8.5): a [TintedSurface] row with the 16:9
/// thumbnail (a 3 px `accent` bar along its bottom for a partly watched
/// episode), the title, the length and, on desktop and TV, a two-line
/// overview. Select plays it. On desktop a `play` icon shows at the right
/// while the pointer is over the row or it has focus; when [onShowDetails]
/// is set an info button opens the episode's details.
class EpisodeRow extends StatefulWidget {
  const EpisodeRow({
    required this.episode,
    required this.onPlay,
    this.onShowDetails,
    this.onToggleWatched,
    this.onFocused,
    super.key,
  });

  /// Thumbnail width per form factor (DESIGN_SPEC §8.5).
  static double thumbWidthOf(FormFactor formFactor) => switch (formFactor) {
    FormFactor.phone => 160,
    FormFactor.desktop => 240,
    FormFactor.tv => 220,
  };

  /// Subtle dimming applied to watched episode artwork and text.
  static const double watchedOpacity = 0.62;

  /// Partial desaturation (~55% toward greyscale) for watched thumbnails.
  static const ColorFilter _watchedFilter = ColorFilter.matrix(<double>[
    0.566, 0.393, 0.041, 0, 0,
    0.116, 0.843, 0.041, 0, 0,
    0.116, 0.393, 0.491, 0, 0,
    0, 0, 0, 1, 0,
  ]);

  final SeriesEpisode episode;
  final VoidCallback onPlay;
  final VoidCallback? onShowDetails;
  final VoidCallback? onToggleWatched;

  /// Called when the row (or its info button) takes focus.
  final VoidCallback? onFocused;

  @override
  State<EpisodeRow> createState() => _EpisodeRowState();
}

class _EpisodeRowState extends State<EpisodeRow> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final episode = widget.episode;
    final tokens = RivuletTokens.of(context);
    final styles = tokens.typeStyles;
    final sizes = AdaptiveBehavior.sizesOf(context);
    final formFactor = sizes.formFactor;
    final phone = formFactor == FormFactor.phone;
    final thumbWidth = EpisodeRow.thumbWidthOf(formFactor);
    final thumbHeight = thumbWidth * 9 / 16;
    final progress = episode.progress;
    final playIcon = formFactor == FormFactor.desktop && (_hovered || _focused);
    final Widget thumbContent = episode.still == null
        ? ColoredBox(
            color: tokens.colors.tintFill,
            child: Center(
              child: AppText(
                formatCount(context, episode.episode),
                opticalCenter: true,
                style: styles.title.copyWith(
                  color: tokens.colors.textTertiary,
                  fontFeatures: const <FontFeature>[
                    FontFeature.tabularFigures(),
                  ],
                ),
              ),
            ),
          )
        : ArtworkView(
            requestId: episode.still.toString(),
            provider: ArtworkResolverScope.of(context)(
              episode.still.toString(),
            ),
            aspect: thumbWidth / thumbHeight,
            decodeWidthPx: RoutedNetworkImage.decodeDimension(
              thumbWidth,
              MediaQuery.devicePixelRatioOf(context),
            ),
            decodeHeightPx: RoutedNetworkImage.decodeDimension(
              thumbHeight,
              MediaQuery.devicePixelRatioOf(context),
            ),
            fallbackKind: MediaKind.episode,
          );
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        includeSemantics: false,
        onFocusChange: (focused) {
          setState(() => _focused = focused);
          if (focused) widget.onFocused?.call();
        },
        child: FocusableAction(
          onActivate: widget.onPlay,
          semanticLabel: episode.title,
          focusRadius: BorderRadius.circular(RivuletRadius.medium),
          child: TintedSurface(
            key: ValueKey<String>(
              'episode-row-${episode.season}-${episode.episode}',
            ),
            padding: const EdgeInsets.all(RivuletSpacing.s8),
            child: Row(
              children: <Widget>[
                SizedBox(
                  key: const ValueKey<String>('episode-thumb'),
                  width: thumbWidth,
                  height: thumbHeight,
                  child: DecoratedBox(
                    position: DecorationPosition.foreground,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(RivuletRadius.medium),
                      border: Border.all(color: tokens.colors.artworkOutline),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(RivuletRadius.medium),
                      child: Stack(
                        fit: StackFit.expand,
                        children: <Widget>[
                          if (episode.watched)
                            Opacity(
                              key: ValueKey<String>(
                                'episode-thumb-dim-${episode.season}-${episode.episode}',
                              ),
                              opacity: EpisodeRow.watchedOpacity,
                              child: ColorFiltered(
                                colorFilter: EpisodeRow._watchedFilter,
                                child: thumbContent,
                              ),
                            )
                          else
                            thumbContent,
                          if (episode.watched)
                            Align(
                              alignment: AlignmentDirectional.bottomStart,
                              child: Padding(
                                padding: const EdgeInsets.all(
                                  RivuletSpacing.s8,
                                ),
                                child: Semantics(
                                  label: AppStrings.of(context).common_watched,
                                  excludeSemantics: true,
                                  child: TintedSurface.overMedia(
                                    key: ValueKey<String>(
                                      'episode-watched-${episode.season}-${episode.episode}',
                                    ),
                                    radius: RivuletRadius.full,
                                    padding: const EdgeInsets.all(
                                      RivuletSpacing.s4,
                                    ),
                                    child: Icon(
                                      PhosphorIconsFill.checkCircle,
                                      size: 16,
                                      color: tokens.colors.accent,
                                    ),
                                  ),
                                ),
                              ),
                            )
                          else if (progress != null &&
                              progress > 0 &&
                              progress < 1)
                            ProgressBar(fraction: progress),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: RivuletSpacing.s12),
                Expanded(
                  child: Opacity(
                    key: ValueKey<String>(
                      'episode-text-${episode.season}-${episode.episode}',
                    ),
                    opacity: episode.watched ? EpisodeRow.watchedOpacity : 1.0,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Wrap(
                          spacing: RivuletSpacing.s8,
                          runSpacing: RivuletSpacing.s4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: <Widget>[
                            _EpisodePill(
                              key: ValueKey<String>(
                                'episode-tag-${episode.season}-${episode.episode}',
                              ),
                              label: AppStrings.of(context)
                                  .episode_seasonEpisodeTag(
                                    formatCount(context, episode.season),
                                    formatCount(context, episode.episode),
                                  ),
                            ),
                            _EpisodePill(
                              label: AppStrings.of(context).episode_minutes(
                                formatCount(context, episode.duration.inMinutes),
                              ),
                              muted: true,
                            ),
                          ],
                        ),
                        const SizedBox(height: RivuletSpacing.s4),
                        AppText(
                          AppStrings.of(context).episode_title(
                            formatCount(context, episode.episode),
                            _nameOf(episode.title),
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: styles.label,
                        ),
                        if (episode.description.isNotEmpty)
                          AppText.content(
                            episode.description,
                            paragraph: true,
                            maxLines: phone ? 1 : 2,
                            overflow: TextOverflow.ellipsis,
                            style: styles.caption.copyWith(
                              color: tokens.colors.textSecondary,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                if (formFactor == FormFactor.desktop)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: RivuletSpacing.s12,
                    ),
                    child: Opacity(
                      opacity: playIcon ? 1 : 0,
                      child: Icon(
                        PhosphorIconsFill.play,
                        size: sizes.iconGlyph,
                        color: tokens.colors.textPrimary,
                      ),
                    ),
                  ),
                if (widget.onToggleWatched != null)
                  AppIconButton(
                    key: ValueKey<String>(
                      'episode-toggle-watched-${episode.season}-${episode.episode}',
                    ),
                    icon: episode.watched
                        ? PhosphorIconsRegular.eyeSlash
                        : PhosphorIconsRegular.eye,
                    size: RivuletControlSize.s,
                    semanticLabel: episode.watched
                        ? AppStrings.of(context).menu_markUnwatched
                        : AppStrings.of(context).menu_markWatched,
                    onActivate: widget.onToggleWatched,
                  ),
                if (widget.onShowDetails != null)
                  AppIconButton(
                    key: ValueKey<String>(
                      'episode-details-${episode.season}-${episode.episode}',
                    ),
                    icon: PhosphorIconsRegular.info,
                    semanticLabel: AppStrings.of(context).episode_details,
                    onActivate: widget.onShowDetails,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// The episode title arrives as "S01E01 · Name"; the row shows "E1 · Name".
  static String _nameOf(String title) {
    final at = title.indexOf(' · ');
    return at < 0 ? title : title.substring(at + 3);
  }
}

class _EpisodePill extends StatelessWidget {
  const _EpisodePill({
    required this.label,
    this.muted = false,
    super.key,
  });

  final String label;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final colors = tokens.colors;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.tintFill,
        borderRadius: BorderRadius.circular(RivuletRadius.xs),
        border: Border.all(color: colors.hairline),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: RivuletSpacing.s8,
          vertical: RivuletSpacing.s4,
        ),
        child: AppText(
          label,
          opticalCenter: true,
          style: tokens.typeStyles.caption.copyWith(
            color: muted ? colors.textSecondary : colors.textPrimary,
            fontWeight: muted ? FontWeight.w500 : FontWeight.w600,
            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
          ),
        ),
      ),
    );
  }
}
