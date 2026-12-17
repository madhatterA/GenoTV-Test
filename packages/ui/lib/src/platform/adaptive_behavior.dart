import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../accessibility/ui_accessibility.dart';
import '../theme/rivulet_tokens.dart';
import 'form_factor.dart';
import 'siri_remote.dart';

/// Input/output facts the composition root supplies (Part boundary: widgets
/// never read `dart:io` or `defaultTargetPlatform`). Defaults describe a
/// pointer + keyboard desktop; a touch phone or D-pad host passes its own.
@immutable
class PlatformCapabilities {
  const PlatformCapabilities({this.isTv = false, this.remoteTouches});
  const PlatformCapabilities.touch() : this();
  const PlatformCapabilities.directionalPad({Stream<SiriTouch>? remoteTouches})
    : this(isTv: true, remoteTouches: remoteTouches);
  final bool isTv;

  /// The remote's touch surface (Apple TV): swipes scrub in the player and
  /// never move focus. Null when the remote has no touch surface.
  final Stream<SiriTouch>? remoteTouches;
}

/// Which input the user used last (DESIGN_SPEC §6.2).
enum InputMode { touch, pointer, keyboard, remote }

/// What a widget asks [AdaptiveBehavior.of] for.
@immutable
class DeviceProfile {
  const DeviceProfile({
    required this.formFactor,
    required this.inputMode,
    required this.blurAllowed,
    required this.capabilities,
  });

  final FormFactor formFactor;
  final InputMode inputMode;
  final bool blurAllowed;
  final PlatformCapabilities capabilities;
}

/// Touch only where a phone is the form factor; desktop starts as pointer and
/// becomes touch after a real touch PointerEvent (DESIGN_SPEC §6.2).
InputMode _initialInputMode(bool isTv, Size size) {
  final formFactor = resolveFormFactor(
    isTv: isTv,
    platform: defaultTargetPlatform,
    size: size,
  );
  return switch (formFactor) {
    FormFactor.tv => InputMode.remote,
    FormFactor.phone => InputMode.touch,
    _ => InputMode.pointer,
  };
}

/// The single place layout/input capability queries live. The composition
/// root passes the TV flag as `capabilities.isTv`; this widget
/// owns the live [InputMode].
class AdaptiveBehavior extends StatefulWidget {
  const AdaptiveBehavior({
    this.capabilities = const PlatformCapabilities(),
    this.initialInputMode,
    this.inputModeNotifier,
    required this.child,
    super.key,
  });

  final PlatformCapabilities capabilities;
  final InputMode? initialInputMode;
  final ValueNotifier<InputMode>? inputModeNotifier;
  final Widget child;

  /// Live [InputMode] notifier owned by the enclosing [AdaptiveBehavior], if
  /// any. Modal routes pass this through so opening a dialog, sheet, or menu
  /// never resets Desktop keyboard mode back to pointer.
  static ValueNotifier<InputMode>? inputModeNotifierOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_InputScope>()?.notifier;

  static PlatformCapabilities capabilitiesOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_Config>()?.capabilities ??
      const PlatformCapabilities();

  /// Form factor only. Unlike [of], does not rebuild the caller when the
  /// input mode changes.
  static FormFactor formFactorOf(BuildContext context) => resolveFormFactor(
    isTv: capabilitiesOf(context).isTv,
    platform: defaultTargetPlatform,
    size: MediaQuery.sizeOf(context),
  );

  /// iPhone-class device: the one place that picks iOS-only phone behaviour
  /// (interactive back swipe).
  static bool isIosPhone(BuildContext context) =>
      defaultTargetPlatform == TargetPlatform.iOS &&
      formFactorOf(context) == FormFactor.phone;

  /// Desktop shortcuts use Cmd on macOS and Ctrl elsewhere.
  static bool get usesCommandKey =>
      defaultTargetPlatform == TargetPlatform.macOS;

  /// Whether the OS's main shortcut modifier is held (Cmd on macOS, Ctrl else).
  static bool primaryModifierHeld() => usesCommandKey
      ? HardwareKeyboard.instance.isMetaPressed
      : HardwareKeyboard.instance.isControlPressed;

  /// Form factor, live input mode and blur permission. Rebuilds the caller
  /// when the input mode, size or accessibility opacity changes.
  static DeviceProfile of(BuildContext context) {
    final capabilities = capabilitiesOf(context);
    final isTv = capabilities.isTv;
    final formFactor = resolveFormFactor(
      isTv: isTv,
      platform: defaultTargetPlatform,
      size: MediaQuery.sizeOf(context),
    );
    final notifier = context
        .dependOnInheritedWidgetOfExactType<_InputScope>()
        ?.notifier;
    return DeviceProfile(
      formFactor: formFactor,
      inputMode:
          notifier?.value ??
          _initialInputMode(isTv, MediaQuery.sizeOf(context)),
      blurAllowed:
          formFactor != FormFactor.tv && !UiAccessibility.opaqueOf(context),
      capabilities: capabilities,
    );
  }

  /// Every row of DESIGN_SPEC §4.5 for the current form factor and window.
  static RivuletSizes sizesOf(BuildContext context) =>
      RivuletSizes.of(formFactorOf(context), MediaQuery.sizeOf(context));

  /// Minimum hit target: 48 while the last input was touch, else §4.5's
  /// value; 0 on TV (focus, not hit targets).
  static double hitTargetOf(BuildContext context) {
    final profile = of(context);
    final sizes = RivuletSizes.of(
      profile.formFactor,
      MediaQuery.sizeOf(context),
    );
    if (profile.inputMode == InputMode.touch) {
      return RivuletSizes.touchHitTarget;
    }
    return sizes.minHitTarget ?? 0;
  }

  /// Phone-sized window (`shortestSide < 600`).
  static bool isCompactShortestSide(BuildContext context) =>
      MediaQuery.sizeOf(context).shortestSide < 600;

  /// Landscape-phone height (`height < 500`).
  static bool isShortHeight(BuildContext context) =>
      MediaQuery.sizeOf(context).height < 500;

  /// Full-width side panels below this width (`width < 700`).
  static bool isNarrowWidth(BuildContext context) =>
      MediaQuery.sizeOf(context).width < 700;

  @override
  State<AdaptiveBehavior> createState() => _AdaptiveBehaviorState();
}

class _AdaptiveBehaviorState extends State<AdaptiveBehavior> {
  ValueNotifier<InputMode>? _ownedMode;
  bool _listening = false;

  ValueNotifier<InputMode> get _mode =>
      widget.inputModeNotifier ??
      (_ownedMode ??= ValueNotifier<InputMode>(
        widget.initialInputMode ??
            _initialInputMode(
              widget.capabilities.isTv,
              MediaQuery.sizeOf(context),
            ),
      ));

  bool get _isTv => widget.capabilities.isTv;

  void _syncListeners() {
    final shouldListen = widget.inputModeNotifier == null;
    if (shouldListen == _listening) return;
    if (shouldListen) {
      GestureBinding.instance.pointerRouter.addGlobalRoute(_onPointer);
      HardwareKeyboard.instance.addHandler(_onKey);
    } else {
      GestureBinding.instance.pointerRouter.removeGlobalRoute(_onPointer);
      HardwareKeyboard.instance.removeHandler(_onKey);
    }
    _listening = shouldListen;
  }

  @override
  void initState() {
    super.initState();
    _syncListeners();
  }

  @override
  void didUpdateWidget(AdaptiveBehavior oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.inputModeNotifier != widget.inputModeNotifier) {
      if (widget.inputModeNotifier != null) {
        _ownedMode?.dispose();
        _ownedMode = null;
      }
      _syncListeners();
    }
    if (_isTv) _set(InputMode.remote);
  }

  @override
  void dispose() {
    if (_listening) {
      GestureBinding.instance.pointerRouter.removeGlobalRoute(_onPointer);
      HardwareKeyboard.instance.removeHandler(_onKey);
      _listening = false;
    }
    _ownedMode?.dispose();
    super.dispose();
  }

  void _set(InputMode mode) {
    final notifier = widget.inputModeNotifier ?? _ownedMode;
    if (notifier != null && notifier.value != mode) {
      notifier.value = mode;
    }
  }

  void _onPointer(PointerEvent event) {
    if (_isTv) return;
    if (event is! PointerDownEvent && event is! PointerHoverEvent) return;
    switch (event.kind) {
      case PointerDeviceKind.touch:
        _set(InputMode.touch);
      case PointerDeviceKind.mouse || PointerDeviceKind.trackpad:
        _set(InputMode.pointer);
      default:
    }
  }

  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    if (_isTv) {
      _set(InputMode.remote);
    } else if (_navigationKeys.contains(event.logicalKey)) {
      _set(InputMode.keyboard);
    }
    return false;
  }

  static final _navigationKeys = {
    LogicalKeyboardKey.arrowUp,
    LogicalKeyboardKey.arrowDown,
    LogicalKeyboardKey.arrowLeft,
    LogicalKeyboardKey.arrowRight,
    LogicalKeyboardKey.tab,
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.numpadEnter,
    LogicalKeyboardKey.select,
    LogicalKeyboardKey.space,
  };

  @override
  Widget build(BuildContext context) => _Config(
    capabilities: widget.capabilities,
    child: _InputScope(notifier: _mode, child: widget.child),
  );
}

class _Config extends InheritedWidget {
  const _Config({required this.capabilities, required super.child});

  final PlatformCapabilities capabilities;

  @override
  bool updateShouldNotify(_Config oldWidget) =>
      capabilities != oldWidget.capabilities;
}

class _InputScope extends InheritedNotifier<ValueNotifier<InputMode>> {
  const _InputScope({required super.notifier, required super.child});
}
