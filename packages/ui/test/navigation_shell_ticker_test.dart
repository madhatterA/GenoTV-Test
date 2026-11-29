import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

/// A page that animates forever, like a loading skeleton.
class _Pulsing extends StatefulWidget {
  const _Pulsing();

  @override
  State<_Pulsing> createState() => _PulsingState();
}

class _PulsingState extends State<_Pulsing>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 500),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

void main() {
  testWidgets('a destination switched away from stops ticking', (tester) async {
    await setLogicalSize(tester, const Size(1920, 1080));
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: AppShell(
          sidebarMinWindow: double.infinity,
          activeId: 'b',
          destinations: [
            AppDestination(
              id: 'a',
              label: 'A',
              icon: Icons.home_filled,
              builder: (_) => const SizedBox.expand(),
            ),
            AppDestination(
              id: 'b',
              label: 'B',
              icon: Icons.search_rounded,
              builder: (_) => const _Pulsing(),
            ),
          ],
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(tester.binding.hasScheduledFrame, isTrue);

    await tester.tap(find.byKey(const ValueKey<String>('menu-pill')));
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byKey(const ValueKey<String>('menu-item-a')));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(tester.binding.hasScheduledFrame, isFalse);
  });
}
