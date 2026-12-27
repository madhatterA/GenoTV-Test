import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';

import '../components/artwork.dart';
import '../components/routed_network_image.dart';
import '../l10n/app_text.dart';
import '../platform/adaptive_behavior.dart';
import '../platform/form_factor.dart';
import '../theme/rivulet_tokens.dart';
import 'poster_card.dart';

/// Continue-watching card (DESIGN_SPEC §9.5): 16:9 art with `medium` corners
/// and a 3 px `accent` progress bar at its bottom, the title under it. No
/// blur and no plate. On TV the title shows under the focused card only.
class ContinueCard extends StatelessWidget {
  const ContinueCard({
    required this.item,
    this.progress,
    this.heroTag,
    super.key,
  });

  final MediaItem item;
  final PlaybackProgress? progress;

  /// Optional unique route-scoped Hero tag; omitted on TV and reduced motion.
  final String? heroTag;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final fraction = PosterCard.fractionOf(progress);
    final tv = AdaptiveBehavior.formFactorOf(context) == FormFactor.tv;
    // TV: titles always show, one line; the focused card keeps two.
    final lines = tv && !(Focus.maybeOf(context)?.hasFocus ?? false) ? 1 : 2;
    final artwork = item.artwork;
    final useHero =
        heroTag != null && !tv && !MediaQuery.disableAnimationsOf(context);
    final art = DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(RivuletRadius.medium),
        border: Border.all(color: tokens.colors.artworkOutline),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(RivuletRadius.medium),
        child: LayoutBuilder(
          builder: (context, constraints) => Stack(
            fit: StackFit.expand,
            children: <Widget>[
              // The card's own label already names the title.
              ExcludeSemantics(
                child: ArtworkView(
                  requestId: artwork?.toString() ?? 'no-artwork',
                  provider: artwork == null
                      ? null
                      : ArtworkResolverScope.of(context)(
                          artwork.toString(),
                        ),
                  aspect: constraints.maxWidth / constraints.maxHeight,
                  decodeWidthPx: RoutedNetworkImage.decodeDimension(
                    constraints.maxWidth,
                    MediaQuery.devicePixelRatioOf(context),
                  ),
                  decodeHeightPx: RoutedNetworkImage.decodeDimension(
                    constraints.maxHeight,
                    MediaQuery.devicePixelRatioOf(context),
                  ),
                  fallbackKind: item.kind,
                ),
              ),
              if (fraction != null) ProgressBar(fraction: fraction),
            ],
          ),
        ),
      ),
    );
    return RepaintBoundary(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: useHero ? Hero(tag: heroTag!, child: art) : art,
          ),
          SizedBox(
            height: PosterCard.captionBlockHeight(context),
            child: Padding(
              padding: const EdgeInsets.only(top: RivuletSpacing.s8),
              child: ExcludeSemantics(
                child: AppText.content(
                  item.title,
                  maxLines: lines,
                  overflow: TextOverflow.ellipsis,
                  style: tokens.typeStyles.caption.copyWith(
                    color: tokens.colors.textPrimary,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
