import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../accessibility/ui_accessibility.dart';
import '../l10n/app_text.dart';
import '../platform/adaptive_behavior.dart';
import '../platform/form_factor.dart';
import '../theme/rivulet_tokens.dart';
import 'app_row.dart';
import 'glass_surface.dart';

Future<T?> showAppChoiceDialog<T>({
  required BuildContext context,
  required String title,
  required Map<T, String> options,
  required T current,
}) {
  final entries = options.entries.toList(growable: false);
  final hasMatch = entries.any((entry) => entry.key == current);
  return showAppDialog<T>(
    context: context,
    builder: (context) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppText(title, style: RivuletTokens.of(context).typeStyles.title),
        const SizedBox(height: RivuletSpacing.s24),
        for (var i = 0; i < entries.length; i++)
          AppRow(
            key: ValueKey<String>('choice-option-${entries[i].key}'),
            label: entries[i].value,
            selected: entries[i].key == current,
            autofocus: hasMatch ? entries[i].key == current : i == 0,
            onActivate: () => Navigator.of(context).pop(entries[i].key),
          ),
      ],
    ),
  );
}

Future<T?> showAppDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
}) async {
  final profile = AdaptiveBehavior.of(context);
  final inputModeNotifier = AdaptiveBehavior.inputModeNotifierOf(context);
  final opaque = UiAccessibility.opaqueOf(context);
  final reduced = MediaQuery.disableAnimationsOf(context);
  final maxWidth = AdaptiveBehavior.sizesOf(context).dialogMaxWidth;
  final opener = FocusManager.instance.primaryFocus;
  final result = await showGeneralDialog<T>(
    context: context,
    useRootNavigator: false,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    transitionDuration: reduced ? RivuletMotion.press : RivuletMotion.base,
    pageBuilder: (routeContext, _, _) => AdaptiveBehavior(
      capabilities: profile.capabilities,
      initialInputMode: profile.inputMode,
      inputModeNotifier: inputModeNotifier,
      child: UiAccessibility(
        reduceTransparency: opaque,
        child: Shortcuts(
          shortcuts: const {
            SingleActivator(LogicalKeyboardKey.escape): DismissIntent(),
            SingleActivator(LogicalKeyboardKey.goBack): DismissIntent(),
            SingleActivator(LogicalKeyboardKey.gameButtonB): DismissIntent(),
          },
          child: Actions(
            actions: {
              DismissIntent: CallbackAction<DismissIntent>(
                onInvoke: (_) => Navigator.of(routeContext).pop(),
              ),
            },
            child: _DialogFocusScope(
              onDismiss: () => Navigator.of(routeContext).maybePop(),
              child: SafeArea(
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(RivuletSpacing.s16),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxWidth),
                      child: Material(
                        type: MaterialType.transparency,
                        child: GlassSurface(
                          radius: RivuletRadius.large,
                          padding: const EdgeInsets.all(RivuletSpacing.s24),
                          child: FocusTraversalGroup(
                            child: SingleChildScrollView(
                              child: Builder(builder: builder),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
    transitionBuilder: (_, animation, _, child) {
      final curved = animation.drive(CurveTween(curve: RivuletMotion.easeOut));
      final faded = FadeTransition(opacity: curved, child: child);
      return profile.formFactor == FormFactor.tv || reduced
          ? faded
          : ScaleTransition(
              scale: curved.drive(Tween(begin: 0.96, end: 1.0)),
              child: faded,
            );
    },
  );
  _restoreOpenerFocus(opener);
  return result;
}

void _restoreOpenerFocus(FocusNode? opener) {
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

class _DialogFocusScope extends StatefulWidget {
  const _DialogFocusScope({required this.onDismiss, required this.child});
  final VoidCallback onDismiss;
  final Widget child;

  @override
  State<_DialogFocusScope> createState() => _DialogFocusScopeState();
}

class _DialogFocusScopeState extends State<_DialogFocusScope> {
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
