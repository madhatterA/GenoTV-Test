import 'package:flutter/material.dart';
import 'package:skeletonizer/skeletonizer.dart';

import '../platform/adaptive_behavior.dart';
import '../platform/form_factor.dart';
import '../theme/rivulet_tokens.dart';

/// Bones for a detail page whose details are still loading (SPEED_PLAN P5).
/// Always in the tree so the page keeps its state when [loading] ends.
class DetailSkeleton extends StatelessWidget {
  const DetailSkeleton({
    required this.loading,
    required this.child,
    this.ignorePointers = false,
    super.key,
  });

  final bool loading;
  final Widget child;
  final bool ignorePointers;

  @override
  Widget build(BuildContext context) {
    final colors = RivuletTokens.of(context).colors;
    final still =
        AdaptiveBehavior.formFactorOf(context) == FormFactor.tv ||
        MediaQuery.disableAnimationsOf(context);
    return Skeletonizer(
      enabled: loading,
      ignorePointers: ignorePointers,
      effect: still
          ? SolidColorEffect(color: colors.tintFill)
          : PulseEffect(
              from: colors.tintFill,
              to: colors.tintFillHover,
              duration: RivuletMotion.skeletonPulse,
            ),
      enableSwitchAnimation: false,
      child: child,
    );
  }
}
