import 'package:flutter/material.dart';

import '../focus/focusable_action.dart';
import '../l10n/app_text.dart';
import '../platform/adaptive_behavior.dart';
import '../platform/form_factor.dart';
import '../theme/rivulet_tokens.dart';
import 'glass_surface.dart';
import 'tinted_surface.dart';

/// Option 1 Apple TV+/Infuse squircle button (`10 px` radius):
/// - [AppButton.primary]: flat matte Warm Ivory (`primaryFill`) with deep
///   espresso-obsidian (`onPrimary`) ink — zero gradient, zero outer glow.
/// - [AppButton.secondary]: subtle frosted glass (`GlassSurface.button`) when
///   [overMedia] and blur is allowed, or [TintedSurface] with a 1 px top
///   catchlight (and solid fallback on TV / high-contrast).
class AppButton extends StatelessWidget {
  const AppButton.primary({
    required this.label,
    this.onActivate,
    this.icon,
    this.focusNode,
    this.autofocus = false,
    this.expand = false,
    this.size = RivuletControlSize.m,
    this.minWidth,
    super.key,
  }) : _primary = true,
       overMedia = false;

  const AppButton.secondary({
    required this.label,
    this.onActivate,
    this.icon,
    this.focusNode,
    this.autofocus = false,
    this.overMedia = false,
    this.expand = false,
    this.size = RivuletControlSize.m,
    this.minWidth,
    super.key,
  }) : _primary = false;

  final String label;

  /// Null disables the button.
  final VoidCallback? onActivate;
  final IconData? icon;
  final FocusNode? focusNode;
  final bool autofocus;
  final bool overMedia;

  /// Fills the available width (the phone Play link button).
  final bool expand;
  final bool _primary;

  /// Height tier (Part 07 p02); heroes use L.
  final RivuletControlSize size;

  /// Minimum width; defaults to 2 x height.
  final double? minWidth;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final colors = tokens.colors;
    final ff = AdaptiveBehavior.formFactorOf(context);
    final blur = AdaptiveBehavior.of(context).blurAllowed;
    final height = size.height(ff);
    final foreground = _primary ? colors.onPrimary : colors.textPrimary;
    final radius = BorderRadius.circular(RivuletRadius.control);
    final content = Padding(
      padding: EdgeInsets.symmetric(horizontal: size.horizontalPadding(ff)),
      child: Padding(
        // Optical balance for leading-icon buttons: shifts the icon+label pair
        // slightly toward start so the visual mass sits dead-center.
        padding: EdgeInsetsDirectional.only(
          end: icon != null && !expand ? RivuletSpacing.s4 : 0,
        ),
        child: Row(
          mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            if (icon != null) ...<Widget>[
              Icon(icon, size: size.glyph(ff), color: foreground),
              SizedBox(width: size.iconGap(ff)),
            ],
            Flexible(
              child: AppText(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                opticalCenter: true,
                style: tokens.typeStyles.label.copyWith(
                  color: foreground,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
    final Widget shaped = _primary
        ? DecoratedBox(
            decoration: BoxDecoration(
              color: colors.primaryFill,
              borderRadius: radius,
              // Subtle physical lift only — zero colored outer drop-glow.
              boxShadow: ff == FormFactor.tv
                  ? null
                  : <BoxShadow>[
                      BoxShadow(
                        color: colors.scrim.withValues(alpha: 0.28),
                        blurRadius: RivuletSpacing.s12,
                        offset: const Offset(0, 2),
                      ),
                    ],
            ),
            child: content,
          )
        : overMedia
        ? (blur
              ? GlassSurface.button(
                  radius: RivuletRadius.control,
                  child: content,
                )
              : TintedSurface.overMedia(
                  radius: RivuletRadius.control,
                  topHighlight: true,
                  child: content,
                ))
        : TintedSurface(
            radius: RivuletRadius.control,
            topHighlight: true,
            child: content,
          );
    return FocusableAction(
      onActivate: onActivate,
      enabled: onActivate != null,
      focusNode: focusNode,
      autofocus: autofocus,
      semanticLabel: label,
      minSize: AdaptiveBehavior.hitTargetOf(context),
      centered: true,
      focusRadius: radius,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: height,
          minWidth: expand ? double.infinity : (minWidth ?? 2 * height),
        ),
        child: shaped,
      ),
    );
  }
}
