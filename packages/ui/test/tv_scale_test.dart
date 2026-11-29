import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

void main() {
  test('only screens wider than 1280 are scaled to a 960 canvas', () {
    expect(TvScale.factorFor(960), 1);
    expect(TvScale.factorFor(1280), 1);
    expect(TvScale.factorFor(1920), 2);
  });

  testWidgets('1920 wide: child sees 960x540 and double density', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late MediaQueryData seen;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: MediaQueryData.fromView(tester.view),
          child: TvScale(
            child: Builder(
              builder: (c) {
                seen = MediaQuery.of(c);
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      ),
    );
    expect(seen.size, const Size(960, 540));
    expect(seen.devicePixelRatio, 2);
  });

  testWidgets('review builds expose each proposed TV canvas width', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(960, 540);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final width in [960.0, 1120.0, 1280.0]) {
      late MediaQueryData seen;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: MediaQueryData.fromView(tester.view),
            child: TvScale(
              reviewWidth: width,
              child: Builder(
                builder: (context) {
                  seen = MediaQuery.of(context);
                  return const SizedBox.expand();
                },
              ),
            ),
          ),
        ),
      );
      expect(seen.size.width, closeTo(width, 0.01));
      expect(seen.size.aspectRatio, closeTo(16 / 9, 0.0001));
    }
  });

  testWidgets('960 wide is untouched', (tester) async {
    tester.view.physicalSize = const Size(960, 540);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late MediaQueryData seen;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: MediaQueryData.fromView(tester.view),
          child: TvScale(
            child: Builder(
              builder: (c) {
                seen = MediaQuery.of(c);
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      ),
    );
    expect(seen.size, const Size(960, 540));
    expect(seen.devicePixelRatio, 1);
  });
}
