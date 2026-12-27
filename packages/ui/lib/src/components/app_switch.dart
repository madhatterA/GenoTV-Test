import 'package:flutter/widgets.dart';

import '../platform/adaptive_behavior.dart';
import '../platform/form_factor.dart';
import '../theme/rivulet_tokens.dart';

/// The visual switch; its containing AppRow owns activation and focus.
class AppSwitch extends StatefulWidget {
  const AppSwitch({required this.value, super.key});

  final bool value;

  @override
  State<AppSwitch> createState() => _AppSwitchState();
}

class _AppSwitchState extends State<AppSwitch>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: RivuletMotion.fast,
    value: widget.value ? 1 : 0,
  );
  late final _alignment = AlignmentTween(
    begin: Alignment.centerLeft,
    end: Alignment.centerRight,
  ).animate(_controller.drive(CurveTween(curve: RivuletMotion.spring)));

  bool _instant(BuildContext context) =>
      AdaptiveBehavior.formFactorOf(context) == FormFactor.tv ||
      MediaQuery.disableAnimationsOf(context);

  @override
  void didUpdateWidget(covariant AppSwitch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value) {
      if (_instant(context)) {
        _controller.value = widget.value ? 1 : 0;
      } else {
        _controller.duration = effectiveDuration(context, RivuletMotion.fast);
        widget.value ? _controller.forward() : _controller.reverse();
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = RivuletTokens.of(context).colors;
    final duration = _instant(context)
        ? Duration.zero
        : effectiveDuration(context, RivuletMotion.fast);
    return Semantics(
      toggled: widget.value,
      child: AnimatedContainer(
        duration: duration,
        curve: RivuletMotion.spring,
        width: 44,
        height: 28,
        padding: const EdgeInsets.all(RivuletSpacing.s4),
        decoration: BoxDecoration(
          color: widget.value ? colors.accent : colors.tintFillHover,
          borderRadius: BorderRadius.circular(RivuletRadius.full),
        ),
        child: AlignTransition(
          alignment: _alignment,
          child: SizedBox(
            width: 20,
            height: 20,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: widget.value ? colors.onAccent : colors.textSecondary,
                shape: BoxShape.circle,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
