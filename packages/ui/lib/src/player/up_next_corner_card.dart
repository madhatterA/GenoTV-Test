import 'dart:async';

import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../components/tinted_surface.dart';
import '../focus/focusable_action.dart';
import '../l10n/app_text.dart';
import '../l10n_gen/app_strings.dart';
import '../theme/rivulet_tokens.dart';

/// Compact end-credits "Up Next" card anchored at the bottom-trailing corner
/// of the player (`PositionedDirectional` so Persian RTL mirrors cleanly).
///
/// Purely metadata-driven: it never opens a transport handle or pre-downloads
/// the next episode. [onPlayNext] runs only when the viewer activates Play Next
/// or the visible countdown reaches zero.
class UpNextCornerCard extends StatefulWidget {
  const UpNextCornerCard({
    required this.title,
    required this.onPlayNext,
    required this.onCancel,
    this.eyebrow,
    this.artwork,
    this.countdownSeconds = defaultCountdownSeconds,
    this.paused = false,
    this.autofocus = false,
    super.key,
  });

  /// Default seconds before [onPlayNext] fires during end credits.
  static const int defaultCountdownSeconds = 10;

  /// Lead window before the end of playback during which the card appears
  /// when no credits marker is present.
  static const int defaultLeadSeconds = 45;

  final String title;
  final String? eyebrow;
  final ImageProvider? artwork;
  final VoidCallback onPlayNext;
  final VoidCallback onCancel;
  final int countdownSeconds;
  final bool paused;
  final bool autofocus;

  @override
  State<UpNextCornerCard> createState() => _UpNextCornerCardState();
}

class _UpNextCornerCardState extends State<UpNextCornerCard>
    with WidgetsBindingObserver {
  Timer? _timer;
  late int _remaining = widget.countdownSeconds;
  bool _appPaused = false;
  bool _triggered = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startTimer();
  }

  @override
  void didUpdateWidget(covariant UpNextCornerCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.title != widget.title ||
        oldWidget.countdownSeconds != widget.countdownSeconds) {
      _remaining = widget.countdownSeconds;
      _triggered = false;
      _startTimer();
    }
  }

  void _startTimer() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), _tick);
  }

  void _tick(Timer timer) {
    if (widget.paused || _appPaused || _triggered) return;
    if (_remaining <= 1) {
      setState(() => _remaining = 0);
      _playNow();
    } else {
      setState(() => _remaining--);
    }
  }

  void _playNow() {
    if (_triggered) return;
    _triggered = true;
    _timer?.cancel();
    widget.onPlayNext();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appPaused = state != AppLifecycleState.resumed;
  }

  @override
  void dispose() {
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final colors = tokens.colors;
    final strings = AppStrings.of(context);
    final total = widget.countdownSeconds > 0 ? widget.countdownSeconds : 1;
    final progress = (_remaining / total).clamp(0.0, 1.0);

    return ConstrainedBox(
      key: const ValueKey<String>('up-next-corner-card'),
      constraints: const BoxConstraints(maxWidth: 360),
      child: TintedSurface.overMedia(
        radius: RivuletRadius.large,
        padding: const EdgeInsets.all(RivuletSpacing.s16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                if (widget.artwork case final image?) ...<Widget>[
                  DecoratedBox(
                    position: DecorationPosition.foreground,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(RivuletRadius.medium),
                      border: Border.all(color: colors.artworkOutline),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(RivuletRadius.medium),
                      child: Image(
                        image: image,
                        width: 80,
                        height: 45,
                        fit: BoxFit.cover,
                      ),
                    ),
                  ),
                  const SizedBox(width: RivuletSpacing.s12),
                ],
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      AppText(
                        widget.eyebrow ?? strings.player_upNextUpper,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: tokens.typeStyles.caption.copyWith(
                          color: colors.textSecondary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: RivuletSpacing.s4),
                      AppText.content(
                        widget.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: tokens.typeStyles.panelRow.copyWith(
                          color: colors.textPrimary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: RivuletSpacing.s12),
            ClipRRect(
              borderRadius: BorderRadius.circular(RivuletRadius.xs),
              child: LinearProgressIndicator(
                key: const ValueKey<String>('up-next-corner-progress'),
                value: progress,
                minHeight: 3,
                backgroundColor: colors.hairline,
                valueColor: AlwaysStoppedAnimation<Color>(colors.accent),
              ),
            ),
            const SizedBox(height: RivuletSpacing.s8),
            Row(
              children: <Widget>[
                AppText(
                  strings.player_upNextIn(_remaining),
                  style: tokens.typeStyles.caption.copyWith(
                    color: colors.textSecondary,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
                ),
                const Spacer(),
                FocusRing(
                  child: TextButton(
                    key: const ValueKey<String>('up-next-corner-cancel'),
                    onPressed: widget.onCancel,
                    child: AppText(strings.common_cancel),
                  ),
                ),
                const SizedBox(width: RivuletSpacing.s8),
                FocusRing(
                  child: ElevatedButton.icon(
                    key: const ValueKey<String>('up-next-corner-play'),
                    autofocus: widget.autofocus,
                    onPressed: _playNow,
                    icon: const Icon(PhosphorIconsRegular.play, size: 16),
                    label: AppText(strings.player_playNext),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
