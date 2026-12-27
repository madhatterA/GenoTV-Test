import 'package:flutter/widgets.dart';

import '../l10n/app_text.dart';
import '../theme/rivulet_tokens.dart';

/// "0.2.1+3" -> "v0.2.1 (3)".
String formatAppVersion(String version) {
  final plus = version.indexOf('+');
  return plus == -1
      ? 'v$version'
      : 'v${version.substring(0, plus)} (${version.substring(plus + 1)})';
}

/// The running app's version, given once by the shell so the side bar and Settings footers read the same value
/// the Diagnostics data uses.
class AppVersionScope extends InheritedWidget {
  const AppVersionScope({required this.version, required super.child, super.key});

  final String? version;

  static String? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppVersionScope>()?.version;

  @override
  bool updateShouldNotify(AppVersionScope old) => version != old.version;
}

/// A subtle footer mark (caption, low opacity), digits left-to-right even in Persian. Draws nothing without a
/// version.
class AppVersionMark extends StatelessWidget {
  const AppVersionMark({this.align = Alignment.center, super.key});

  final AlignmentGeometry align;

  @override
  Widget build(BuildContext context) {
    final version = AppVersionScope.of(context);
    if (version == null) return const SizedBox.shrink();
    final tokens = RivuletTokens.of(context);
    return Align(
      alignment: align,
      child: Opacity(
        opacity: 0.5,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: AppText(
            formatAppVersion(version),
            key: const ValueKey<String>('app-version-mark'),
            opticalCenter: true,
            style: tokens.typeStyles.caption.copyWith(
              color: tokens.colors.textSecondary,
            ),
          ),
        ),
      ),
    );
  }
}
