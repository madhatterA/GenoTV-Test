import 'package:flutter/material.dart';

import '../theme/rivulet_tokens.dart';

/// The default panel/card/row fill: calm translucent `tintFill` (5.5% white)
/// with a 1 px `hairline` border, optional subtle top catchlight, and no blur.
/// [TintedSurface.overMedia] is the darker fill for anything placed over video
/// or artwork.
class TintedSurface extends StatelessWidget {
  const TintedSurface({
    required this.child,
    this.radius = RivuletRadius.medium,
    this.padding,
    this.topHighlight = false,
    super.key,
  }) : _overMedia = false;

  const TintedSurface.overMedia({
    required this.child,
    this.radius = RivuletRadius.medium,
    this.padding,
    this.topHighlight = false,
    super.key,
  }) : _overMedia = true;

  final Widget child;
  final double radius;
  final EdgeInsetsGeometry? padding;

  /// Adds a subtle directional 1 px top-edge catchlight for grouped cards.
  final bool topHighlight;
  final bool _overMedia;

  @override
  Widget build(BuildContext context) {
    final colors = RivuletTokens.of(context).colors;
    final borderRadius = BorderRadius.circular(radius);
    final box = DecoratedBox(
      decoration: BoxDecoration(
        color: _overMedia ? colors.tintFillOverMedia : colors.tintFill,
        borderRadius: borderRadius,
        border: Border.all(color: colors.hairline),
      ),
      child: Padding(padding: padding ?? EdgeInsets.zero, child: child),
    );
    if (!topHighlight) return box;
    return CustomPaint(
      foregroundPainter: _SurfaceCatchlightPainter(
        radius: borderRadius,
        color: colors.glassHighlight,
      ),
      child: box,
    );
  }
}

class _SurfaceCatchlightPainter extends CustomPainter {
  const _SurfaceCatchlightPainter({required this.radius, required this.color});

  final BorderRadius radius;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[color, color.withValues(alpha: 0)],
        stops: const <double>[0.0, 0.35],
      ).createShader(rect);
    canvas.drawRRect(radius.toRRect(rect).deflate(0.5), paint);
  }

  @override
  bool shouldRepaint(_SurfaceCatchlightPainter old) =>
      old.radius != radius || old.color != color;
}
