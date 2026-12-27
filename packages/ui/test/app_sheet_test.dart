import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

void main() {
  testWidgets(
    'showAppSheet ignores scrim dismissal taps while push entrance animation is in flight',
    (tester) async {
      await setLogicalSize(tester, const Size(390, 844));
      var playTaps = 0;

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          builder: (_, child) => AdaptiveBehavior(
            capabilities: const PlatformCapabilities.touch(),
            child: child!,
          ),
          home: Scaffold(
            body: Align(
              alignment: const Alignment(0, -0.6),
              child: SizedBox(
                width: 160,
                height: 48,
                child: TextButton(
                  key: const ValueKey<String>('play-btn'),
                  onPressed: () {
                    playTaps++;
                    showAppSheet<void>(
                      tester.element(find.byKey(const ValueKey<String>('play-btn'))),
                      (_) => const SizedBox(
                        key: ValueKey<String>('sheet-body'),
                        height: 220,
                        child: Center(child: Text('Sources')),
                      ),
                    );
                  },
                  child: const Text('Play'),
                ),
              ),
            ),
          ),
        ),
      );

      final playCenter = tester.getCenter(find.byKey(const ValueKey<String>('play-btn')));
      // Tap 1 opens the sheet.
      await tester.tapAt(playCenter);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50)); // forward, value < 0.85

      expect(playTaps, 1);
      expect(find.byKey(const ValueKey<String>('sheet-body')), findsOneWidget);

      // Tap 2 at the same upper-half coordinate hits the scrim during entrance:
      // must NOT dismiss the sheet and must NOT re-trigger Play underneath.
      await tester.tapAt(playCenter);
      await tester.pump();
      await tester.pumpAndSettle();

      expect(playTaps, 1);
      expect(find.byKey(const ValueKey<String>('sheet-body')), findsOneWidget);

      // Once settled, tapping the exposed scrim above the 85%-tall sheet
      // dismisses it normally.
      await tester.tapAt(const Offset(195, 40));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('sheet-body')), findsNothing);

      // Reopen and tap late in entrance (past 85% of 260 ms, still forward):
      // must NOT dismiss the sheet after a slow first frame.
      await tester.tapAt(playCenter);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 230));
      await tester.tapAt(playCenter);
      await tester.pump();
      await tester.pumpAndSettle();
      expect(playTaps, 2);
      expect(find.byKey(const ValueKey<String>('sheet-body')), findsOneWidget);
    },
  );
}
