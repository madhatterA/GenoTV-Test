import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../components/app_icon_button.dart';
import '../../components/tinted_surface.dart';
import '../../l10n/app_text.dart';
import '../../l10n_gen/app_strings.dart';
import '../../platform/adaptive_behavior.dart';
import '../../theme/rivulet_tokens.dart';

class OverlayShell extends StatelessWidget {
  const OverlayShell({
    required this.title,
    required this.child,
    required this.onClose,
    super.key,
  });

  final String title;
  final Widget child;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    return Align(
      alignment: Alignment.centerRight,
      child: SizedBox(
        width: AdaptiveBehavior.isNarrowWidth(context) ? double.infinity : 420,
        child: TintedSurface.overMedia(
          key: const ValueKey<String>('overlay-shell'),
          radius: RivuletRadius.large,
          child: SafeArea(
            child: FocusScope(
              autofocus: true,
              child: Column(
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      RivuletSpacing.s16,
                      RivuletSpacing.s12,
                      RivuletSpacing.s8,
                      RivuletSpacing.s8,
                    ),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: AppText(
                            title,
                            style: tokens.typeStyles.headline,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: RivuletSpacing.s8),
                        AppIconButton(
                          key: const ValueKey<String>('close-player-overlay'),
                          icon: PhosphorIconsRegular.x,
                          semanticLabel: AppStrings.of(context).common_close,
                          overMedia: true,
                          onActivate: onClose,
                        ),
                      ],
                    ),
                  ),
                  Expanded(child: child),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
