import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

void main() {
  Future<double> scrimOpacity(WidgetTester tester, bool opaque) async {
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: UiAccessibility(
          reduceTransparency: opaque,
          child: Theme(
            data: ThemeData(extensions: [RivuletTokens.dark(tv: false)]),
            child: const PlayerPauseScrim(presentation: PausePresentation.dimmed),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return tester.widget<AnimatedOpacity>(find.byType(AnimatedOpacity)).opacity;
  }

  testWidgets('pause scrim dims the video unless overlays must be opaque', (tester) async {
    expect(await scrimOpacity(tester, false), 0.6);
    expect(await scrimOpacity(tester, true), 0.0);
  });
}
