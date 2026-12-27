import 'dart:ui';

import 'package:flutter/material.dart';

import '../platform/adaptive_behavior.dart';
import '../theme/rivulet_tokens.dart';

/// A layer that floats over other content (`apple-design` §12):
/// - Default [GlassSurface]: heavier dark velvet structural glass (`glassFill`,
///   blur 20, subtle 1 px top catchlight `glassHighlight`).
/// - [GlassSurface.button]: lighter neutral frosted interactive glass
///   (`glassButtonFill`, blur 18, brighter 1 px top catchlight
///   `glassButtonHighlight`).
/// - When [AdaptiveBehavior] disallows blur (TV, reduced transparency) or
///   `highContrast` is enabled, falls back to solid `glassFillSolid` with crisp
///   edge definition and zero live `BackdropFilter` overhead.
///
/// This is the only file in the app that creates a blur (DESIGN_SPEC P1).
class GlassSurface extends StatelessWidget {
  const GlassSurface({
    required this.child,
    this.radius = RivuletRadius.large,
    this.borderRadius,
    this.padding,
    this.fillColor,
    this.sigma,
    this.highlightColor,
    super.key,
  }) : _interactive = false;

  /// Lighter neutral frosted material for interactive secondary controls over media.
  const GlassSurface.button({
    required this.child,
    this.radius = RivuletRadius.control,
    this.borderRadius,
    this.padding,
    this.fillColor,
    this.sigma,
    this.highlightColor,
    super.key,
  }) : _interactive = true;

  final Widget child;
  final double radius;
  final BorderRadius? borderRadius;
  final EdgeInsetsGeometry? padding;

  /// Optional tint override (e.g., `colors.sidebarGlassFill` for the floating dock).
  final Color? fillColor;

  /// Optional blur sigma override.
  final double? sigma;

  /// Optional 1 px top-edge catchlight color override.
  final Color? highlightColor;
  final bool _interactive;

  @override
  Widget build(BuildContext context) {
    final colors = RivuletTokens.of(context).colors;
    final blur = AdaptiveBehavior.of(context).blurAllowed;
    final highContrast = MediaQuery.maybeOf(context)?.highContrast ?? false;
    final resolvedRadius = borderRadius ?? BorderRadius.circular(radius);
    final effectiveBlur = blur && !highContrast;
    final resolvedFill = effectiveBlur
        ? (fillColor ??
              (_interactive ? colors.glassButtonFill : colors.glassFill))
        : colors.glassFillSolid;
    final resolvedHighlight =
        highlightColor ??
        (_interactive ? colors.glassButtonHighlight : colors.glassHighlight);
    final resolvedSigma =
        sigma ??
        (_interactive
            ? RivuletTokens.glassButtonSigma
            : RivuletTokens.glassSigma);

    final panel = CustomPaint(
      foregroundPainter: highContrast
          ? null
          : _TopCatchlightPainter(
              radius: resolvedRadius,
              color: resolvedHighlight,
            ),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: resolvedFill,
          borderRadius: resolvedRadius,
          border: Border.all(
            color: highContrast ? colors.textPrimary : colors.hairline,
            width: highContrast ? 2 : 1,
          ),
        ),
        child: Padding(padding: padding ?? EdgeInsets.zero, child: child),
      ),
    );

    if (!effectiveBlur) {
      return ClipRRect(borderRadius: resolvedRadius, child: panel);
    }

    final filter = ImageFilter.blur(
      sigmaX: resolvedSigma,
      sigmaY: resolvedSigma,
    );
    return ClipRRect(
      borderRadius: resolvedRadius,
      // Surfaces under one app-root BackdropGroup share a single backdrop
      // capture (Flutter's BackdropFilter.grouped).
      child: BackdropGroup.of(context) == null
          ? BackdropFilter(filter: filter, child: panel)
          : BackdropFilter.grouped(filter: filter, child: panel),
    );
  }
}

/// Paints a crisp directional 1 px top-edge catchlight following the rounded
/// surface contour (`apple-design` §12).
class _TopCatchlightPainter extends CustomPainter {
  const _TopCatchlightPainter({required this.radius, required this.color});

  final BorderRadius radius;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final rrect = radius.toRRect(rect).deflate(0.5);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[color, color.withValues(alpha: 0)],
        stops: const <double>[0.0, 0.35],
      ).createShader(rect);
    canvas.drawRRect(rrect, paint);
  }

  @override
  bool shouldRepaint(_TopCatchlightPainter old) =>
      old.radius != radius || old.color != color;
}
