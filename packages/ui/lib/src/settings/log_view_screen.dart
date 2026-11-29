import '../l10n_gen/app_strings.dart';
import '../l10n/app_text.dart';

import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../components/ambient_background.dart';
import '../components/app_icon_button.dart';
import '../components/app_toast.dart';
import '../navigation/page_back_button.dart';
import '../navigation/page_top_inset.dart';
import '../theme/rivulet_tokens.dart';

/// Settings → Verbose logging → View logs: the newest lines of the log, monospace, selectable, always left
/// to right (log text is English and Latin even in a Persian UI).
class LogViewScreen extends StatelessWidget {
  const LogViewScreen({required this.load, this.deviceInfo, this.onExport, super.key});

  /// Saves every log file plus the device info and returns where it went; the header's export button runs it.
  final Future<String> Function(String deviceInfo)? onExport;

  /// The device info block, read when the page opens and shown after the last line.
  final String Function()? deviceInfo;

  /// The last lines of the log, oldest first.
  final Future<List<String>> Function() load;

  Future<void> _export(BuildContext context) async {
    final strings = AppStrings.of(context);
    final path = await onExport!(deviceInfo?.call() ?? '');
    if (!context.mounted) return;
    // The path stays left-to-right inside Persian text.
    showAppToast(context, PhosphorIconsRegular.export, strings.settings_logsSaved('\u2066$path\u2069'));
  }

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final gutter = RivuletSpacing.gutterOf(context);
    return AmbientBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Stack(
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(
                gutter,
                pageTopInsetOf(context),
                gutter,
                gutter + MediaQuery.paddingOf(context).bottom,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: AppText(
                          AppStrings.of(context).settings_viewLogs,
                          style: tokens.typeStyles.title,
                        ),
                      ),
                      if (onExport != null)
                        AppIconButton(
                          key: const ValueKey<String>('log-view-export'),
                          icon: PhosphorIconsRegular.export,
                          semanticLabel: AppStrings.of(context).settings_exportLogs,
                          onActivate: () => _export(context),
                        ),
                    ],
                  ),
                  const SizedBox(height: RivuletSpacing.s16),
                  Expanded(
                    child: FutureBuilder<List<String>>(
                      future: load(),
                      builder: (context, snapshot) {
                        if (snapshot.connectionState != ConnectionState.done) {
                          return const Center(child: CircularProgressIndicator());
                        }
                        final lines = <String>[
                          ...?snapshot.data,
                          if (deviceInfo != null) ...['', '=== Device info ===', ...deviceInfo!().split('\n')],
                        ];
                        if (snapshot.hasError || (snapshot.data ?? const []).isEmpty && deviceInfo == null) {
                          return AppText(
                            snapshot.hasError
                                ? AppStrings.of(context).settings_failed
                                : AppStrings.of(context).settings_logsEmpty,
                            style: tokens.typeStyles.body,
                          );
                        }
                        return Directionality(
                          textDirection: TextDirection.ltr,
                          child: SelectionArea(
                            child: ListView.builder(
                              key: const ValueKey<String>('log-lines'),
                              itemCount: lines.length,
                              itemBuilder: (_, i) => Text(
                                lines[i],
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 12,
                                  height: 1.35,
                                  color: tokens.colors.textPrimary,
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
            const PageBackButton(),
          ],
        ),
      ),
    );
  }
}
