import 'dart:math' as math;

import 'package:contracts/fakes.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';


// Part 07 phase 01 proof: readable text colours and sizes, centred loading label.

double _lum(Color c) {
  double ch(double v) =>
      v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
  return 0.2126 * ch(c.r) + 0.7152 * ch(c.g) + 0.0722 * ch(c.b);
}

double _contrast(Color fg, Color bg) {
  final over = Color.alphaBlend(fg, bg);
  final a = _lum(over) + 0.05;
  final b = _lum(bg) + 0.05;
  return a > b ? a / b : b / a;
}

void main() {
  test('every text colour has contrast >= 4.5 on bgBase', () {
    final c = RivuletColors.dark();
    for (final fg in <Color>[c.textPrimary, c.textSecondary, c.textTertiary]) {
      expect(_contrast(fg, c.bgBase), greaterThanOrEqualTo(4.5));
    }
  });

  test('type sizes: P11 3-tier desktop/TV body 16, label 15, caption 14', () {
    final phone = RivuletTokens.dark(tv: false).typeStyles;
    final tv = RivuletTokens.dark(tv: true).typeStyles;
    expect(phone.caption.fontSize, greaterThanOrEqualTo(14));
    expect(phone.body.fontSize, greaterThanOrEqualTo(14));
    expect(tv.body.fontSize, 16);
    expect(tv.label.fontSize, 15);
    expect(tv.caption.fontSize, 14);
    expect(tv.display.fontSize, 34);
    expect(tv.caption.color, const Color(0xBFFFFFFF));
  });

  testWidgets('loading label is centred and inside the safe area', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = FakePlaybackController();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(390, 844),
            padding: EdgeInsets.only(top: 47, bottom: 34),
          ),
          child: PlayerScreen(
            controller: controller,
            videoSurface: FakeVideoSurface(),
            setSystemUiMode: (_) async {},
          ),
        ),
      ),
    );
    final rect = tester.getRect(
      find.byKey(const ValueKey<String>('player-loading-label')),
    );
    expect(rect.center.dx, closeTo(195, 1));
    expect(rect.top, greaterThanOrEqualTo(47));
    expect(rect.bottom, lessThanOrEqualTo(844 - 34));
    await controller.dispose();
  });
}
