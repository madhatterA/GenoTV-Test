import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/src/settings/settings_controls.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

Widget _wrap({
  required Widget child,
  required bool tv,
  bool phone = false,
}) => MaterialApp(
  localizationsDelegates: AppStrings.localizationsDelegates,
  supportedLocales: AppStrings.supportedLocales,
  theme: AppTheme.dark(tv: tv),
  home: AdaptiveBehavior(
    capabilities: tv
        ? const PlatformCapabilities.directionalPad()
        : phone
        ? const PlatformCapabilities.touch()
        : const PlatformCapabilities(),
    child: Scaffold(
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: AppRowGroup(children: [child]),
        ),
      ),
    ),
  ),
);

void main() {
  for (final (name, size, tv, phone) in <(String, Size, bool, bool)>[
    ('TV 1280x720', const Size(1280, 720), true, false),
    ('Desktop 1440x900', const Size(1440, 900), false, false),
    ('Phone 360x800', const Size(360, 800), false, true),
  ]) {
    testWidgets(
      'P14 $name: playback.speed and downloads.bandwidthLimit stay strictly inside row Rect',
      (tester) async {
        await setLogicalSize(tester, size);
        final settings = AppSettings(MemorySettingsStore());
        await settings.values.write(settingById('playback.speed'), 1.0);
        await settings.values.write(settingById('downloads.bandwidthLimit'), 0.0);

        await tester.pumpWidget(
          _wrap(
            tv: tv,
            phone: phone,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SettingRow(
                  key: const ValueKey('setting-playback.speed'),
                  def: settingById('playback.speed'),
                  values: settings.values,
                  onChanged: () {},
                  onOpenPage: () {},
                ),
                SettingRow(
                  key: const ValueKey('setting-downloads.bandwidthLimit'),
                  def: settingById('downloads.bandwidthLimit'),
                  values: settings.values,
                  onChanged: () {},
                  onOpenPage: () {},
                ),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        for (final (id, title) in const [
          ('playback.speed', 'Playback speed'),
          ('downloads.bandwidthLimit', 'Bandwidth limit'),
        ]) {
          final rowRect = tester.getRect(find.byKey(ValueKey('setting-$id')));
          final minusFinder = find.byKey(ValueKey('$title-Decrease'));
          final plusFinder = find.byKey(ValueKey('$title-Increase'));
          expect(minusFinder, findsOneWidget);
          expect(plusFinder, findsOneWidget);
          expect(find.byKey(ValueKey('stepper-$id-decrease')), findsOneWidget);
          expect(find.byKey(ValueKey('stepper-$id-increase')), findsOneWidget);

          final minusRect = tester.getRect(minusFinder);
          final plusRect = tester.getRect(plusFinder);
          expect(rowRect.contains(minusRect.center), isTrue, reason: '$id - center');
          expect(rowRect.contains(plusRect.center), isTrue, reason: '$id + center');
          expect(minusRect.left, greaterThanOrEqualTo(rowRect.left));
          expect(plusRect.right, lessThanOrEqualTo(rowRect.right));
          expect(minusRect.top, greaterThanOrEqualTo(rowRect.top));
          expect(plusRect.bottom, lessThanOrEqualTo(rowRect.bottom));
        }
      },
    );
  }

  testWidgets(
    'P14 TV D-pad Left/Right moves between - and + and preserves focus at min/max bounds',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 720));
      var speed = 0.5;
      await tester.pumpWidget(
        _wrap(
          tv: true,
          child: StatefulBuilder(
            builder: (_, setState) => SettingStepperRow(
              key: const ValueKey('setting-playback.speed'),
              settingId: 'playback.speed',
              title: 'Playback speed',
              value: speed,
              min: 0.25,
              max: 0.75,
              step: 0.25,
              unit: '×',
              onChanged: (v) => setState(() => speed = v),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      FocusNode nodeFor(String label) => Focus.of(
        tester.element(
          find.descendant(
            of: find.byKey(ValueKey('Playback speed-$label')),
            matching: find.byType(Icon),
          ),
        ),
      );

      // Focus "-" -> Right moves to "+" without changing value.
      nodeFor('Decrease').requestFocus();
      await tester.pump();
      expect(nodeFor('Decrease').hasPrimaryFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(speed, 0.5);
      expect(nodeFor('Increase').hasPrimaryFocus, isTrue);

      // Select on "+" reaches max (0.75) and transfers focus cleanly to "-".
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(speed, 0.75);
      expect(nodeFor('Decrease').hasPrimaryFocus, isTrue);

      // Select twice on "-" reaches min (0.25) and transfers focus cleanly to "+".
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(speed, 0.5);
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(speed, 0.25);
      expect(nodeFor('Increase').hasPrimaryFocus, isTrue);

      // Tap "+" also updates cleanly.
      await tester.tap(find.byKey(const ValueKey('Playback speed-Increase')));
      await tester.pumpAndSettle();
      expect(speed, 0.5);
    },
  );
}
