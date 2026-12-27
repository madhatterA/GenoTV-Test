import 'package:core/core.dart';
import 'package:flutter/material.dart';

import '../components/tinted_surface.dart';
import '../l10n_gen/app_strings.dart';
import '../player/captions/caption_style.dart';
import '../theme/rivulet_tokens.dart';

/// Pure-Flutter 16:9 dark cinema frame previewing current subtitle appearance
/// settings (`subtitles.font`, `playback.defaultSubtitleSize`,
/// `subtitles.position`, `subtitles.border`, `subtitles.shadow`,
/// `subtitles.background`) without mounting a video surface or `BackdropFilter`.
class SubtitleStylePreview extends StatelessWidget {
  const SubtitleStylePreview({
    required this.values,
    this.sampleText,
    super.key,
  });

  final SettingsValues values;
  final String? sampleText;

  static const double _baseFontSize = 18.0;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final colors = tokens.colors;
    final fontName = values.read<String>(settingById('subtitles.font')).trim();
    final fontFamily =
        fontName.isEmpty || fontName == 'Default' ? null : fontName;
    final sizeKey = values.read<String>(settingById('playback.defaultSubtitleSize'));
    final scale = subtitleSizes[sizeKey] ?? 1.0;
    final position = values
        .read<double>(settingById('subtitles.position'))
        .clamp(0.0, 100.0);
    final border = values
        .read<double>(settingById('subtitles.border'))
        .clamp(0.0, 10.0);
    final shadow = values
        .read<double>(settingById('subtitles.shadow'))
        .clamp(0.0, 10.0);
    final showBackground = values.read<bool>(settingById('subtitles.background'));

    final fontSize = (_baseFontSize * scale).clamp(11.0, 34.0);
    final text = sampleText ?? AppStrings.of(context).settings_subtitlePreviewSample;

    final edgeStyle =
        shadow > 0 ? CaptionEdgeStyle.dropShadow : CaptionEdgeStyle.none;
    final captionStyle = CaptionStyle(
      foreground: Colors.white,
      background: Colors.black,
      backgroundOpacity: showBackground ? 0.72 : 0.0,
      fontScale: scale,
      fontFamily: fontFamily,
      edge: edgeStyle,
    );
    final shadows = shadow > 0
        ? [
            for (final s in captionStyle.edgeShadows(fontSize))
              Shadow(
                color: s.color,
                blurRadius: (s.blurRadius + shadow).clamp(1.0, 12.0),
                offset: Offset(shadow * 0.6, shadow * 0.6),
              ),
          ]
        : const <Shadow>[];

    // Map mpv `sub-pos` (0 = top, 100 = bottom) into Flutter Alignment Y.
    final alignY = ((position / 100.0) * 2.0 - 1.0).clamp(-0.92, 0.92);

    final fillStyle = TextStyle(
      fontFamily: fontFamily,
      fontSize: fontSize,
      height: 1.25,
      color: captionStyle.foreground,
      fontWeight: FontWeight.w500,
      shadows: shadows,
    );

    final strokeStyle = fillStyle.copyWith(
      color: null,
      shadows: const <Shadow>[],
      foreground: Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = (border * 0.8).clamp(0.0, 6.0)
        ..strokeJoin = StrokeJoin.round
        ..color = Colors.black.withValues(alpha: 0.9),
    );

    final line = Stack(
      alignment: Alignment.center,
      children: [
        if (border > 0)
          Text(
            text,
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: strokeStyle,
          ),
        Text(
          text,
          key: const ValueKey<String>('subtitle-preview-text'),
          textAlign: TextAlign.center,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: fillStyle,
        ),
      ],
    );

    return Padding(
      padding: const EdgeInsets.only(bottom: RivuletSpacing.s16),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(RivuletRadius.medium),
        child: AspectRatio(
          key: const ValueKey<String>('subtitle-style-preview'),
          aspectRatio: 16 / 9,
          child: TintedSurface.overMedia(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: <Color>[
                    colors.surfaceRaised,
                    colors.bgBase,
                    colors.scrim,
                  ],
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: RivuletSpacing.s16,
                  vertical: RivuletSpacing.s12,
                ),
                child: Align(
                  key: const ValueKey<String>('subtitle-preview-align'),
                  alignment: Alignment(0, alignY),
                  child: showBackground
                      ? Container(
                          key: const ValueKey<String>('subtitle-preview-bg'),
                          padding: const EdgeInsets.symmetric(
                            horizontal: RivuletSpacing.s8,
                            vertical: RivuletSpacing.s4,
                          ),
                          decoration: BoxDecoration(
                            color: captionStyle.background.withValues(
                              alpha: captionStyle.backgroundOpacity,
                            ),
                            borderRadius: BorderRadius.circular(RivuletRadius.xs),
                          ),
                          child: line,
                        )
                      : line,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
