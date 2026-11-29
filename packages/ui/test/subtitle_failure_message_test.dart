import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/src/l10n_gen/app_strings_en.dart';
import 'package:ui/src/l10n_gen/app_strings_fa.dart';
import 'package:ui/ui.dart' show subtitleFailureMessage;

final class _F extends AppFailure {
  const _F(String code) : super(code: code, message: 'm');
}

void main() {
  test('every subtitle failure has its own en and fa message', () {
    final en = AppStringsEn(), fa = AppStringsFa();
    final seen = <String>{};
    for (final code in [
      'provider.auth_required',
      'provider.quota_reached',
      'provider.unavailable',
    ]) {
      final e = subtitleFailureMessage(_F(code), en);
      final f = subtitleFailureMessage(_F(code), fa);
      expect(e, isNot(contains('unknown')), reason: code);
      expect(f, isNot(e), reason: code);
      expect(seen.add(e), isTrue, reason: code);
    }
    expect(subtitleFailureMessage(_F('provider.network'), en),
        subtitleFailureMessage(_F('provider.unavailable'), en));
  });
}
