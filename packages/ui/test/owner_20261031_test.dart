import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/fixture_artwork.dart';
import 'support/surface_size.dart';

// Owner bugs 2026-10-31: long overview "More" (LTR + RTL, non-TV) and the
// back button on the right in Farsi.

final MediaItem _item = MediaItem(
  id: 'it',
  title: 'Runner',
  kind: MediaKind.movie,
  artwork: Uri.parse('https://example.invalid/it/0.jpg?ar=port'),
);

Future<void> _pump(WidgetTester tester, Locale locale, String summary) async {
  final resolver = await loadFixtureArtworkResolver(tester);
  await setLogicalSize(tester, const Size(1920, 1080));
  await tester.pumpWidget(
    ArtworkResolverScope(
      resolver: resolver,
      child: MaterialApp(
        locale: locale,
        supportedLocales: const [Locale('en'), Locale('fa')],
        localizationsDelegates: AppStrings.localizationsDelegates,
        builder: (_, child) => keepLayoutLtr(child!),
        theme: AppTheme.dark(tv: false),
        home: AdaptiveBehavior(
          capabilities: const PlatformCapabilities(),
          child: Scaffold(
            body: MovieDetailScreen(
              presentation: MovieDetailPresentation(
                item: _item,
                summary: summary,
              ),
              onPlay: () {},
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  final en = List<String>.filled(40, 'A long sentence of summary.').join(' ');
  final fa = List<String>.filled(40, 'این یک جمله طولانی برای خلاصه داستان است.')
      .join(' ');

  testWidgets('desktop English long overview shows More and opens full text', (
    tester,
  ) async {
    await _pump(tester, const Locale('en'), en);
    final more = find.byKey(const ValueKey<String>('detail-summary-more'));
    expect(more, findsOneWidget);
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(find.text(en), findsNWidgets(2));
  });

  testWidgets('desktop Farsi long overview shows "بیشتر" and opens full text', (
    tester,
  ) async {
    await _pump(tester, const Locale('fa'), fa);
    final more = find.byKey(const ValueKey<String>('detail-summary-more'));
    expect(more, findsOneWidget);
    expect(find.text('بیشتر'), findsOneWidget);
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(find.text(fa), findsNWidgets(2));
  });

  testWidgets('a short overview has no More (desktop)', (tester) async {
    await _pump(tester, const Locale('fa'), 'کوتاه.');
    expect(
      find.byKey(const ValueKey<String>('detail-summary-more')),
      findsNothing,
    );
  });

  testWidgets('back button is on the left in English, right in Farsi', (
    tester,
  ) async {
    await _pump(tester, const Locale('en'), 'x');
    final enRect = tester.getRect(find.byKey(const ValueKey('top-back')));
    expect(enRect.center.dx, lessThan(960));
    await _pump(tester, const Locale('fa'), 'x');
    final faRect = tester.getRect(find.byKey(const ValueKey('top-back')));
    expect(faRect.center.dx, greaterThan(960));
    expect(1920 - faRect.right, closeTo(enRect.left, 0.5));
  });
}
