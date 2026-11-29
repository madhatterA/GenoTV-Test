import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:ui/ui.dart';

import 'support/state_screen_registry.dart' show browseGridItems;
import 'support/surface_size.dart';

Widget _tvApp(Widget home, {required bool scaled}) => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  theme: AppTheme.dark(tv: true),
  home: AdaptiveBehavior(
    capabilities: const PlatformCapabilities.directionalPad(),
    child: scaled ? TvScale(child: home) : home,
  ),
);

void main() {
  // Apple TV reports 1920x1080 plus a safe area; Android TV 960x540 without.
  for (final (w, h, scaled, safe) in [
    (1920.0, 1080.0, true, 60.0),
    (960.0, 540.0, false, 0.0),
  ]) {
    testWidgets('Movies: title and menu pill stay above the filter chips '
        '(${w.toInt()} wide, safe area $safe)', (tester) async {
      await setLogicalSize(tester, Size(w, h));
      tester.view.padding = FakeViewPadding(top: safe, bottom: safe);
      addTearDown(tester.view.resetPadding);
      final shell = AppShell(
        activeId: 'movies',
        destinations: [
          AppDestination(
            id: 'home',
            label: 'Home',
            icon: PhosphorIconsRegular.house,
            activeIcon: PhosphorIconsFill.house,
            builder: (_) => const SizedBox(),
          ),
          AppDestination(
            id: 'movies',
            label: 'Movies',
            icon: PhosphorIconsRegular.filmSlate,
            activeIcon: PhosphorIconsFill.filmSlate,
            builder: (_) => PagedTitleGrid(
              source: (_, _) async => TitlePage(items: browseGridItems()),
              initialQuery: TitleQuery(kind: TitleKind.movie),
              title: 'Movies',
              genres: const [TitleFilterOption(28, 'Action')],
              onItemTap: (_) {},
            ),
          ),
        ],
      );
      await tester.pumpWidget(_tvApp(shell, scaled: scaled));
      await tester.pumpAndSettle(const Duration(milliseconds: 300));
      final chips = tester.getRect(find.byType(FilterBar));
      final title = tester.getRect(
        find.descendant(
          of: find.byType(PageHeader),
          matching: find.text('Movies'),
        ),
      );
      final pill = AppShellScope.pillRectOf(
        tester.element(find.byType(PageHeader)),
      );
      expect(title.bottom, lessThanOrEqualTo(chips.top));
      expect(pill.bottom, lessThanOrEqualTo(chips.top));
    });
  }

  testWidgets('Genres: TV tiles are at most 200 design px wide', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(1920, 1080));
    await tester.pumpWidget(
      _tvApp(
        GenresPage(
          genresByKind: {
            TitleKind.movie: [
              for (var i = 1; i <= 12; i++) TitleFilterOption(i, 'Genre $i'),
            ],
            TitleKind.tv: const [],
          },
          onSeeAll: (_, _) {},
        ),
        scaled: true,
      ),
    );
    await tester.pumpAndSettle();
    final tile = tester.getSize(
      find.byKey(const ValueKey('genre-tile-Genre 1')),
    );
    // Laid out on the 960 canvas (shown 2x): it was 280+ wide, 3 per row.
    expect(tile.width, lessThanOrEqualTo(220));
    expect(tile.width, greaterThan(150));
  });
}
