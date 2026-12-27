import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

const _eightGenres = <TitleFilterOption<int>>[
  TitleFilterOption(28, 'Action'),
  TitleFilterOption(12, 'Adventure'),
  TitleFilterOption(35, 'Comedy'),
  TitleFilterOption(80, 'Crime'),
  TitleFilterOption(18, 'Drama'),
  TitleFilterOption(27, 'Horror'),
  TitleFilterOption(878, 'Science Fiction'),
  TitleFilterOption(53, 'Thriller'),
];

const _countries = <TitleFilterOption<String>>[
  TitleFilterOption('IR', 'Iran'),
  TitleFilterOption('US', 'United States'),
  TitleFilterOption('GB', 'United Kingdom'),
];

Widget _app(Widget child, {Locale locale = const Locale('en')}) => MaterialApp(
  locale: locale,
  localizationsDelegates: AppStrings.localizationsDelegates,
  supportedLocales: AppStrings.supportedLocales,
  theme: AppTheme.dark(tv: false),
  home: Scaffold(body: child),
);

void main() {
  testWidgets(
    'top bar shows Filters trigger, at most 5 genres, and Sort — no Year, Country, or content chips',
    (tester) async {
      await setLogicalSize(tester, const Size(1400, 900));
      await tester.pumpWidget(
        _app(
          FilterBar(
            query: TitleQuery(
              kind: TitleKind.movie,
              enableContentFilters: true,
              contentClass: 'short_film',
              isReleased: false,
            ),
            genres: _eightGenres,
            countries: _countries,
            showContentFilters: true,
            onChanged: (_) {},
          ),
        ),
      );
      await tester.pump();

      // Filters trigger shows active badge count (contentClass + isReleased = 2).
      expect(find.byKey(const ValueKey('filter-panel-trigger')), findsOneWidget);
      expect(find.text('Filters (2)'), findsOneWidget);

      // No Years, Countries, or Content chips in the top bar.
      expect(find.text('Any year'), findsNothing);
      expect(find.text('All countries'), findsNothing);
      expect(find.text('Shorts'), findsNothing);
      expect(find.text('Upcoming'), findsNothing);
      expect(find.text('Reality / Talk / Docs'), findsNothing);

      // Exactly top 5 genres shown; remaining 3 genres omitted from the bar.
      for (final g in _eightGenres.take(5)) {
        expect(find.text(g.label), findsOneWidget);
      }
      for (final g in _eightGenres.skip(5)) {
        expect(find.text(g.label), findsNothing);
      }

      // Clear + Sort remain on the bar.
      expect(find.text('Clear'), findsOneWidget);
      expect(find.text('Sort: Popularity'), findsOneWidget);
    },
  );

  testWidgets(
    'all detailed filters (year, country, extra genre, content) work inside FilterPanel and update trigger badge',
    (tester) async {
      await setLogicalSize(tester, const Size(1400, 900));
      var query = TitleQuery(
        kind: TitleKind.movie,
        enableContentFilters: true,
      );
      await tester.pumpWidget(
        _app(
          StatefulBuilder(
            builder: (context, setState) => FilterBar(
              query: query,
              genres: _eightGenres,
              countries: _countries,
              showContentFilters: true,
              onChanged: (next) => setState(() => query = next),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('filter-panel-trigger')));
      await tester.pumpAndSettle();

      // All 8 genres (including ones outside top 5) are in FilterPanel.
      for (final g in _eightGenres) {
        expect(
          find.byKey(ValueKey('filter-panel-genre-${g.value}')),
          findsOneWidget,
        );
      }
      // Country, Decade/Custom Year, IMDb, Sort, and Content sections are all present.
      expect(
        find.byKey(const ValueKey('filter-panel-custom-year')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('filter-panel-country-IR')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('filter-panel-shorts')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('filter-panel-upcoming')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('filter-panel-reality')),
        findsOneWidget,
      );

      // Select extra genre (Horror = 27), decade, country, and content filter.
      await tester.ensureVisible(
        find.byKey(const ValueKey('filter-panel-genre-27')),
      );
      await tester.tap(find.byKey(const ValueKey('filter-panel-genre-27')));
      await tester.ensureVisible(
        find.byKey(const ValueKey('filter-panel-decade-2010s')),
      );
      await tester.tap(find.byKey(const ValueKey('filter-panel-decade-2010s')));
      await tester.ensureVisible(
        find.byKey(const ValueKey('filter-panel-country-IR')),
      );
      await tester.tap(find.byKey(const ValueKey('filter-panel-country-IR')));
      await tester.ensureVisible(
        find.byKey(const ValueKey('filter-panel-shorts')),
      );
      await tester.tap(find.byKey(const ValueKey('filter-panel-shorts')));
      await tester.ensureVisible(
        find.byKey(const ValueKey('filter-panel-apply')),
      );
      await tester.tap(find.byKey(const ValueKey('filter-panel-apply')));
      await tester.pumpAndSettle();

      expect(query.genreIds, [27]);
      expect(query.yearFrom, 2010);
      expect(query.yearTo, 2019);
      expect(query.countryCode, 'IR');
      expect(query.contentClass, 'short_film');
      // Extra genre + decade + country + content = 4 active filters on badge.
      expect(find.text('Filters (4)'), findsOneWidget);
      // Extra genre chip itself is still NOT added to top bar.
      expect(find.text('Horror'), findsNothing);
    },
  );

  testWidgets(
    'Farsi / RTL ambient context flows all bar items strictly from the left in order with no محتوا/year/country chips',
    (tester) async {
      await setLogicalSize(tester, const Size(1400, 900));
      // Intentionally do NOT wrap in keepLayoutLtr so ambient Directionality is RTL.
      await tester.pumpWidget(
        _app(
          FilterBar(
            query: TitleQuery(
              kind: TitleKind.movie,
              enableContentFilters: true,
            ),
            genres: _eightGenres,
            countries: _countries,
            showContentFilters: true,
            onChanged: (_) {},
          ),
          locale: const Locale('fa'),
        ),
      );
      await tester.pumpAndSettle();

      // Confirm no Year, Country, or Content (محتوا) chips in the top bar.
      expect(find.text('همهٔ سال‌ها'), findsNothing);
      expect(find.text('همهٔ کشورها'), findsNothing);
      expect(find.text('محتوا'), findsNothing);
      expect(find.text('کوتاه'), findsNothing);
      expect(find.text('به‌زودی'), findsNothing);
      expect(find.text('واقعی / گفت‌وگو / مستند'), findsNothing);

      // Confirm at most 5 genre chips + Filters trigger + Sort chip.
      final barChips = tester.widgetList<AppChip>(
        find.descendant(
          of: find.byType(FilterBar),
          matching: find.byType(AppChip),
        ),
      );
      expect(barChips.length, 7); // trigger + 5 genres + sort

      // Verify strict left-to-right ordering starting near the left edge.
      final triggerRect = tester.getRect(
        find.byKey(const ValueKey('filter-panel-trigger')),
      );
      expect(triggerRect.left, lessThan(100));

      var prevLeft = triggerRect.left;
      for (var i = 0; i < 6; i++) {
        final rect = tester.getRect(find.byKey(ValueKey('filter-chip-$i')));
        expect(
          rect.left,
          greaterThan(prevLeft),
          reason: 'filter-chip-$i must sit to the right of previous item',
        );
        prevLeft = rect.left;
      }

      // Sort chip is still right after the last genre (no split/right-pinned gap).
      final lastGenreRect = tester.getRect(
        find.byKey(const ValueKey('filter-chip-4')),
      );
      final sortRect = tester.getRect(
        find.byKey(const ValueKey('filter-chip-5')),
      );
      expect(sortRect.left - lastGenreRect.right, lessThan(24));
    },
  );

  testWidgets(
    'FilterPanel supports multi-select countries and All countries clears them',
    (tester) async {
      await setLogicalSize(tester, const Size(1400, 900));
      var query = TitleQuery(kind: TitleKind.movie);
      await tester.pumpWidget(
        _app(
          StatefulBuilder(
            builder: (context, setState) => FilterBar(
              query: query,
              genres: _eightGenres,
              countries: _countries,
              onChanged: (next) => setState(() => query = next),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('filter-panel-trigger')));
      await tester.pumpAndSettle();

      await tester.ensureVisible(
        find.byKey(const ValueKey('filter-panel-country-IR')),
      );
      await tester.tap(find.byKey(const ValueKey('filter-panel-country-IR')));
      await tester.tap(find.byKey(const ValueKey('filter-panel-country-US')));
      await tester.ensureVisible(
        find.byKey(const ValueKey('filter-panel-apply')),
      );
      await tester.tap(find.byKey(const ValueKey('filter-panel-apply')));
      await tester.pumpAndSettle();

      expect(query.countryCodes, ['IR', 'US']);
      expect(query.countryCode, isNull);
      expect(find.text('Filters (2)'), findsOneWidget);

      // Re-open, toggle IR off, then tap All countries to clear remaining US.
      await tester.tap(find.byKey(const ValueKey('filter-panel-trigger')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('filter-panel-country-IR')),
      );
      await tester.tap(find.byKey(const ValueKey('filter-panel-country-IR')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('filter-panel-country-all')));
      await tester.ensureVisible(
        find.byKey(const ValueKey('filter-panel-apply')),
      );
      await tester.tap(find.byKey(const ValueKey('filter-panel-apply')));
      await tester.pumpAndSettle();

      expect(query.countryCodes, isEmpty);
      expect(find.text('Filters'), findsOneWidget);
    },
  );

  testWidgets(
    'Genre, Country, Decade, IMDb, and Sorting chips animate smoothly with identical icon size and zero overshoot',
    (tester) async {
      await setLogicalSize(tester, const Size(1400, 900));
      await tester.pumpWidget(
        _app(
          FilterPanel(
            query: TitleQuery(kind: TitleKind.movie),
            genres: _eightGenres,
            countries: _countries,
            onApply: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      final keys = <String>[
        'filter-panel-genre-28',
        'filter-panel-country-IR',
        'filter-panel-decade-2010s',
        'filter-panel-imdb-7.5',
        'filter-panel-sort-rating',
      ];
      final iconSizes = <double>{};
      final heights = <double>{};

      for (final key in keys) {
        final finder = find.byKey(ValueKey(key));
        await tester.ensureVisible(finder);
        await tester.tap(finder);

        // Sample mid-transition frames: widthFactor & opacity stay strictly in [0, 1].
        var prevWidthFactor = 0.0;
        for (final step in const [
          Duration(milliseconds: 30),
          Duration(milliseconds: 50),
          Duration(milliseconds: 70),
          Duration(milliseconds: 100),
        ]) {
          await tester.pump(step);
          final alignFinder = find.descendant(
            of: finder,
            matching: find.byType(Align),
          );
          for (final align in tester.widgetList<Align>(alignFinder)) {
            final wf = align.widthFactor;
            if (wf != null) {
              expect(wf, inInclusiveRange(0.0, 1.0));
              expect(wf, greaterThanOrEqualTo(prevWidthFactor));
              prevWidthFactor = wf;
            }
          }
          final opacityFinder = find.descendant(
            of: finder,
            matching: find.byType(Opacity),
          );
          for (final op in tester.widgetList<Opacity>(opacityFinder)) {
            expect(op.opacity, inInclusiveRange(0.0, 1.0));
          }
        }

        await tester.pumpAndSettle();
        final icons = tester.widgetList<Icon>(
          find.descendant(of: finder, matching: find.byType(Icon)),
        );
        expect(icons, hasLength(1), reason: '$key must show 1 checkmark icon');
        iconSizes.add(icons.single.size!);
        heights.add(tester.getSize(finder).height);
      }

      // Every section's chip uses the exact same icon size and settled height.
      expect(iconSizes, hasLength(1));
      expect(heights, hasLength(1));
    },
  );

  testWidgets(
    'FilterPanel auto-applies edited sort and filters on Escape, back, or barrier dismiss',
    (tester) async {
      await setLogicalSize(tester, const Size(1400, 900));
      var query = TitleQuery(kind: TitleKind.movie);
      var changes = 0;
      await tester.pumpWidget(
        _app(
          StatefulBuilder(
            builder: (context, setState) => FilterBar(
              query: query,
              genres: _eightGenres,
              countries: _countries,
              onChanged: (next) {
                changes++;
                setState(() => query = next);
              },
            ),
          ),
        ),
      );
      await tester.pump();

      // Dismissing without changes must not trigger onChanged.
      await tester.tap(find.byKey(const ValueKey('filter-panel-trigger')));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(changes, 0);

      // Change sort to IMDb score and press Escape -> auto-applies.
      await tester.tap(find.byKey(const ValueKey('filter-panel-trigger')));
      await tester.pumpAndSettle();
      expect(find.text('IMDb score'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('filter-panel-sort-rating')));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(changes, 1);
      expect(query.sort, TitleSort.rating);
      expect(find.text('Sort: IMDb score'), findsOneWidget);

      // Toggle a genre and dismiss via barrier tap -> auto-applies.
      await tester.tap(find.byKey(const ValueKey('filter-panel-trigger')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('filter-panel-genre-27')),
      );
      await tester.tap(find.byKey(const ValueKey('filter-panel-genre-27')));
      await tester.pump();
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(changes, 2);
      expect(query.genreIds, [27]);
      expect(query.sort, TitleSort.rating);

      // Toggle country and dismiss via system back (maybePop) -> auto-applies.
      await tester.tap(find.byKey(const ValueKey('filter-panel-trigger')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('filter-panel-country-IR')),
      );
      await tester.tap(find.byKey(const ValueKey('filter-panel-country-IR')));
      await tester.pump();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(changes, 3);
      expect(query.countryCodes, ['IR']);
    },
  );
}
