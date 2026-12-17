import 'dart:async';

import 'package:flutter/gestures.dart'
    show PointerDeviceKind, PointerHoverEvent, kTouchSlop;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../platform/app_haptics.dart';
import '../theme/rivulet_tokens.dart';

/// Resolves taps through Flutter's gesture arena before toggling chrome.
class PlayerGestureSurface extends StatefulWidget {
  const PlayerGestureSurface({
    required this.child,
    this.overlay,
    required this.chromeVisible,
    required this.onToggleChrome,
    required this.onRevealChrome,
    required this.onPlayPause,
    required this.onSeekBackward,
    required this.onSeekForward,
    this.onScrubBackward,
    this.onScrubForward,
    this.onScrubCommit,
    this.onScrubCancel,
    this.onToggleStats,
    this.onKeySeek,
    this.onKeyVolume,
    this.onToggleMute,
    this.onToggleFullscreen,
    this.onToggleSubtitles,
    this.onEnterControls,
    this.onVolumeSwipe,
    this.onBrightnessSwipe,
    this.onSwipeEnd,
    this.onPinch,
    this.scrubActive = false,
    this.enabled = true,
    this.onTvKey,
    this.onTvKeyRepeat,
    super.key,
  });

  final Widget child;
  final Widget? overlay;
  final bool chromeVisible;
  final bool enabled;

  /// TV: sees every key first (from the surface or any control inside it);
  /// `surfaceFocused` says whether the surface itself holds primary focus.
  final KeyEventResult Function(LogicalKeyboardKey key, bool surfaceFocused)?
  onTvKey;

  /// TV: sees key repeats (e.g. holding Left/Right to accelerate scrubbing).
  final KeyEventResult Function(LogicalKeyboardKey key, bool surfaceFocused)?
  onTvKeyRepeat;
  final VoidCallback onToggleChrome;
  final VoidCallback onRevealChrome;
  final VoidCallback onPlayPause;
  final VoidCallback onSeekBackward;
  final VoidCallback onSeekForward;
  final VoidCallback? onScrubBackward;
  final VoidCallback? onScrubForward;
  final VoidCallback? onScrubCommit;
  final VoidCallback? onScrubCancel;

  /// Desktop keys (null on TV/phone): Left/Right seek & Up/Down volume while
  /// HUD is hidden (Shift+Up/Down & media volume keys anytime), M mute, F
  /// fullscreen, C subtitles. While [scrubActive] the arrows keep scrubbing.
  final void Function(bool forward)? onKeySeek;
  final void Function(int direction)? onKeyVolume;
  final VoidCallback? onToggleMute;
  final VoidCallback? onToggleFullscreen;
  final VoidCallback? onToggleSubtitles;

  /// Desktop: called when `Tab` / `Down` (or `Up`) from the video surface
  /// enters the visible HUD controls. Returns true if a control took focus.
  final bool Function()? onEnterControls;
  final bool scrubActive;

  /// Phone only (null elsewhere): a vertical swipe on the right half calls
  /// [onVolumeSwipe], on the left half [onBrightnessSwipe], with the change
  /// as a fraction of the full range; [onSwipeEnd] fires when it lifts. Swipes
  /// starting within [_edgeGuard] of the top or bottom are left to the OS.
  /// A two-finger pinch calls [onPinch] once with true (out) or false (in).
  final void Function(double delta)? onVolumeSwipe;
  final void Function(double delta)? onBrightnessSwipe;
  final VoidCallback? onSwipeEnd;
  final void Function(bool zoomIn)? onPinch;

  /// The "i" key shows or hides the stats overlay; null leaves the key alone.
  final VoidCallback? onToggleStats;

  @override
  State<PlayerGestureSurface> createState() => _PlayerGestureSurfaceState();
}

const double _edgeGuard = 40;

enum _Swipe { none, volume, brightness }

class _PlayerGestureSurfaceState extends State<PlayerGestureSurface> {
  _Swipe _swipe = _Swipe.none;
  bool _swipeDecided = false;
  Offset _swipeTravel = Offset.zero;
  double _swipeFromX = 0;
  bool _swipeAllowed = false;
  double _pinchScale = 1;
  int _maxPointers = 0;

  bool get _wantsScale =>
      widget.enabled &&
      (widget.onVolumeSwipe != null ||
          widget.onBrightnessSwipe != null ||
          widget.onPinch != null);

  void _scaleStart(ScaleStartDetails d) {
    final size = MediaQuery.sizeOf(context);
    _swipe = _Swipe.none;
    _swipeDecided = false;
    _swipeTravel = Offset.zero;
    _pinchScale = 1;
    _maxPointers = d.pointerCount;
    _swipeFromX = d.localFocalPoint.dx;
    _swipeAllowed =
        d.localFocalPoint.dy > _edgeGuard &&
        d.localFocalPoint.dy < size.height - _edgeGuard;
  }

  void _scaleUpdate(ScaleUpdateDetails d) {
    final size = MediaQuery.sizeOf(context);
    if (d.pointerCount > _maxPointers) _maxPointers = d.pointerCount;
    _pinchScale = d.scale;
    if (_maxPointers > 1) {
      _swipe = _Swipe.none;
      return;
    }
    if (!_swipeAllowed) return;
    _swipeTravel += d.focalPointDelta;
    double? delta;
    if (!_swipeDecided) {
      if (_swipeTravel.distance < kTouchSlop) return;
      _swipeDecided = true;
      if (_swipeTravel.dy.abs() > _swipeTravel.dx.abs()) {
        _swipe = _swipeFromX < size.width / 2
            ? (widget.onBrightnessSwipe != null
                  ? _Swipe.brightness
                  : _Swipe.none)
            : (widget.onVolumeSwipe != null ? _Swipe.volume : _Swipe.none);
      }
      // The travel so far (up to the first decided update) counts too.
      delta = -_swipeTravel.dy;
    }
    // A full swipe over 60% of the height covers the whole range.
    delta = (delta ?? -d.focalPointDelta.dy) / (size.height * 0.6);
    switch (_swipe) {
      case _Swipe.volume:
        widget.onVolumeSwipe!(delta);
      case _Swipe.brightness:
        widget.onBrightnessSwipe!(delta);
      case _Swipe.none:
        break;
    }
  }

  void _scaleEnd(ScaleEndDetails d) {
    if (_swipe != _Swipe.none) widget.onSwipeEnd?.call();
    if (_maxPointers > 1 && (_pinchScale > 1.15 || _pinchScale < 0.85)) {
      widget.onPinch?.call(_pinchScale > 1);
    }
    _swipe = _Swipe.none;
    _maxPointers = 0;
  }

  double? _doubleTapX;
  bool _doubleClick = false;
  final FocusNode _focusNode = FocusNode(debugLabel: 'player-surface');

  @override
  void initState() {
    super.initState();
    // When no control took focus on arrival (the controls start hidden or
    // unfocusable), the surface must, or no key reaches the handler.
    FocusManager.instance.addListener(_keepFocusInPlayer);
    FocusManager.instance.addListener(_reclaimLostFocus);
    if (widget.onTvKey != null) {
      // Two frames: a control's own autofocus is applied after the first.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && widget.enabled && !_focusNode.hasFocus) {
            _focusNode.requestFocus();
          }
        });
      });
    }
  }

  Timer? _mouseRevealCooldown;

  void _mouseMoved(PointerHoverEvent event) {
    // Every hover event restarts the hide timer, throttled with a fake-clock
    // safe timer so not every frame rebuilds.
    if (widget.chromeVisible && (_mouseRevealCooldown?.isActive ?? false)) {
      return;
    }
    _mouseRevealCooldown?.cancel();
    _mouseRevealCooldown = Timer(RivuletMotion.typeaheadDebounce, () {});
    widget.onRevealChrome();
  }

  /// The player page covers the app but the pages underneath stay in the tree
  /// and can still request focus (a row rebuilding, say). A key then lands on
  /// a poster behind the video (Space opens it over the player, Esc does
  /// nothing), so focus that moves into a covered page comes straight back.
  void _keepFocusInPlayer() {
    if (!mounted || !widget.enabled) return;
    final primary = FocusManager.instance.primaryFocus?.context;
    if (primary == null) return;
    final mine = ModalRoute.of(context);
    final theirs = ModalRoute.of(primary);
    if (mine == null || !mine.isCurrent || theirs == null) return;
    if (identical(mine, theirs)) return;
    scheduleMicrotask(() {
      if (mounted && widget.enabled && !_focusNode.hasFocus) {
        _focusNode.requestFocus();
      }
    });
  }

  /// TV & Desktop: a focused control that disappears (hidden, disposed,
  /// excluded) must never leave the remote/keyboard stranded; the surface
  /// takes over whenever this route is current and enabled.
  void _reclaimLostFocus() {
    if (!mounted || !widget.enabled) return;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;
    final primary = FocusManager.instance.primaryFocus;
    if (primary != null && primary is! FocusScopeNode) return;
    scheduleMicrotask(() {
      if (!mounted || !widget.enabled) return;
      final currentRoute = ModalRoute.of(context);
      if (currentRoute != null && !currentRoute.isCurrent) return;
      final now = FocusManager.instance.primaryFocus;
      if (now == null || now is FocusScopeNode) {
        _focusNode.requestFocus();
      }
    });
  }

  @override
  void didUpdateWidget(PlayerGestureSurface old) {
    super.didUpdateWidget(old);
    // Controls that just disappeared must not keep focus on either TV or Desktop.
    if (old.chromeVisible && !widget.chromeVisible && widget.enabled) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !widget.chromeVisible && widget.enabled) {
          _focusNode.requestFocus();
        }
      });
    }
  }

  @override
  void dispose() {
    _mouseRevealCooldown?.cancel();
    FocusManager.instance.removeListener(_reclaimLostFocus);
    FocusManager.instance.removeListener(_keepFocusInPlayer);
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: _focusNode,
    autofocus: widget.onTvKey == null,
    skipTraversal: widget.onTvKey != null,
    onKeyEvent: (node, event) {
      if (!widget.enabled) return KeyEventResult.ignored;
      if (event is KeyRepeatEvent) {
        final tvRepeat = widget.onTvKeyRepeat?.call(
          event.logicalKey,
          node.hasPrimaryFocus,
        );
        if (tvRepeat != null && tvRepeat != KeyEventResult.ignored) {
          return tvRepeat;
        }
        // Desktop: holding Left/Right while HUD is hidden (or surface focused
        // during shuttle) scrubs continuously.
        if (widget.onKeySeek != null &&
            (!widget.chromeVisible || node.hasPrimaryFocus) &&
            (event.logicalKey == LogicalKeyboardKey.arrowLeft ||
                event.logicalKey == LogicalKeyboardKey.arrowRight)) {
          final nudge = event.logicalKey == LogicalKeyboardKey.arrowRight
              ? widget.onScrubForward
              : widget.onScrubBackward;
          if (nudge == null) return KeyEventResult.ignored;
          nudge();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }
      if (event is! KeyDownEvent) return KeyEventResult.ignored;
      final tvResult = widget.onTvKey?.call(
        event.logicalKey,
        node.hasPrimaryFocus,
      );
      if (tvResult != null && tvResult != KeyEventResult.ignored) {
        return tvResult;
      }
      final key = event.logicalKey;
      final isTyping =
          FocusManager.instance.primaryFocus?.context?.widget is EditableText;
      if (key == LogicalKeyboardKey.space && !isTyping) {
        widget.onPlayPause();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.keyI &&
          !isTyping &&
          widget.onToggleStats != null) {
        widget.onToggleStats!();
        return KeyEventResult.handled;
      }
      // Desktop keyboard handling: cleanly separates hidden-HUD shortcuts from
      // visible-HUD directional control navigation.
      if (widget.onKeySeek != null && !isTyping) {
        final keyboard = HardwareKeyboard.instance;
        final noSystemMod =
            !keyboard.isControlPressed &&
            !keyboard.isMetaPressed &&
            !keyboard.isAltPressed;
        if (noSystemMod) {
          // Hardware volume keys and Shift+Up/Down adjust volume anytime.
          if (key == LogicalKeyboardKey.audioVolumeUp ||
              (keyboard.isShiftPressed &&
                  key == LogicalKeyboardKey.arrowUp)) {
            if (widget.onKeyVolume != null) {
              widget.onKeyVolume!(1);
              return KeyEventResult.handled;
            }
          }
          if (key == LogicalKeyboardKey.audioVolumeDown ||
              (keyboard.isShiftPressed &&
                  key == LogicalKeyboardKey.arrowDown)) {
            if (widget.onKeyVolume != null) {
              widget.onKeyVolume!(-1);
              return KeyEventResult.handled;
            }
          }
          // Letter shortcuts work while surface or HUD holds focus.
          if (key == LogicalKeyboardKey.keyM && widget.onToggleMute != null) {
            widget.onToggleMute!();
            return KeyEventResult.handled;
          }
          if (key == LogicalKeyboardKey.keyF &&
              widget.onToggleFullscreen != null) {
            widget.onToggleFullscreen!();
            return KeyEventResult.handled;
          }
          if (key == LogicalKeyboardKey.keyC &&
              widget.onToggleSubtitles != null) {
            widget.onToggleSubtitles!();
            return KeyEventResult.handled;
          }
          // Tab reveals hidden HUD and enters controls from the surface; when
          // HUD is already visible, let Flutter's native Tab traversal walk
          // every HUD control in order.
          if (key == LogicalKeyboardKey.tab) {
            if (!widget.chromeVisible) {
              widget.onRevealChrome();
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) widget.onEnterControls?.call();
              });
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          }
          // Hidden HUD: Left/Right seek ±10s, Up/Down adjust volume ±5%.
          if (!widget.chromeVisible) {
            if (!widget.scrubActive &&
                (key == LogicalKeyboardKey.arrowLeft ||
                    key == LogicalKeyboardKey.arrowRight)) {
              widget.onKeySeek!(key == LogicalKeyboardKey.arrowRight);
              return KeyEventResult.handled;
            }
            if (key == LogicalKeyboardKey.arrowUp ||
                key == LogicalKeyboardKey.arrowDown) {
              widget.onKeyVolume?.call(
                key == LogicalKeyboardKey.arrowUp ? 1 : -1,
              );
              if (widget.onKeyVolume != null) return KeyEventResult.handled;
            }
          } else if (node.hasPrimaryFocus) {
            // Visible HUD while video surface holds primary focus:
            // Down / Up enters the HUD controls; Left / Right scrub if active
            // or seek ±10s when not yet inside a control.
            if (key == LogicalKeyboardKey.arrowDown ||
                key == LogicalKeyboardKey.arrowUp) {
              if (widget.onEnterControls?.call() ?? false) {
                return KeyEventResult.handled;
              }
            }
            if (!widget.scrubActive &&
                (key == LogicalKeyboardKey.arrowLeft ||
                    key == LogicalKeyboardKey.arrowRight)) {
              widget.onKeySeek!(key == LogicalKeyboardKey.arrowRight);
              return KeyEventResult.handled;
            }
          } else {
            // A HUD control or scrubber holds focus: never hijack arrow keys!
            return KeyEventResult.ignored;
          }
        }
      }
      if (!widget.chromeVisible &&
          <LogicalKeyboardKey>{
            LogicalKeyboardKey.arrowLeft,
            LogicalKeyboardKey.arrowRight,
            LogicalKeyboardKey.arrowUp,
            LogicalKeyboardKey.arrowDown,
          }.contains(key)) {
        widget.onRevealChrome();
        return KeyEventResult.handled;
      }
      if (widget.chromeVisible && node.hasPrimaryFocus) {
        final callback = switch (key) {
          LogicalKeyboardKey.arrowLeft => widget.onScrubBackward,
          LogicalKeyboardKey.arrowRight => widget.onScrubForward,
          LogicalKeyboardKey.enter ||
          LogicalKeyboardKey.numpadEnter ||
          LogicalKeyboardKey.select ||
          LogicalKeyboardKey.gameButtonA => widget.onScrubCommit,
          LogicalKeyboardKey.escape => widget.onScrubCancel,
          _ => null,
        };
        if (callback != null) {
          callback();
          return KeyEventResult.handled;
        }
      }
      return KeyEventResult.ignored;
    },
    child: MouseRegion(
      // A moving mouse wakes the hidden controls and keeps them up (desktop).
      onHover: widget.enabled ? _mouseMoved : null,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: widget.enabled ? widget.onToggleChrome : null,
            onScaleStart: _wantsScale ? _scaleStart : null,
            onScaleUpdate: _wantsScale ? _scaleUpdate : null,
            onScaleEnd: _wantsScale ? _scaleEnd : null,
            onDoubleTapDown: widget.enabled
                ? (details) {
                    _doubleTapX = details.globalPosition.dx;
                    _doubleClick = details.kind == PointerDeviceKind.mouse;
                  }
                : null,
            onDoubleTap: widget.enabled
                ? () {
                    if (_doubleClick && widget.onToggleFullscreen != null) {
                      widget.onToggleFullscreen!();
                      _doubleTapX = null;
                      return;
                    }
                    final width = MediaQuery.sizeOf(context).width;
                    final x = _doubleTapX;
                    if (x == null) return;
                    if (x < width / 3 || x > width * 2 / 3) {
                      AppHaptics.light(context);
                    }
                    if (x < width / 3) widget.onSeekBackward();
                    if (x > width * 2 / 3) widget.onSeekForward();
                    _doubleTapX = null;
                  }
                : null,
            onDoubleTapCancel: widget.enabled ? () => _doubleTapX = null : null,
            child: widget.child,
          ),
          ?widget.overlay,
        ],
      ),
    ),
  );
}
