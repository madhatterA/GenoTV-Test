import 'package:flutter/widgets.dart';

/// Lays the TV UI out on a unified 1280x720 logical canvas and scales it to
/// the screen.
///
/// Android TV reports 960x540 logical pixels (1080p at density 2) and Apple TV
/// / 4K Android TVs report 1920x1080 or 3840x2160. Scaling uniformly via
/// `width / 1280` gives every TV the exact same 1280x720 logical coordinate
/// space while clamping [MediaQueryData.textScaler] to [TextScaler.noScaling]
/// so OS accessibility font scaling never compounds on top of [TvScale].
class TvScale extends StatelessWidget {
  const TvScale({required this.child, this.reviewWidth, super.key});

  final Widget child;

  /// Overrides the normal TV canvas for the three owner review builds.
  final double? reviewWidth;

  static double? get configuredReviewWidth {
    const width = int.fromEnvironment('GENOTV_TEST_TV_WIDTH');
    return switch (width) {
      960 || 1120 || 1280 => width.toDouble(),
      _ => null,
    };
  }

  /// Unified logical width of the 10-foot TV layout canvas (1280x720).
  static const double designWidth = 1280;

  /// Retained alias for callers referencing the unscaled 1280-wide canvas.
  static const double maxUnscaledWidth = designWidth;

  /// Uniform scale factor for a TV screen [width] logical pixels wide.
  static double factorFor(double width) => width > 0 ? width / designWidth : 1;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    if (media.size.width <= 0) return child;
    final width = reviewWidth;
    final k = width == null
        ? factorFor(media.size.width)
        : media.size.width / width;
    if (k == 1) {
      return MediaQuery(
        data: media.copyWith(textScaler: TextScaler.noScaling),
        child: child,
      );
    }
    final inner = media.size / k;
    return FittedBox(
      fit: BoxFit.fill,
      child: SizedBox.fromSize(
        size: inner,
        child: MediaQuery(
          data: media.copyWith(
            size: inner,
            devicePixelRatio: media.devicePixelRatio * k,
            textScaler: TextScaler.noScaling,
            padding: media.padding / k,
            viewPadding: media.viewPadding / k,
            viewInsets: media.viewInsets / k,
            systemGestureInsets: media.systemGestureInsets / k,
          ),
          child: child,
        ),
      ),
    );
  }
}
