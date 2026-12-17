import '../l10n_gen/app_strings.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../components/glass_surface.dart';
import '../focus/focusable_action.dart';
import '../l10n/app_text.dart';
import '../platform/adaptive_behavior.dart';
import '../platform/form_factor.dart';
import '../theme/rivulet_tokens.dart';

/// One context menu action.
class MediaContextAction {
  const MediaContextAction({
    required this.label,
    required this.onSelected,
    this.icon,
  });

  final String label;
  final IconData? icon;
  final VoidCallback onSelected;
}

/// Focus-trapped media context menu (DESIGN_SPEC §6.3, §8.9): a glass popover
/// at [anchor] on desktop and phone, a centred dialog on TV or without an
/// anchor. A closed-loop [FocusScope] traps directional/Tab focus inside while
/// it is open; Escape/Back/Backspace or picking an action closes it and
/// restores focus post-frame to [returnFocusTo] (or the captured opener).
Future<void> showMediaContextMenu({
  required BuildContext context,
  required List<MediaContextAction> actions,
  FocusNode? returnFocusTo,
  Offset? anchor,
}) async {
  final profile = AdaptiveBehavior.of(context);
  final inputModeNotifier = AdaptiveBehavior.inputModeNotifierOf(context);
  final tv = profile.formFactor == FormFactor.tv;
  final safePadding = MediaQuery.paddingOf(context);
  final reduced = MediaQuery.disableAnimationsOf(context);
  final opener = returnFocusTo ?? FocusManager.instance.primaryFocus;
  await showGeneralDialog<void>(
    context: context,
    // DESIGN_SPEC §5.2 dialog/popover/context menu: scale 0.96 -> 1 + fade,
    // `base`, easeOut; TV and reduced motion fade only.
    transitionDuration: reduced ? RivuletMotion.press : RivuletMotion.base,
    transitionBuilder: (_, animation, _, child) {
      final curved = animation.drive(CurveTween(curve: RivuletMotion.easeOut));
      final faded = FadeTransition(opacity: curved, child: child);
      return tv || reduced
          ? faded
          : ScaleTransition(
              scale: curved.drive(Tween(begin: 0.96, end: 1.0)),
              child: faded,
            );
    },
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: anchor == null || tv
        ? RivuletTokens.of(context).colors.scrim
        : Colors.transparent,
    pageBuilder: (dialogContext, _, _) {
      final menu = Material(
        type: MaterialType.transparency,
        child: Shortcuts(
          shortcuts: const {
            SingleActivator(LogicalKeyboardKey.escape): DismissIntent(),
            SingleActivator(LogicalKeyboardKey.goBack): DismissIntent(),
            SingleActivator(LogicalKeyboardKey.gameButtonB): DismissIntent(),
          },
          child: Actions(
            actions: {
              DismissIntent: CallbackAction<DismissIntent>(
                onInvoke: (_) => Navigator.of(dialogContext).pop(),
              ),
            },
            child: _MenuFocusScope(
              onDismiss: () => Navigator.of(dialogContext).maybePop(),
              child: Semantics(
                container: true,
                label: AppStrings.of(context).menu_mediaOptions,
                child: GlassSurface(
                  radius: RivuletRadius.large,
                  padding: const EdgeInsets.all(RivuletSpacing.s8),
                  child: IntrinsicWidth(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        for (final action in actions)
                          _MenuRow(
                            action: action,
                            autofocus: action == actions.first,
                            onDone: () => Navigator.of(dialogContext).pop(),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      return AdaptiveBehavior(
        capabilities: profile.capabilities,
        initialInputMode: profile.inputMode,
        inputModeNotifier: inputModeNotifier,
        child: SafeArea(
          child: anchor == null || tv
              ? Center(child: menu)
              : CustomSingleChildLayout(
                  delegate: _AnchoredMenuLayout(
                    anchor - Offset(safePadding.left, safePadding.top),
                  ),
                  child: menu,
                ),
        ),
      );
    },
  );
  _restoreMenuOpenerFocus(opener);
}

void _restoreMenuOpenerFocus(FocusNode? opener) {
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

class _MenuFocusScope extends StatefulWidget {
  const _MenuFocusScope({required this.onDismiss, required this.child});
  final VoidCallback onDismiss;
  final Widget child;

  @override
  State<_MenuFocusScope> createState() => _MenuFocusScopeState();
}

class _MenuFocusScopeState extends State<_MenuFocusScope> {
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

class _MenuRow extends StatelessWidget {
  const _MenuRow({
    required this.action,
    required this.autofocus,
    required this.onDone,
  });

  final MediaContextAction action;
  final bool autofocus;
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    return FocusableAction(
      autofocus: autofocus,
      semanticLabel: action.label,
      minSize: AdaptiveBehavior.hitTargetOf(context),
      focusRadius: BorderRadius.circular(RivuletRadius.medium),
      onActivate: () {
        onDone();
        action.onSelected();
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: RivuletSpacing.s12),
        child: Row(
          children: <Widget>[
            if (action.icon != null) ...<Widget>[
              Icon(
                action.icon,
                size: AdaptiveBehavior.sizesOf(context).iconGlyph,
                color: tokens.colors.textPrimary,
              ),
              const SizedBox(width: RivuletSpacing.s12),
            ],
            Expanded(
              child: AppText(action.label, style: tokens.typeStyles.label),
            ),
          ],
        ),
      ),
    );
  }
}

/// Puts the menu's top-left corner at the pointer, shifted back inside the
/// screen when it would overflow.
class _AnchoredMenuLayout extends SingleChildLayoutDelegate {
  const _AnchoredMenuLayout(this.anchor);

  final Offset anchor;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size childSize) => Offset(
    anchor.dx.clamp(0, size.width - childSize.width),
    anchor.dy.clamp(0, size.height - childSize.height),
  );

  @override
  bool shouldRelayout(_AnchoredMenuLayout old) => old.anchor != anchor;
}
