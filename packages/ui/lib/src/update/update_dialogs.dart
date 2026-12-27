import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../components/app_button.dart';
import '../components/app_dialog.dart';
import '../l10n/app_text.dart';
import '../theme/rivulet_tokens.dart';

/// Formats a byte count into a human-readable size string (e.g. `42.5 MB`).
String formatUpdateBytes(int bytes) {
  if (bytes <= 0) return '';
  const kb = 1024.0;
  const mb = kb * 1024.0;
  const gb = mb * 1024.0;
  if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(2)} GB';
  if (bytes >= mb) return '${(bytes / mb).toStringAsFixed(1)} MB';
  if (bytes >= kb) return '${(bytes / kb).toStringAsFixed(0)} KB';
  return '$bytes B';
}

/// Formats `0.4.5+22` -> `v0.4.5 (22)` or `v0.4.6` -> `v0.4.6`.
String formatUpdateVersionLabel(String version) {
  final trimmed = version.trim();
  if (trimmed.isEmpty) return trimmed;
  final withoutV = trimmed.startsWith('v') ? trimmed.substring(1) : trimmed;
  final plus = withoutV.indexOf('+');
  if (plus == -1) return 'v$withoutV';
  return 'v${withoutV.substring(0, plus)} (${withoutV.substring(plus + 1)})';
}

/// Focus-trapped modal prompting the user to download an available update.
/// Friendly to touch, desktop keyboard, and 10-foot TV D-pad navigation.
class UpdateAvailableDialog extends StatelessWidget {
  const UpdateAvailableDialog({
    required this.state,
    required this.onUpdate,
    required this.onLater,
    required this.onSkip,
    super.key,
  });

  final UpdateState state;
  final VoidCallback onUpdate;
  final VoidCallback onLater;
  final VoidCallback onSkip;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final colors = tokens.colors;
    final release = state.availableRelease;
    final sizeText = release != null ? formatUpdateBytes(release.assetSizeBytes) : '';
    final newVersion = release != null
        ? (release.buildNumber != null
            ? '${release.version}+${release.buildNumber}'
            : release.tagName)
        : '';
    final notes = release?.releaseNotes.trim() ?? '';

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(
              PhosphorIconsRegular.arrowCircleUp,
              color: colors.accent,
              size: 28,
            ),
            const SizedBox(width: RivuletSpacing.s12),
            Expanded(
              child: AppText(
                'Update Available',
                style: tokens.typeStyles.title,
              ),
            ),
          ],
        ),
        const SizedBox(height: RivuletSpacing.s16),
        if (release != null)
          Directionality(
            textDirection: TextDirection.ltr,
            child: AppText(
              '${formatUpdateVersionLabel(state.currentVersion)}  →  ${formatUpdateVersionLabel(newVersion)}'
              '${sizeText.isNotEmpty ? '  •  $sizeText' : ''}',
              key: const ValueKey<String>('update-version-summary'),
              style: tokens.typeStyles.label.copyWith(color: colors.textSecondary),
            ),
          ),
        if (notes.isNotEmpty) ...[
          const SizedBox(height: RivuletSpacing.s16),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 180),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: colors.surfaceRaised.withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(RivuletRadius.medium),
                border: Border.all(color: colors.hairline),
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(RivuletSpacing.s12),
                child: AppText(
                  notes,
                  key: const ValueKey<String>('update-release-notes'),
                  style: tokens.typeStyles.body.copyWith(
                    color: colors.textSecondary,
                  ),
                ),
              ),
            ),
          ),
        ],
        const SizedBox(height: RivuletSpacing.s24),
        Wrap(
          spacing: RivuletSpacing.s12,
          runSpacing: RivuletSpacing.s12,
          alignment: WrapAlignment.end,
          children: [
            AppButton.secondary(
              key: const ValueKey<String>('update-skip-button'),
              label: 'Skip Version',
              onActivate: onSkip,
            ),
            AppButton.secondary(
              key: const ValueKey<String>('update-later-button'),
              label: 'Later',
              onActivate: onLater,
            ),
            AppButton.primary(
              key: const ValueKey<String>('update-now-button'),
              label: 'Yes, Update',
              autofocus: true,
              icon: PhosphorIconsRegular.downloadSimple,
              onActivate: onUpdate,
            ),
          ],
        ),
      ],
    );
  }
}

/// Shows [UpdateAvailableDialog] inside the shared focus-trapped [showAppDialog].
Future<void> showUpdateAvailableDialog(
  BuildContext context, {
  required UpdateState state,
  required VoidCallback onUpdate,
  required VoidCallback onLater,
  required VoidCallback onSkip,
}) => showAppDialog<void>(
  context: context,
  builder: (dialogContext) => UpdateAvailableDialog(
    state: state,
    onUpdate: () {
      Navigator.of(dialogContext).pop();
      onUpdate();
    },
    onLater: () {
      Navigator.of(dialogContext).pop();
      onLater();
    },
    onSkip: () {
      Navigator.of(dialogContext).pop();
      onSkip();
    },
  ),
);

/// Focus-trapped modal prompting the user to install a verified downloaded update.
class UpdateReadyToInstallDialog extends StatelessWidget {
  const UpdateReadyToInstallDialog({
    required this.state,
    required this.onInstall,
    required this.onLater,
    this.onOpenPermissionSettings,
    super.key,
  });

  final UpdateState state;
  final VoidCallback onInstall;
  final VoidCallback onLater;
  final VoidCallback? onOpenPermissionSettings;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final colors = tokens.colors;
    final needsPermission = state.permissionRequired;
    final release = state.availableRelease;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(
              needsPermission
                  ? PhosphorIconsRegular.shieldWarning
                  : PhosphorIconsRegular.checkCircle,
              color: colors.accent,
              size: 28,
            ),
            const SizedBox(width: RivuletSpacing.s12),
            Expanded(
              child: AppText(
                needsPermission
                    ? 'Install Permission Required'
                    : 'Update Ready to Install',
                style: tokens.typeStyles.title,
              ),
            ),
          ],
        ),
        const SizedBox(height: RivuletSpacing.s16),
        AppText(
          needsPermission
              ? 'Allow GenoTV to install unknown apps in system settings, then return and tap Install & Reopen.'
              : release != null
                  ? '${formatUpdateVersionLabel(release.buildNumber != null ? '${release.version}+${release.buildNumber}' : release.tagName)} has been downloaded and verified. Install now to reopen GenoTV with the latest version.'
                  : 'The update has been downloaded and verified. Install now to reopen GenoTV.',
          style: tokens.typeStyles.body.copyWith(color: colors.textSecondary),
        ),
        if (state.errorMessage != null && !needsPermission) ...[
          const SizedBox(height: RivuletSpacing.s12),
          AppText(
            state.errorMessage!,
            style: tokens.typeStyles.caption.copyWith(color: colors.danger),
          ),
        ],
        const SizedBox(height: RivuletSpacing.s24),
        Wrap(
          spacing: RivuletSpacing.s12,
          runSpacing: RivuletSpacing.s12,
          alignment: WrapAlignment.end,
          children: [
            AppButton.secondary(
              key: const ValueKey<String>('update-install-later-button'),
              label: 'Later',
              onActivate: onLater,
            ),
            if (needsPermission && onOpenPermissionSettings != null)
              AppButton.primary(
                key: const ValueKey<String>('update-permission-button'),
                label: 'Allow Install Permission',
                autofocus: true,
                icon: PhosphorIconsRegular.gear,
                onActivate: onOpenPermissionSettings,
              )
            else
              AppButton.primary(
                key: const ValueKey<String>('update-install-now-button'),
                label: 'Install & Reopen',
                autofocus: true,
                icon: PhosphorIconsRegular.arrowClockwise,
                onActivate: onInstall,
              ),
          ],
        ),
      ],
    );
  }
}

/// Shows [UpdateReadyToInstallDialog] inside the shared focus-trapped [showAppDialog].
Future<void> showUpdateReadyToInstallDialog(
  BuildContext context, {
  required UpdateState state,
  required VoidCallback onInstall,
  required VoidCallback onLater,
  VoidCallback? onOpenPermissionSettings,
}) => showAppDialog<void>(
  context: context,
  builder: (dialogContext) => UpdateReadyToInstallDialog(
    state: state,
    onInstall: () {
      Navigator.of(dialogContext).pop();
      onInstall();
    },
    onLater: () {
      Navigator.of(dialogContext).pop();
      onLater();
    },
    onOpenPermissionSettings: onOpenPermissionSettings == null
        ? null
        : () {
            Navigator.of(dialogContext).pop();
            onOpenPermissionSettings();
          },
  ),
);
