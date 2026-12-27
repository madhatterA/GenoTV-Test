import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

CapabilityReport _report() => CapabilityReport(
  hardwareDecode: true,
  decoders: const <String>['h264'],
  hdrOutput: false,
  hdrFormats: const <String>[],
  displayModeSwitching: false,
  audioPassthrough: false,
  passthroughFormats: const <String>[],
  diagnostics: const <String, String>{
    'fallbackReason': 'software decode selected',
  },
);

void main() {
  testWidgets('settings write exact skip duration immediately', (tester) async {
    final appSettings = AppSettings(MemorySettingsStore());
    await setLogicalSize(tester, const Size(1280, 800));
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppStrings.localizationsDelegates,
        supportedLocales: AppStrings.supportedLocales,
        theme: AppTheme.dark(tv: false),
        home: SettingsScreen(
          settings: appSettings,
          capabilities: _report(),
          available: const <SettingCapability>{},
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey<String>('section-playback')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('skip-forward-setting')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('60 seconds').last);
    await tester.pumpAndSettle();
    expect(appSettings.skipForward, const Duration(seconds: 60));
  });

  testWidgets('diagnostics renders fallback and copies every key/value', (
    tester,
  ) async {
    String? copied;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppStrings.localizationsDelegates,
        supportedLocales: AppStrings.supportedLocales,
        theme: AppTheme.dark(tv: false),
        home: DiagnosticsScreen(
          report: _report(),
          copyText: (text) async => copied = text,
        ),
      ),
    );
    expect(find.text('software decode selected'), findsOneWidget);
    final copy = tester.widget<AppButton>(
      find.byKey(const ValueKey<String>('copy-diagnostics')),
    );
    copy.onActivate!();
    await tester.pump();
    expect(copied, contains('fallbackReason: software decode selected'));
    expect(copied, contains('hardwareDecode: true'));
  });

  testWidgets(
    'S14: ParentalControlsSection defaults hideAdult/hideSoftcore=true, hashes PIN with SHA-256 salt, gates unlock behind PIN with ExcludeFocus backdrop',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 900));
      final values = SettingsValues(MemorySettingsStore());

      expect(values.read<bool>(safetyHideAdultSetting), isTrue);
      expect(values.read<bool>(safetyHideSoftcoreSetting), isTrue);
      expect(values.read<String>(safetyPinHashSetting), isEmpty);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppStrings.localizationsDelegates,
          supportedLocales: AppStrings.supportedLocales,
          theme: AppTheme.dark(tv: false),
          home: Scaffold(
            body: SingleChildScrollView(
              child: ParentalControlsSection(values: values),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      Future<void> enterDigits(String digits) async {
        for (var i = 0; i < digits.length; i++) {
          await tester.tap(find.byKey(ValueKey<String>('pin-key-${digits[i]}')));
          await tester.pump();
        }
        await tester.pumpAndSettle();
      }

      // 1) Set a 4-digit PIN ("1234") + confirm ("1234").
      await tester.tap(find.byKey(const ValueKey<String>('parental-pin-action')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('pin-modal-backdrop')),
        findsOneWidget,
      );
      final backdrop = tester.widget<ExcludeFocus>(
        find.byKey(const ValueKey<String>('pin-modal-backdrop')),
      );
      expect(backdrop.excluding, isTrue);

      await enterDigits('1234');
      await enterDigits('1234');

      final storedHash = values.read<String>(safetyPinHashSetting);
      expect(isSaltedPinHash(storedHash), isTrue);
      expect(storedHash, isNot(contains('1234')));
      expect(verifyParentalPin('1234', storedHash), isTrue);
      expect(verifyParentalPin('9999', storedHash), isFalse);

      // 2) Toggling hideAdult off triggers PIN gate; wrong PIN is blocked.
      await tester.tap(
        find.byKey(const ValueKey<String>('setting-safety.hideAdult')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('pin-modal-dialog')), findsOneWidget);

      await enterDigits('9999');
      expect(find.byKey(const ValueKey<String>('pin-error')), findsOneWidget);
      expect(values.read<bool>(safetyHideAdultSetting), isTrue);

      // 3) Entering the valid PIN unlocks and disables hideAdult.
      await enterDigits('1234');
      expect(find.byKey(const ValueKey<String>('pin-modal-dialog')), findsNothing);
      expect(values.read<bool>(safetyHideAdultSetting), isFalse);
    },
  );
}
