import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../focus/focusable_action.dart';
import '../l10n/app_text.dart';
import '../platform/adaptive_behavior.dart';
import '../platform/app_haptics.dart';
import '../platform/form_factor.dart';
import '../theme/rivulet_tokens.dart';

/// Option 1 Apple TV+/Infuse squircle filter chip (`10 px` radius):
/// calm translucent `tintFill` idle state; matte Warm Ivory `primaryFill`
/// active state with deep `onPrimary` ink.
class AppChip extends StatelessWidget {
  const AppChip({
    required this.label,
    this.selected = false,
    this.icon,
    this.onActivate,
    this.focusNode,
    this.autofocus = false,
    super.key,
  });

  final String label;
  final bool selected;

  /// Optional leading glyph (the sort chip's `sortAscending`).
  final IconData? icon;

  /// Null disables the chip.
  final VoidCallback? onActivate;
  final FocusNode? focusNode;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final colors = tokens.colors;
    final ff = AdaptiveBehavior.formFactorOf(context);
    final radius = BorderRadius.circular(RivuletRadius.control);
    final duration = ff == FormFactor.tv
        ? Duration.zero
        : effectiveDuration(context, RivuletMotion.fast);
    // Selected = fill + check; focus = ring only (never the same signal).
    final glyphSize = RivuletControlSize.s.glyph(ff);
    final iconGap = RivuletControlSize.s.iconGap(ff);
    return FocusableAction(
      onActivate: onActivate == null
          ? null
          : () {
              AppHaptics.selection(context);
              onActivate!();
            },
      enabled: onActivate != null,
      focusNode: focusNode,
      autofocus: autofocus,
      semanticLabel: label,
      minSize: AdaptiveBehavior.hitTargetOf(context),
      centered: true,
      focusRadius: radius,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: RivuletControlSize.s.height(ff),
        ),
        child: TweenAnimationBuilder<double>(
          tween: Tween<double>(end: selected ? 1.0 : 0.0),
          duration: duration,
          curve: RivuletMotion.easeOut,
          builder: (context, rawT, _) {
            final t = rawT.clamp(0.0, 1.0);
            final foreground = Color.lerp(
              colors.textPrimary,
              colors.onPrimary,
              t,
            )!;
            final Widget leading;
            if (icon != null) {
              leading = Padding(
                key: ValueKey<String>('glyph-${icon!.codePoint}'),
                padding: EdgeInsetsDirectional.only(end: iconGap),
                child: Icon(icon, size: glyphSize, color: foreground),
              );
            } else if (t <= 0) {
              leading = const SizedBox.shrink(key: ValueKey<String>('no-glyph'));
            } else {
              leading = ClipRect(
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  widthFactor: t,
                  child: Opacity(
                    opacity: t,
                    child: Padding(
                      key: ValueKey<String>(
                        'glyph-${PhosphorIconsBold.check.codePoint}',
                      ),
                      padding: EdgeInsetsDirectional.only(end: iconGap),
                      child: Icon(
                        PhosphorIconsBold.check,
                        size: glyphSize,
                        color: foreground,
                      ),
                    ),
                  ),
                ),
              );
            }
            return DecoratedBox(
              decoration: BoxDecoration(
                color: Color.lerp(colors.tintFill, colors.primaryFill, t),
                borderRadius: radius,
                border: Border.all(
                  color: Color.lerp(colors.hairline, colors.primaryFill, t)!,
                ),
              ),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: RivuletControlSize.s.horizontalPadding(ff),
                ),
                child: Center(
                  widthFactor: 1,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      leading,
                      Flexible(
                        child: AppText(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          opticalCenter: true,
                          style: tokens.typeStyles.label.copyWith(
                            color: foreground,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
