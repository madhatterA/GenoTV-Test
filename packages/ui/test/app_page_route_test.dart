import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

void main() {
  testWidgets(
    'AppPageRoute ignores taps on incoming page while push entrance is in flight and accepts them once settled',
    (tester) async {
      await setLogicalSize(tester, const Size(400, 800));
      var openerTaps = 0;
      var detailTaps = 0;
      late NavigatorState nav;

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          builder: (_, child) => AdaptiveBehavior(
            capabilities: const PlatformCapabilities.touch(),
            child: child!,
          ),
          home: Builder(
            builder: (context) {
              nav = Navigator.of(context);
              return Center(
                child: SizedBox(
                  width: 200,
                  height: 80,
                  child: TextButton(
                    key: const ValueKey<String>('opener'),
                    onPressed: () {
                      openerTaps++;
                      nav.push<void>(
                        AppPageRoute<void>(
                          builder: (_) => Center(
                            child: SizedBox(
                              width: 200,
                              height: 80,
                              child: TextButton(
                                key: const ValueKey<String>('detail-action'),
                                onPressed: () => detailTaps++,
                                child: const Text('Detail action'),
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                    child: const Text('Open'),
                  ),
                ),
              );
            },
          ),
        ),
      );

      final center = tester.getCenter(find.byKey(const ValueKey<String>('opener')));
      await tester.tapAt(center);
      await tester.pump(); // push route
      await tester.pump(const Duration(milliseconds: 50)); // forward, value < 0.85

      expect(openerTaps, 1);
      expect(find.byKey(const ValueKey<String>('detail-action')), findsOneWidget);

      // Second tap at the same coordinate during forward animation (< 0.85)
      // must neither pass through to the opener nor trigger the incoming page.
      await tester.tapAt(center);
      await tester.pump();
      expect(openerTaps, 1);
      expect(detailTaps, 0);

      // Once settled, tapping the incoming page works normally.
      await tester.pumpAndSettle();
      await tester.tapAt(center);
      await tester.pump();
      expect(detailTaps, 1);

      // Reverse transition remains responsive: AppPageRoute's own IgnorePointer
      // inside FadeTransition is not ignoring during pop.
      nav.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final routeGuard = tester.widget<IgnorePointer>(
        find
            .descendant(
              of: find
                  .ancestor(
                    of: find.byKey(const ValueKey<String>('detail-action')),
                    matching: find.byType(FadeTransition),
                  )
                  .first,
              matching: find.byType(IgnorePointer),
            )
            .first,
      );
      expect(routeGuard.ignoring, isFalse);
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'AppPageRoute guards iOS phone Cupertino push entrance until settled',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        await setLogicalSize(tester, const Size(390, 844));
        var detailTaps = 0;

        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: const [AppStrings.delegate],
            builder: (_, child) => AdaptiveBehavior(
              capabilities: const PlatformCapabilities.touch(),
              child: child!,
            ),
            home: Builder(
              builder: (context) => Center(
                child: SizedBox(
                  width: 200,
                  height: 80,
                  child: TextButton(
                    key: const ValueKey<String>('ios-opener'),
                    onPressed: () {
                      Navigator.of(context).push<void>(
                        AppPageRoute<void>(
                          builder: (_) => Center(
                            child: SizedBox(
                              width: 200,
                              height: 80,
                              child: TextButton(
                                key: const ValueKey<String>('ios-detail-action'),
                                onPressed: () => detailTaps++,
                                child: const Text('Detail'),
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );

        final center = tester.getCenter(find.byKey(const ValueKey<String>('ios-opener')));
        await tester.tapAt(center);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        await tester.tapAt(center);
        await tester.pump();
        expect(detailTaps, 0);

        await tester.pumpAndSettle();
        await tester.tapAt(center);
        await tester.pump();
        expect(detailTaps, 1);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
}
