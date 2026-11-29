import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

Widget _app(Widget child) => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  theme: AppTheme.dark(tv: false),
  home: Scaffold(body: child),
);

void main() {
  testWidgets('skeleton pulse schedules no frames while covered', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(const TickerMode(enabled: false, child: StateSkeleton())),
    );
    await tester.pump(const Duration(seconds: 2));
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pumpWidget(
      _app(const TickerMode(enabled: true, child: StateSkeleton())),
    );
    expect(tester.binding.transientCallbackCount, greaterThan(0));
  });

  testWidgets('orb loader schedules no frames while covered', (tester) async {
    await tester.pumpWidget(
      _app(const TickerMode(enabled: false, child: OrbLoader.medium())),
    );
    await tester.pump(const Duration(seconds: 2));
    expect(tester.binding.transientCallbackCount, 0);
  });
}
