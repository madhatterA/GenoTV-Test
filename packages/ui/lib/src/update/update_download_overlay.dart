import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../components/glass_surface.dart';
import '../l10n/app_text.dart';
import '../platform/adaptive_behavior.dart';
import '../platform/form_factor.dart';
import '../theme/rivulet_tokens.dart';

/// Compact non-blocking bottom-right overlay tab showing live update download
/// progress, verification, or ready-to-install status.
///
/// Wrapped in [ExcludeFocus] so it never steals D-pad or keyboard focus while
/// browsing on Android TV or desktop.
class UpdateDownloadOverlay extends StatelessWidget {
  const UpdateDownloadOverlay({
    required this.controller,
    this.onTapReady,
    this.onTapFailed,
    super.key,
  });

  final AppUpdateController controller;
  final VoidCallback? onTapReady;
  final VoidCallback? onTapFailed;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<UpdateState>(
      key: ObjectKey(controller),
      initialData: controller.state,
      stream: controller.stateStream,
      builder: (context, snapshot) {
        final state = snapshot.data ?? controller.state;
        if (!state.isSupported) return const SizedBox.shrink();
        final visible =
            state.status == UpdateStatus.downloading ||
            state.status == UpdateStatus.verifying ||
            state.status == UpdateStatus.readyToInstall ||
            state.status == UpdateStatus.installing ||
            (state.status == UpdateStatus.failed && state.hasUpdate);
        if (!visible) return const SizedBox.shrink();

        final tokens = RivuletTokens.of(context);
        final colors = tokens.colors;
        final isTv = AdaptiveBehavior.formFactorOf(context) == FormFactor.tv;
        final overscanMargin = isTv ? 28.0 : RivuletSpacing.s16;

        final int? percent = state.progress != null
            ? (state.progress!.clamp(0.0, 1.0) * 100).round()
            : null;

        final (IconData icon, String title, String trailing, Color accent) =
            switch (state.status) {
              UpdateStatus.downloading => (
                PhosphorIconsRegular.downloadSimple,
                'Updating…',
                percent != null ? '$percent%' : '',
                colors.accent,
              ),
              UpdateStatus.verifying => (
                PhosphorIconsRegular.shieldCheck,
                'Verifying…',
                '',
                colors.accent,
              ),
              UpdateStatus.readyToInstall => (
                PhosphorIconsRegular.checkCircle,
                'Update Ready',
                'Install',
                colors.accent,
              ),
              UpdateStatus.installing => (
                PhosphorIconsRegular.arrowClockwise,
                'Installing…',
                '',
                colors.accent,
              ),
              _ => (
                PhosphorIconsRegular.warningCircle,
                'Update Failed',
                'Retry',
                colors.danger,
              ),
            };

        final VoidCallback? onTap = switch (state.status) {
          UpdateStatus.readyToInstall => onTapReady,
          UpdateStatus.failed => onTapFailed,
          _ => null,
        };

        final card = ExcludeFocus(
          excluding: true,
          child: Semantics(
            liveRegion: true,
            label: trailing.isNotEmpty ? '$title $trailing' : title,
            button: onTap != null,
            child: GestureDetector(
              key: const ValueKey<String>('update-overlay-pill'),
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 168, maxWidth: 236),
                child: GlassSurface(
                  radius: RivuletRadius.medium,
                  padding: const EdgeInsets.symmetric(
                    horizontal: RivuletSpacing.s12,
                    vertical: RivuletSpacing.s12,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(icon, size: 18, color: accent),
                          const SizedBox(width: RivuletSpacing.s8),
                          Expanded(
                            child: AppText(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: tokens.typeStyles.label.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (trailing.isNotEmpty) ...[
                            const SizedBox(width: RivuletSpacing.s8),
                            Directionality(
                              textDirection: TextDirection.ltr,
                              child: AppText(
                                trailing,
                                key: const ValueKey<String>(
                                  'update-overlay-trailing',
                                ),
                                style: tokens.typeStyles.caption.copyWith(
                                  color: accent,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      if (state.status == UpdateStatus.downloading ||
                          state.status == UpdateStatus.verifying ||
                          state.status == UpdateStatus.installing) ...[
                        const SizedBox(height: RivuletSpacing.s8),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(
                            RivuletRadius.full,
                          ),
                          child: SizedBox(
                            height: 4,
                            child: LinearProgressIndicator(
                              key: const ValueKey<String>(
                                'update-overlay-progress',
                              ),
                              value: state.status == UpdateStatus.downloading
                                  ? state.progress?.clamp(0.0, 1.0)
                                  : null,
                              backgroundColor: colors.tintFillHover,
                              valueColor: AlwaysStoppedAnimation<Color>(accent),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        );

        return Align(
          alignment: Alignment.bottomRight,
          child: SafeArea(
            child: Padding(
              padding: EdgeInsets.only(
                right: overscanMargin,
                bottom: overscanMargin,
              ),
              child: card,
            ),
          ),
        );
      },
    );
  }
}
