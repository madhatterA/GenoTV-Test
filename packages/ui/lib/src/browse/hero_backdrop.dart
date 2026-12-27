import '../l10n_gen/app_strings.dart';
import '../l10n/formatters.dart';

import 'dart:ui' as ui;

import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:skeletonizer/skeletonizer.dart';

import '../components/ambient_background.dart';
import '../components/app_button.dart';
import '../components/artwork.dart';
import '../components/routed_network_image.dart';
import '../focus/focusable_action.dart';
import '../l10n/app_text.dart';
import '../navigation/input_timing.dart';
import '../platform/adaptive_behavior.dart';
import '../platform/form_factor.dart';
import '../theme/rivulet_tokens.dart';

/// The Home hero (DESIGN_SPEC §8.1): a full-width backdrop with `scrimSide`
/// and `scrimBottom`, the title and meta line at the bottom-left, then the
/// Play and Details buttons and the page dots. The picture, title and meta
/// cross-fade on a slide change; the buttons stay put.
class HeroBackdrop extends StatelessWidget {
  const HeroBackdrop({
    required this.item,
    this.artworkOverride,
    this.logo,
    this.pageIndex = 0,
    this.pageCount = 1,
    this.playFocusNode,
    this.detailsFocusNode,
    this.detailsEnabled = true,
    this.onPlay,
    this.onDetails,
    this.onPage,
    this.onNext,
    super.key,
  });

  final MediaItem? item;

  /// A wide backdrop picture to show instead of [item]'s own artwork (which
  /// is a small portrait poster).
  final Uri? artworkOverride;

  /// Optional title logo rendered above the hero meta line when available.
  final Uri? logo;
  final int pageIndex;
  final int pageCount;

  final FocusNode? playFocusNode;
  final FocusNode? detailsFocusNode;

  /// Details is only a focus candidate once focus has entered the hero; Play
  /// never is gated.
  final bool detailsEnabled;

  final VoidCallback? onPlay;
  final VoidCallback? onDetails;

  /// A page dot was clicked or tapped.
  final ValueChanged<int>? onPage;

  /// Remote only: Right on the last hero button shows the next slide and
  /// puts focus on the new Play (DESIGN_SPEC §8.1).
  final VoidCallback? onNext;

  @override
  Widget build(BuildContext context) {
    final sizes = AdaptiveBehavior.sizesOf(context);
    final formFactor = sizes.formFactor;
    final tv = formFactor == FormFactor.tv;
    final phone = formFactor == FormFactor.phone;
    final gutter = RivuletSpacing.gutterOf(context);
    final artwork = artworkOverride ?? item?.artwork;
    final slide = item;
    final fade = effectiveDuration(
      context,
      tv ? Duration.zero : RivuletMotion.base,
    );
    final dots = pageCount > 1
        ? _PageDots(count: pageCount, index: pageIndex, onPage: onPage)
        : null;
    return SizedBox(
      key: const ValueKey<String>('hero-backdrop-band'),
      height: sizes.heroHeight,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          RepaintBoundary(
            child: AmbientFade(
              child: AnimatedSwitcher(
                key: const ValueKey<String>('hero-image-switcher'),
                duration: fade,
                switchInCurve: RivuletMotion.easeOut,
                switchOutCurve: RivuletMotion.easeOut,
                layoutBuilder: _stack,
                child: HeroBackdropArt(
                  key: ValueKey<String>('hero-slide-${slide?.id}'),
                  artwork: artwork,
                  lowResPlaceholder: artworkOverride != null
                      ? slide?.artwork
                      : null,
                  seedKey: slide?.id ?? artwork?.toString(),
                  kind: slide?.kind ?? MediaKind.other,
                  height: sizes.heroHeight,
                ),
              ),
            ),
          ),
          Positioned(
            left: gutter,
            bottom: RivuletSpacing.s24,
            width: phone ? null : sizes.heroTextMaxWidth,
            right: phone ? gutter : null,
            child: Column(
              crossAxisAlignment: phone
                  ? CrossAxisAlignment.stretch
                  : CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                AnimatedSwitcher(
                  key: const ValueKey<String>('hero-metadata-switcher'),
                  duration: fade,
                  switchInCurve: RivuletMotion.easeOut,
                  switchOutCurve: RivuletMotion.easeOut,
                  layoutBuilder: (current, previous) => Stack(
                    alignment: Alignment.bottomLeft,
                    children: <Widget>[...previous, ?current],
                  ),
                  child: slide == null
                      ? const SizedBox.shrink(
                          key: ValueKey<String>('hero-empty'),
                        )
                      : _HeroText(
                          key: ValueKey<String>('hero-text-${slide.id}'),
                          item: slide,
                          logo: logo,
                          maxWidth: sizes.heroTextMaxWidth,
                        ),
                ),
                const SizedBox(height: RivuletSpacing.s16),
                _HeroActions(
                  playFocusNode: playFocusNode,
                  detailsFocusNode: detailsFocusNode,
                  detailsEnabled: detailsEnabled,
                  onPlay: onPlay,
                  onDetails: onDetails,
                  onNext: onNext,
                ),
                if (phone && dots != null) ...<Widget>[
                  const SizedBox(height: RivuletSpacing.s8),
                  Center(child: dots),
                ],
              ],
            ),
          ),
          if (!phone && dots != null)
            Positioned(
              right: gutter,
              // Align dots vertically with the Play/Details button centerline
              // while keeping the full touch hit-target height.
              bottom:
                  RivuletSpacing.s24 -
                  (RivuletSizes.touchHitTarget -
                          RivuletControlSize.m.height(formFactor)) /
                      2,
              child: dots,
            ),
        ],
      ),
    );
  }

  static Widget _stack(Widget? current, List<Widget> previous) =>
      Stack(fit: StackFit.expand, children: <Widget>[...previous, ?current]);
}

/// The picture of a hero with `scrimSide` and `scrimBottom` over it
/// (DESIGN_SPEC §8.1, §8.5): shared by the Home hero, the detail hero and the
/// play-source backdrop. The caller wraps it in the one `AmbientFade`.
class HeroBackdropArt extends StatelessWidget {
  const HeroBackdropArt({
    required this.artwork,
    required this.kind,
    required this.height,
    this.lowResPlaceholder,
    this.seedKey,
    super.key,
  });

  final Uri? artwork;

  /// Optional already-cached poster URI blurred softly behind the loading
  /// backdrop (`S40`); never fetched from the network if not already in cache.
  final Uri? lowResPlaceholder;

  /// Stable seed for the deterministic muted dominant-color gradient shown
  /// immediately on frame 1 while the backdrop decodes (`S40`).
  final String? seedKey;

  final MediaKind kind;

  /// Height the picture is decoded for.
  final double height;

  /// Deterministic muted dominant-color gradient for [seed] blended gently into
  /// the dark backdrop surface so frame 1 is never a harsh blank rectangle.
  static LinearGradient placeholderGradientFor(
    String? seed,
    RivuletColors colors,
  ) {
    var hash = 0x811c9dc5;
    final text = seed ?? '';
    for (final unit in text.codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0x7fffffff;
    }
    final hue = (hash % 360).toDouble();
    final primary = HSLColor.fromAHSL(1, hue, 0.28, 0.17).toColor();
    final secondary = HSLColor.fromAHSL(
      1,
      (hue + 28) % 360,
      0.22,
      0.11,
    ).toColor();
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: <Color>[primary, secondary, colors.tintFill],
    );
  }

  static ImageProvider? _cachedLowResProvider(
    BuildContext context,
    Uri? lowResPlaceholder,
  ) {
    if (lowResPlaceholder == null) return null;
    final resolve = ArtworkResolverScope.of(context);
    final raw = resolve(lowResPlaceholder.toString());
    final sizes = AdaptiveBehavior.sizesOf(context);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final candidates = <ImageProvider>[
      raw,
      ArtworkView.sized(
        raw,
        sizes.posterWidth,
        dpr,
        logicalHeight: sizes.posterHeight,
      ),
      ArtworkView.sized(raw, sizes.posterWidth, dpr),
    ];
    final cache = PaintingBinding.instance.imageCache;
    for (final candidate in candidates) {
      Object? syncKey;
      candidate.obtainKey(ImageConfiguration.empty).then((Object key) {
        syncKey = key;
      });
      if (syncKey != null && cache.containsKey(syncKey!)) {
        return candidate;
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final colors = RivuletTokens.of(context).colors;
    final width = MediaQuery.sizeOf(context).width;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final cachedLowRes = _cachedLowResProvider(context, lowResPlaceholder);
    final progressivePlaceholder = DecoratedBox(
      key: const ValueKey<String>('hero-progressive-placeholder'),
      decoration: BoxDecoration(
        gradient: placeholderGradientFor(seedKey ?? artwork?.toString(), colors),
      ),
      child: cachedLowRes == null
          ? const SizedBox.expand()
          : ClipRect(
              child: ImageFiltered(
                key: const ValueKey<String>('hero-lowres-blur'),
                imageFilter: ui.ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                child: Image(
                  image: cachedLowRes,
                  fit: BoxFit.cover,
                  alignment: Alignment.topCenter,
                  excludeFromSemantics: true,
                ),
              ),
            ),
    );
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        ArtworkView(
          requestId: artwork?.toString() ?? 'no-artwork',
          provider: artwork == null
              ? null
              : ArtworkResolverScope.of(context)(artwork.toString()),
          aspect: width / height,
          decodeWidthPx: RoutedNetworkImage.decodeDimension(width, dpr),
          decodeHeightPx: RoutedNetworkImage.decodeDimension(height, dpr),
          placeholder: progressivePlaceholder,
          fallbackKind: kind,
          alignment: Alignment.topCenter,
          onPainted: () => InputTiming.flowMark('start', 'hero'),
        ),
        if (AdaptiveBehavior.formFactorOf(context) == FormFactor.desktop)
          Skeleton.ignore(
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: FractionallySizedBox(
                widthFactor: 0.14,
                heightFactor: 1,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: AlignmentDirectional.centerStart,
                      end: AlignmentDirectional.centerEnd,
                      colors: <Color>[
                        colors.bgBase.withValues(alpha: 0.52),
                        colors.bgBase.withValues(alpha: 0),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        Skeleton.ignore(
          child: Align(
            alignment: Alignment.centerLeft,
            child: FractionallySizedBox(
              widthFactor: 0.55,
              heightFactor: 1,
              child: DecoratedBox(
                decoration: BoxDecoration(gradient: colors.scrimSide),
              ),
            ),
          ),
        ),
        Skeleton.ignore(
          child: Align(
            alignment: Alignment.bottomCenter,
            child: FractionallySizedBox(
              heightFactor: 0.45,
              widthFactor: 1,
              child: DecoratedBox(
                decoration: BoxDecoration(gradient: colors.scrimBottom),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Renders an official title [logo] inside bounded dimensions with DPR-scaled
/// decoding, falling back cleanly to [AppText.content] when [logo] is null,
/// loading, or fails to decode.
class TitleLogoOrText extends StatelessWidget {
  const TitleLogoOrText({
    required this.title,
    required this.style,
    required this.maxWidth,
    this.logo,
    this.maxLines = 2,
    this.overflow = TextOverflow.ellipsis,
    this.phone = false,
    this.textKey,
    super.key,
  });

  final String title;
  final Uri? logo;
  final TextStyle style;
  final double maxWidth;
  final int maxLines;
  final TextOverflow overflow;
  final bool phone;
  final Key? textKey;

  @override
  Widget build(BuildContext context) {
    final uri = logo;
    if (uri == null) {
      return AppText.content(
        title,
        key: textKey,
        maxLines: maxLines,
        overflow: overflow,
        style: style,
      );
    }
    final maxLogoHeight = phone ? 64.0 : 96.0;
    final maxLogoWidth = maxWidth * 0.75;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final provider = ArtworkResolverScope.of(context)(uri.toString());
    final fallback = AppText.content(
      title,
      maxLines: maxLines,
      overflow: overflow,
      style: style,
    );
    return Semantics(
      key: textKey,
      label: title,
      excludeSemantics: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: maxLogoHeight,
          maxWidth: maxLogoWidth,
        ),
        child: Image(
          image: ArtworkView.sized(
            provider,
            maxLogoWidth,
            dpr,
            logicalHeight: maxLogoHeight,
          ),
          fit: BoxFit.contain,
          alignment: Alignment.bottomLeft,
          excludeFromSemantics: true,
          gaplessPlayback: true,
          frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
            if (wasSynchronouslyLoaded || frame != null) {
              return child;
            }
            return fallback;
          },
          errorBuilder: (_, _, _) => fallback,
        ),
      ),
    );
  }
}

/// Title and the runtime meta line of one slide (no year, owner 2026-10-10).
class _HeroText extends StatelessWidget {
  const _HeroText({
    required this.item,
    required this.maxWidth,
    this.logo,
    super.key,
  });

  final MediaItem item;
  final Uri? logo;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    final styles = RivuletTokens.of(context).typeStyles;
    final phone = AdaptiveBehavior.formFactorOf(context) == FormFactor.phone;
    final duration = item.duration;
    final meta = duration == null || duration.inMinutes < 1
        ? ''
        : formatDuration(context, duration);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        TitleLogoOrText(
          title: item.title,
          logo: logo,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          maxWidth: maxWidth,
          phone: phone,
          style: phone ? styles.title : styles.display,
        ),
        if (meta.isNotEmpty) ...<Widget>[
          const SizedBox(height: RivuletSpacing.s8),
          AppText(
            meta,
            maxLines: 1,
            style: styles.caption.copyWith(
              color: RivuletTokens.of(context).colors.textPrimary,
              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
            ),
          ),
        ],
      ],
    );
  }
}

/// Play and Details side by side (gap 12). On a remote, Right on Details
/// pages the hero.
class _HeroActions extends StatefulWidget {
  const _HeroActions({
    required this.detailsEnabled,
    this.playFocusNode,
    this.detailsFocusNode,
    this.onPlay,
    this.onDetails,
    this.onNext,
  });

  final FocusNode? playFocusNode;
  final FocusNode? detailsFocusNode;
  final bool detailsEnabled;
  final VoidCallback? onPlay;
  final VoidCallback? onDetails;
  final VoidCallback? onNext;

  @override
  State<_HeroActions> createState() => _HeroActionsState();
}

class _HeroActionsState extends State<_HeroActions> {
  late final bool _ownsPlay = widget.playFocusNode == null;
  late final bool _ownsDetails = widget.detailsFocusNode == null;
  late final FocusNode _play =
      widget.playFocusNode ?? FocusNode(debugLabel: 'hero-play');
  late final FocusNode _details =
      widget.detailsFocusNode ?? FocusNode(debugLabel: 'hero-details');

  @override
  void dispose() {
    if (_ownsPlay) _play.dispose();
    if (_ownsDetails) _details.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    final profile = AdaptiveBehavior.of(context);
    final allowSlide =
        profile.formFactor == FormFactor.tv ||
        profile.formFactor == FormFactor.desktop ||
        focusRingVisibleFor(profile.inputMode);
    if (widget.onNext == null ||
        !allowSlide ||
        !_details.hasFocus ||
        event.logicalKey != LogicalKeyboardKey.arrowRight) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent) {
      widget.onNext!();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        // The Right just taken is not a way back: Left from the new Play must
        // reach the menu, not retrace to Details.
        FocusTraversalGroup.maybeOf(
          context,
        )?.invalidateScopeData(FocusScope.of(context));
        _play.requestFocus();
      });
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: _onKey,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        AppButton.primary(
          key: const ValueKey<String>('hero-focus-play'),
          label: AppStrings.of(context).common_play,
          icon: PhosphorIconsFill.play,
          focusNode: _play,
          autofocus: (AdaptiveBehavior.formFactorOf(context) == FormFactor.tv),
          onActivate: widget.onPlay,
        ),
        const SizedBox(width: RivuletSpacing.s12),
        ExcludeFocus(
          excluding: !widget.detailsEnabled,
          child: AppButton.secondary(
            key: const ValueKey<String>('hero-focus-details'),
            label: AppStrings.of(context).common_details,
            overMedia: true,
            focusNode: _details,
            onActivate: widget.onDetails,
          ),
        ),
      ],
    ),
  );
}

/// One dot per slide; the current one is `textPrimary`, the others
/// `textTertiary`. A tap or click on the row shows the slide under the
/// pointer; assistive technology pages with increase and decrease. Not
/// focusable: the keyboard and remote page the hero from its buttons.
class _PageDots extends StatelessWidget {
  const _PageDots({required this.count, required this.index, this.onPage});

  static const double _dot = 8;
  static const double _cell = _dot + 2 * RivuletSpacing.s8;

  final int count;
  final int index;
  final ValueChanged<int>? onPage;

  @override
  Widget build(BuildContext context) {
    final colors = RivuletTokens.of(context).colors;
    final page = onPage;
    return Semantics(
      label: AppStrings.of(context).home_featuredItem(
        formatCount(context, index + 1),
        formatCount(context, count),
      ),
      onIncrease: page == null || index >= count - 1
          ? null
          : () => page(index + 1),
      onDecrease: page == null || index <= 0 ? null : () => page(index - 1),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: page == null
              ? null
              : (details) => page(
                  (details.localPosition.dx ~/ _cell).clamp(0, count - 1),
                ),
          child: SizedBox(
            height: RivuletSizes.touchHitTarget,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                for (var i = 0; i < count; i++)
                  SizedBox(
                    key: ValueKey<String>('hero-dot-$i'),
                    width: _cell,
                    child: Center(
                      child: AnimatedContainer(
                        duration: effectiveDuration(
                          context,
                          AdaptiveBehavior.formFactorOf(context) == FormFactor.tv
                              ? Duration.zero
                              : RivuletMotion.fast,
                        ),
                        curve: RivuletMotion.easeOut,
                        width: i == index ? _dot * 2.25 : _dot * 0.75,
                        height: _dot * 0.75,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(
                            RivuletRadius.full,
                          ),
                          color: i == index
                              ? colors.textPrimary
                              : colors.textPrimary.withValues(alpha: 0.36),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
