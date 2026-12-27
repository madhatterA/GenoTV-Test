import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../accessibility/ui_accessibility.dart';
import '../components/app_button.dart';
import '../l10n/app_text.dart';
import '../theme/rivulet_tokens.dart';

/// Centred empty-state layout (DESIGN_SPEC §9.8): a 40 px icon, `headline`
/// title, `body` text and at most one primary action; [onSecondary] adds a
/// secondary button beside it.
class EmptyView extends StatelessWidget {
  const EmptyView({
    required this.headline,
    this.body,
    this.icon,
    this.action,
    this.onPrimary,
    this.primaryLabel,
    this.onSecondary,
    this.secondaryLabel,
    this.fullScreen = false,
    this.autofocusPrimary = false,
    super.key,
  }) : assert(onPrimary == null || primaryLabel != null),
       assert(onSecondary == null || secondaryLabel != null);

  final String headline;
  final String? body;
  final IconData? icon;
  final Widget? action;
  final VoidCallback? onPrimary;
  final String? primaryLabel;
  final VoidCallback? onSecondary;
  final String? secondaryLabel;
  final bool fullScreen;

  /// Puts focus on the primary button when the page opens.
  final bool autofocusPrimary;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final colors = tokens.colors;
    final opaque = UiAccessibility.opaqueOf(context);
    final content = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 420),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          ExcludeSemantics(
            child: SizedBox(
              width: 120,
              height: 84,
              child: Stack(
                alignment: Alignment.center,
                children: <Widget>[
                  CustomPaint(
                    key: const ValueKey<String>('empty-motif'),
                    size: const Size(120, 84),
                    painter: _EmptyMotif(
                      frameColor: opaque ? colors.textPrimary : colors.hairline,
                      accentStroke:
                          opaque ? colors.textPrimary : colors.decorative,
                    ),
                  ),
                  Icon(
                    icon ?? PhosphorIconsRegular.filmSlate,
                    size: 40,
                    color: opaque ? colors.textPrimary : colors.decorative,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: RivuletSpacing.s16),
          Semantics(
            header: true,
            child: AppText(
              headline,
              style: tokens.typeStyles.headline,
              textAlign: TextAlign.center,
            ),
          ),
          if (body case final value?) ...<Widget>[
            const SizedBox(height: RivuletSpacing.s8),
            AppText(
              value,
              paragraph: true,
              textAlign: isFarsi(context) ? TextAlign.right : TextAlign.center,
              style: tokens.typeStyles.body.copyWith(
                color: opaque ? colors.textPrimary : colors.textSecondary,
              ),
            ),
          ],
          if (action case final Widget value?) ...<Widget>[
            const SizedBox(height: RivuletSpacing.s24),
            value,
          ],
          if (onPrimary != null || onSecondary != null) ...<Widget>[
            const SizedBox(height: RivuletSpacing.s24),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: RivuletSpacing.s12,
              runSpacing: RivuletSpacing.s12,
              children: [
                if (onPrimary != null)
                  AppButton.primary(
                    label: primaryLabel!,
                    autofocus: autofocusPrimary,
                    onActivate: onPrimary,
                  ),
                if (onSecondary != null)
                  AppButton.secondary(
                    label: secondaryLabel!,
                    onActivate: onSecondary,
                  ),
              ],
            ),
          ],
        ],
      ),
    );
    final child = Center(
      child: SingleChildScrollView(child: Center(child: content)),
    );
    return fullScreen ? SizedBox.expand(child: child) : child;
  }
}

/// Calm monochrome geometric motif behind the [EmptyView] glyph (zero assets).
class _EmptyMotif extends CustomPainter {
  const _EmptyMotif({required this.frameColor, required this.accentStroke});

  final Color frameColor;
  final Color accentStroke;

  @override
  void paint(Canvas canvas, Size size) {
    final framePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = frameColor;
    final accentPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = accentStroke.withValues(alpha: 0.35);
    final back = RRect.fromRectAndRadius(
      Rect.fromCenter(
        center: Offset(size.width / 2 - 12, size.height / 2 + 4),
        width: 58,
        height: 44,
      ),
      const Radius.circular(RivuletRadius.medium),
    );
    final front = RRect.fromRectAndRadius(
      Rect.fromCenter(
        center: Offset(size.width / 2 + 6, size.height / 2 - 2),
        width: 66,
        height: 50,
      ),
      const Radius.circular(RivuletRadius.medium),
    );
    canvas.drawRRect(back, framePaint);
    canvas.drawRRect(front, framePaint);
    const tick = 8.0;
    final left = size.width * 0.08;
    final right = size.width * 0.92;
    final top = size.height * 0.1;
    final bottom = size.height * 0.9;
    canvas.drawLine(Offset(left, top), Offset(left + tick, top), accentPaint);
    canvas.drawLine(Offset(left, top), Offset(left, top + tick), accentPaint);
    canvas.drawLine(
      Offset(right, bottom),
      Offset(right - tick, bottom),
      accentPaint,
    );
    canvas.drawLine(
      Offset(right, bottom),
      Offset(right, bottom - tick),
      accentPaint,
    );
  }

  @override
  bool shouldRepaint(_EmptyMotif old) =>
      old.frameColor != frameColor || old.accentStroke != accentStroke;
}
