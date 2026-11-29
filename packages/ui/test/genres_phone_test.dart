import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

void main() {
  testWidgets('genre tiles show on a phone (Android, 411x914)', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await setLogicalSize(tester, const Size(411, 914));
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: GenresPage(
          genresByKind: {
            TitleKind.movie: [
              for (var i = 1; i <= 20; i++) TitleFilterOption(i, 'G$i'),
            ],
            TitleKind.tv: [TitleFilterOption(101, 'T101')],
          },
          onSeeAll: (q, t) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('genre-tile-G1')), findsOneWidget);
    expect(find.byKey(const ValueKey('genre-tile-G4')), findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
  });
}
