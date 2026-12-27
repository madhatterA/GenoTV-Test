import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../platform/adaptive_behavior.dart';
import '../theme/rivulet_tokens.dart';
import 'glass_surface.dart';

/// Phone picker route (DESIGN_SPEC §5.2 and §8.6).
Future<T?> showAppSheet<T>(BuildContext context, WidgetBuilder builder) async {
  final reduceMotion = MediaQuery.disableAnimationsOf(context);
  final profile = AdaptiveBehavior.of(context);
  final inputModeNotifier = AdaptiveBehavior.inputModeNotifierOf(context);
  final opener = FocusManager.instance.primaryFocus;
  final result = await Navigator.of(context, rootNavigator: true).push<T>(
    _AppSheetRoute<T>(
      builder: builder,
      themes: InheritedTheme.capture(
        from: context,
        to: Navigator.of(context, rootNavigator: true).context,
      ),
      capabilities: profile.capabilities,
      initialInputMode: profile.inputMode,
      inputModeNotifier: inputModeNotifier,
      reduceMotion: reduceMotion,
      label: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      scrim: RivuletTokens.of(context).colors.scrimMenu,
    ),
  );
  _restoreSheetOpenerFocus(opener);
  return result;
}

void _restoreSheetOpenerFocus(FocusNode? opener) {
  if (opener == null) return;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final ctx = opener.context;
    if (ctx == null || !ctx.mounted || !opener.canRequestFocus) return;
    final route = ModalRoute.of(ctx);
    if (route != null && !route.isCurrent) return;
    opener.requestFocus();
  });
  WidgetsBinding.instance.scheduleFrame();
}

class _AppSheetRoute<T> extends PopupRoute<T> {
  _AppSheetRoute({
    required this.builder,
    required this.themes,
    required this.capabilities,
    required this.initialInputMode,
    required this.inputModeNotifier,
    required this.reduceMotion,
    required this.label,
    required this.scrim,
  });

  final WidgetBuilder builder;
  final CapturedThemes themes;
  final PlatformCapabilities capabilities;
  final InputMode initialInputMode;
  final ValueNotifier<InputMode>? inputModeNotifier;
  final bool reduceMotion;
  final String label;
  final Color scrim;

  @override
  Duration get transitionDuration =>
      reduceMotion ? RivuletMotion.press : RivuletMotion.panel;
  @override
  bool get barrierDismissible => true;
  @override
  Color get barrierColor => scrim;
  @override
  String get barrierLabel => label;

  bool get _entranceInFlight {
    final anim = animation;
    return anim != null && anim.status == AnimationStatus.forward;
  }

  void _handleBarrierDismiss() {
    if (_entranceInFlight) return;
    navigator?.maybePop();
  }

  @override
  Widget buildModalBarrier() {
    if (barrierColor.a != 0 && !offstage) {
      final color = animation!.drive(
        ColorTween(
          begin: barrierColor.withValues(alpha: 0),
          end: barrierColor,
        ).chain(CurveTween(curve: barrierCurve)),
      );
      return AnimatedModalBarrier(
        color: color,
        dismissible: barrierDismissible,
        semanticsLabel: barrierLabel,
        barrierSemanticsDismissible: semanticsDismissible,
        onDismiss: _handleBarrierDismiss,
      );
    }
    return ModalBarrier(
      dismissible: barrierDismissible,
      semanticsLabel: barrierLabel,
      barrierSemanticsDismissible: semanticsDismissible,
      onDismiss: _handleBarrierDismiss,
    );
  }

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) => themes.wrap(
    AdaptiveBehavior(
      capabilities: capabilities,
      initialInputMode: initialInputMode,
      inputModeNotifier: inputModeNotifier,
      child: Shortcuts(
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.escape): DismissIntent(),
          SingleActivator(LogicalKeyboardKey.goBack): DismissIntent(),
          SingleActivator(LogicalKeyboardKey.gameButtonB): DismissIntent(),
        },
        child: Actions(
          actions: {
            DismissIntent: CallbackAction<DismissIntent>(
              onInvoke: (_) => Navigator.of(context).pop(),
            ),
          },
          child: _SheetFocusScope(
            onDismiss: () => Navigator.of(context).maybePop(),
            child: Builder(
              builder: (sheetContext) => AppSheet(child: builder(sheetContext)),
            ),
          ),
        ),
      ),
    ),
  );

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final curved = animation.drive(CurveTween(curve: RivuletMotion.drawer));
    final faded = FadeTransition(opacity: curved, child: child);
    if (reduceMotion) return faded;
    return SlideTransition(
      position: curved.drive(
        Tween(begin: const Offset(0, 1), end: Offset.zero),
      ),
      child: faded,
    );
  }
}

class _SheetFocusScope extends StatefulWidget {
  const _SheetFocusScope({required this.onDismiss, required this.child});
  final VoidCallback onDismiss;
  final Widget child;

  @override
  State<_SheetFocusScope> createState() => _SheetFocusScopeState();
}

class _SheetFocusScopeState extends State<_SheetFocusScope> {
  final _node = FocusScopeNode(
    traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
    directionalTraversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
  );

  @override
  void dispose() {
    _node.dispose();
    super.dispose();
  }

  bool _isEditingText(FocusNode? primary) {
    final ctx = primary?.context;
    if (ctx == null) return false;
    return ctx.widget is EditableText ||
        ctx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    final primary = FocusManager.instance.primaryFocus;
    final editingText = _isEditingText(primary);
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.backspace) {
      if (editingText) return KeyEventResult.ignored;
      widget.onDismiss();
      return KeyEventResult.handled;
    }
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final direction = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowUp => TraversalDirection.up,
      LogicalKeyboardKey.arrowDown => TraversalDirection.down,
      LogicalKeyboardKey.arrowLeft => TraversalDirection.left,
      LogicalKeyboardKey.arrowRight => TraversalDirection.right,
      _ => null,
    };
    if (direction == null) return KeyEventResult.ignored;
    if (editingText &&
        (direction == TraversalDirection.left ||
            direction == TraversalDirection.right)) {
      return KeyEventResult.ignored;
    }
    if (primary != null &&
        primary != _node &&
        _node.descendants.contains(primary)) {
      primary.focusInDirection(direction);
    } else {
      _node.nextFocus();
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => FocusScope(
    node: _node,
    autofocus: true,
    onKeyEvent: _onKeyEvent,
    child: widget.child,
  );
}

class AppSheet extends StatefulWidget {
  const AppSheet({required this.child, super.key});

  final Widget child;

  static bool contains(BuildContext context) =>
      context.findAncestorWidgetOfExactType<AppSheet>() != null;

  @override
  State<AppSheet> createState() => _AppSheetState();
}

class _AppSheetState extends State<AppSheet>
    with SingleTickerProviderStateMixin {
  late final AnimationController _drag = AnimationController.unbounded(
    vsync: this,
  );

  @override
  void dispose() {
    _drag.dispose();
    super.dispose();
  }

  void _settle() {
    _drag.animateTo(
      0,
      duration: effectiveDuration(context, RivuletMotion.panel),
      curve: RivuletMotion.drawer,
    );
  }

  @override
  Widget build(BuildContext context) {
    final height = MediaQuery.sizeOf(context).height * 0.85;
    final colors = RivuletTokens.of(context).colors;
    return Align(
      alignment: Alignment.bottomCenter,
      child: AnimatedBuilder(
        animation: _drag,
        builder: (context, child) =>
            Transform.translate(offset: Offset(0, _drag.value), child: child),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onVerticalDragStart: (_) => _drag.stop(),
          onVerticalDragUpdate: (details) =>
              _drag.value = (_drag.value + details.delta.dy).clamp(0, height),
          onVerticalDragCancel: _settle,
          onVerticalDragEnd: (details) {
            if (_drag.value > height * 0.3 ||
                details.velocity.pixelsPerSecond.dy > 700) {
              Navigator.of(context).pop();
            } else {
              _settle();
            }
          },
          child: RepaintBoundary(
            child: SizedBox(
              key: const ValueKey('app-sheet'),
              width: double.infinity,
              height: height,
              child: GlassSurface(
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(RivuletRadius.sheet),
                ),
                child: Material(
                  color: Colors.transparent,
                  child: SafeArea(
                    top: false,
                    child: Column(
                      children: [
                        SizedBox(
                          key: const ValueKey('app-sheet-handle'),
                          height: RivuletSizes.touchHitTarget,
                          child: Center(
                            child: Container(
                              width: 36,
                              height: 4,
                              decoration: BoxDecoration(
                                color: colors.textTertiary.withValues(
                                  alpha: 0.45,
                                ),
                                borderRadius: BorderRadius.circular(
                                  RivuletRadius.full,
                                ),
                              ),
                            ),
                          ),
                        ),
                        Expanded(child: widget.child),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
