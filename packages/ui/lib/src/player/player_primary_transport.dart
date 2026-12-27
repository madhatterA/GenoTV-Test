import '../l10n_gen/app_strings.dart';

import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import 'transport_control_button.dart';

/// The primary skip-back / play-pause / skip-forward cluster shown on
/// desktop (inside the floating glass pill) and phone (centered, large glyphs)
/// chrome — see `evidence/part-04-rivulet/infuse-ref/macos/macos_1.png` and
/// `ios/IMG_8298.PNG`. Built on the same glass [TransportControlButton] the
/// rail uses (not a plain `IconButton` row) so the primary transport reads as
/// one visual family with the rail's secondary actions.
///
/// Replaces the pre-rewrite `TransportBar` (deleted this phase — see
/// `bug_history.md`): that widget rendered as a second, plain-`IconButton`
/// floating strip stacked above the new `PlayerControlRail`, which the
/// owner rejected as duplicate controls. Its skip-amount/keyboard-shortcut
/// behavior is ported here verbatim; its `play-pause`/`skip-back`/
/// `skip-forward` keys are preserved so `app/test/ui_wiring_test.dart` keeps
/// working unchanged.
class PlayerPrimaryTransport extends StatelessWidget {
  const PlayerPrimaryTransport({
    required this.controller,
    required this.state,
    this.diameter = TransportControlButton.defaultDiameter,
    this.playDiameter,
    this.glyph,
    this.playGlyph,
    this.gap = 20,
    this.autofocus = true,
    this.enableArrowShortcuts = true,
    this.playPauseFocusNode,
    super.key,
  });

  static const Duration skipBack = Duration(seconds: 10);
  static const Duration skipForward = Duration(seconds: 30);

  final PlaybackController controller;
  final PlaybackState state;

  /// Button diameter — desktop uses a smaller size than phone's "large
  /// glyphs" cluster (`ios/IMG_8298.PNG`); both are caller-supplied, not a
  /// Rivulet-sourced constant (no macOS/compact-phone primary-transport
  /// spec exists in Rivulet — see `player_control_rail.dart`'s own doc
  /// comment for the same gap on the rail itself).
  final double diameter;

  /// Play/pause diameter when it differs from [diameter] (tier XL on phone).
  final double? playDiameter;

  /// Glyph sizes when they differ from the 0.4 / 0.5 of the diameter.
  final double? glyph;
  final double? playGlyph;
  final double gap;
  final bool autofocus;

  /// When false (used inside [PlayerDesktopPill]), Left/Right traverse the
  /// transport buttons instead of being hijacked as seek shortcuts.
  final bool enableArrowShortcuts;
  final FocusNode? playPauseFocusNode;

  @override
  Widget build(BuildContext context) {
    final row = Row(
      key: const ValueKey<String>('transport-bar'),
      textDirection: TextDirection.ltr,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        TransportControlButton(
          key: const ValueKey<String>('skip-back'),
          icon: PhosphorIconsRegular.arrowCounterClockwise,
          semanticLabel: AppStrings.of(context).player_replayTen,
          diameter: diameter,
          iconSize: glyph ?? diameter * 0.4,
          onPress: () => controller.seek(
            _clamp(controller.currentState.position - skipBack),
          ),
        ),
        SizedBox(width: gap),
        TransportControlButton(
          key: const ValueKey<String>('play-pause'),
          focusNode: playPauseFocusNode,
          icon: state.isPlaying
              ? PhosphorIconsRegular.pause
              : PhosphorIconsRegular.play,
          semanticLabel: state.isPlaying
              ? AppStrings.of(context).common_pause
              : AppStrings.of(context).common_play,
          diameter: playDiameter ?? diameter,
          iconSize: playGlyph ?? (playDiameter ?? diameter) * 0.5,
          // Optical centering for the right-pointing play triangle inside a circle.
          iconOffset: state.isPlaying
              ? Offset.zero
              : Offset((playDiameter ?? diameter) * 0.035, 0),
          onPress: state.isPlaying ? controller.pause : controller.play,
        ),
        SizedBox(width: gap),
        TransportControlButton(
          key: const ValueKey<String>('skip-forward'),
          icon: PhosphorIconsRegular.arrowClockwise,
          semanticLabel: AppStrings.of(context).player_skipThirty,
          diameter: diameter,
          iconSize: glyph ?? diameter * 0.4,
          onPress: () => controller.seek(
            _clamp(controller.currentState.position + skipForward),
          ),
        ),
      ],
    );
    if (!enableArrowShortcuts) {
      return row;
    }
    return Actions(
      actions: <Type, Action<Intent>>{
        _TogglePlayIntent: CallbackAction<_TogglePlayIntent>(
          onInvoke: (_) {
            if (state.isPlaying) {
              controller.pause();
            } else {
              controller.play();
            }
            return null;
          },
        ),
        _SkipIntent: CallbackAction<_SkipIntent>(
          onInvoke: (intent) {
            controller.seek(
              _clamp(controller.currentState.position + intent.amount),
            );
            return null;
          },
        ),
      },
      child: Shortcuts(
        shortcuts: <LogicalKeySet, Intent>{
          LogicalKeySet(LogicalKeyboardKey.space): const _TogglePlayIntent(),
          LogicalKeySet(LogicalKeyboardKey.arrowLeft): const _SkipIntent(
            Duration(seconds: -10),
          ),
          LogicalKeySet(LogicalKeyboardKey.arrowRight): const _SkipIntent(
            skipForward,
          ),
        },
        child: Focus(
          autofocus: autofocus,
          onKeyEvent: (_, _) => KeyEventResult.ignored,
          child: row,
        ),
      ),
    );
  }

  Duration _clamp(Duration value) => value < Duration.zero
      ? Duration.zero
      : state.duration > Duration.zero && value > state.duration
      ? state.duration
      : value;
}

class _TogglePlayIntent extends Intent {
  const _TogglePlayIntent();
}

class _SkipIntent extends Intent {
  const _SkipIntent(this.amount);

  final Duration amount;
}
