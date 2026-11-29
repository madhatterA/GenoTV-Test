import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

void main() {
  testWidgets('moving to another row glides over ~300 ms, one scroll, no snap', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(960, 540));
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final nodes = [for (var i = 0; i < 4; i++) FocusNode()];
    addTearDown(() {
      for (final n in nodes) {
        n.dispose();
      }
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(tv: true),
        home: AdaptiveBehavior(
          capabilities: const PlatformCapabilities.directionalPad(),
          child: SingleChildScrollView(
            controller: controller,
            child: Column(
              children: [
                for (var i = 0; i < 4; i++)
                  Builder(
                    builder: (context) => Focus(
                      focusNode: nodes[i],
                      onFocusChange: (focused) {
                        if (focused) FocusableCard.revealSection(context);
                      },
                      child: const SizedBox(height: 400),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    nodes[0].requestFocus();
    await tester.pumpAndSettle();
    final start = controller.offset;
    nodes[1].requestFocus();
    await tester.pump(); // focus change
    await tester.pump(); // post-frame callback starts the animation
    final samples = <double>[];
    for (var ms = 0; ms < 340; ms += 20) {
      await tester.pump(const Duration(milliseconds: 20));
      samples.add(controller.offset);
    }
    // Moves monotonically, still moving after 100 ms, finished by ~300 ms.
    for (var i = 1; i < samples.length; i++) {
      expect(samples[i], greaterThanOrEqualTo(samples[i - 1]));
    }
    expect(samples[4], lessThan(samples.last), reason: 'still gliding at 100 ms');
    expect(samples[4], greaterThan(start));
    // Largest single-frame step stays a fraction of the whole move.
    final total = samples.last - start;
    var biggest = samples.first - start;
    for (var i = 1; i < samples.length; i++) {
      biggest = biggest > samples[i] - samples[i - 1]
          ? biggest
          : samples[i] - samples[i - 1];
    }
    expect(biggest, lessThan(total * 0.4));
  });
}
