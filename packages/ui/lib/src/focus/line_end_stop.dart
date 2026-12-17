import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';

/// Keeps forward line-end navigation on the line (DESIGN_SPEC §6.4 rules 1 and
/// 3): while [active], pressing the forward edge arrow (`arrowRight` in LTR,
/// `arrowLeft` in RTL) on [child] does nothing instead of jumping to the
/// nearest focusable elsewhere on screen.
class LineEndStop extends StatelessWidget {
  const LineEndStop({required this.active, required this.child, super.key});

  final bool active;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final endKey = Directionality.of(context) == TextDirection.rtl
        ? LogicalKeyboardKey.arrowLeft
        : LogicalKeyboardKey.arrowRight;
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) =>
          active && event is! KeyUpEvent && event.logicalKey == endKey
          ? KeyEventResult.handled
          : KeyEventResult.ignored,
      child: child,
    );
  }
}
