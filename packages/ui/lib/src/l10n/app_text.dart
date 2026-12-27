import 'package:flutter/material.dart' show Theme;
import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart' show Bidi;

import '../theme/rivulet_tokens.dart';

bool isFarsi(BuildContext context) =>
    Localizations.localeOf(context).languageCode == 'fa';

/// The one text widget for UI strings (DESIGN_SPEC §10.3). In Farsi the text
/// shapes right-to-left and the style takes the role's Farsi line height; the
/// widget's position never changes. Farsi UI labels and [paragraph] blocks align right (Part 07 p17).
class AppText extends StatelessWidget {
  const AppText(
    this.text, {
    this.style,
    this.paragraph = false,
    this.textAlign,
    this.softWrap,
    this.textDirection,
    this.maxLines,
    this.overflow,
    this.opticalCenter = false,
    super.key,
  }) : _content = false;

  /// Content strings (titles, overviews, names): direction comes from the text
  /// itself in both languages.
  const AppText.content(
    this.text, {
    this.style,
    this.paragraph = false,
    this.textAlign,
    this.softWrap,
    this.textDirection,
    this.maxLines,
    this.overflow,
    this.opticalCenter = false,
    super.key,
  }) : _content = true;

  final String text;
  final TextStyle? style;
  final bool paragraph;

  /// Overrides the alignment the widget would pick (centred copy stays centred).
  final TextAlign? textAlign;
  final bool? softWrap;
  final TextDirection? textDirection;
  final int? maxLines;
  final TextOverflow? overflow;

  /// Optically centers single-line Latin/LTR glyphs inside buttons, chips,
  /// pills, badges, and rows by compensating for Vazirmatn's taller Arabic/
  /// Persian ascent metrics. No-op for RTL/Farsi text.
  final bool opticalCenter;
  final bool _content;

  /// Vertical optical shift (logical px) for single-line LTR/Latin text using
  /// Vazirmatn. Returns `0` when [rtl] is true so Persian glyphs never clip.
  static double opticalYOffset(
    BuildContext context,
    TextStyle? style, {
    required bool rtl,
  }) {
    if (rtl) return 0;
    final base = style ?? DefaultTextStyle.of(context).style;
    final rawSize = base.fontSize;
    if (rawSize == null || rawSize <= 0) return 0;
    final scaledSize = MediaQuery.textScalerOf(context).scale(rawSize);
    return scaledSize * RivuletTokens.latinOpticalYOffsetFactor;
  }

  @override
  Widget build(BuildContext context) {
    final fa = isFarsi(context);
    final rtl = _content ? Bidi.detectRtlDirectionality(text) : fa;
    final effectiveDirection =
        textDirection ?? (rtl ? TextDirection.rtl : TextDirection.ltr);
    final effective = effectiveStyle(context, style);
    final child = Text(
      text,
      style: effective,
      textDirection: effectiveDirection,
      textAlign:
          textAlign ??
          (rtl
              ? (paragraph || !_content ? TextAlign.right : TextAlign.left)
              : null),
      softWrap: softWrap,
      maxLines: maxLines,
      overflow: overflow,
    );
    if (!opticalCenter) return child;
    final dy = opticalYOffset(
      context,
      effective,
      rtl: effectiveDirection == TextDirection.rtl,
    );
    if (dy == 0) return child;
    return Transform.translate(offset: Offset(0, dy), child: child);
  }

  /// The style [AppText] really draws with (tracking / Farsi line height).
  /// Anything that measures text to match an [AppText] must use this.
  static TextStyle? effectiveStyle(BuildContext context, TextStyle? style) {
    final fa = isFarsi(context);
    var effective = style;
    final tokens = Theme.of(context).extension<RivuletTokens>();
    if (!fa && tokens != null) {
      // Apple optical tracking for Latin (`apple-design` §15); Farsi stays 0.
      final base = effective ?? DefaultTextStyle.of(context).style;
      final roles = tokens.typeStyles;
      final size = base.fontSize;
      if (size == roles.display.fontSize) {
        effective = base.copyWith(letterSpacing: -0.025 * size!);
      } else if (size == roles.title.fontSize ||
          size == roles.headline.fontSize) {
        effective = base.copyWith(letterSpacing: -0.015 * size!);
      }
    }
    if (fa) {
      final base = effective ?? DefaultTextStyle.of(context).style;
      final height = _faHeight(RivuletTokens.of(context).typeStyles, base);
      effective = base.copyWith(
        height: height,
        leadingDistribution: TextLeadingDistribution.even,
        letterSpacing: 0,
      );
    }
    return effective;
  }

  static double? _faHeight(RivuletTypeStyles roles, TextStyle style) {
    final size = style.fontSize;
    if (size == roles.display.fontSize) {
      return RivuletTypeStyles.displayHeightFa;
    }
    if (size == roles.title.fontSize) return RivuletTypeStyles.titleHeightFa;
    if (size == roles.headline.fontSize) {
      return RivuletTypeStyles.headlineHeightFa;
    }
    if (size == roles.body.fontSize) return RivuletTypeStyles.bodyHeightFa;
    if (size == roles.label.fontSize) return RivuletTypeStyles.labelHeightFa;
    if (size == roles.caption.fontSize) {
      return RivuletTypeStyles.captionHeightFa;
    }
    return null;
  }
}
