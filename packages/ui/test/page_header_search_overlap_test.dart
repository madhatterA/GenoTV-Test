import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

List<AppDestination> _destinations(BuildContext context) {
  final strings = AppStrings.of(context);
  final recents = RecentLinks(MemorySettingsStore());
  return <AppDestination>[
    AppDestination(
      id: 'downloads',
      label: strings.common_downloads,
      icon: Icons.download,
      builder: (_) => DownloadsPage(
        load: () async => const [],
        onPlay: (_) {},
        onDelete: (_) async => null,
        onDeleteAll: () async => null,
        onKeep: (_) async => null,
        onStop: (_) async {},
      ),
    ),
    AppDestination(
      id: 'movies',
      label: strings.common_movies,
      icon: Icons.movie,
      builder: (_) => PagedTitleGrid(
        title: strings.common_movies,
        initialQuery: TitleQuery(kind: TitleKind.movie),
        source: (_, _) async => TitlePage(items: const []),
        onItemTap: (_) {},
      ),
    ),
    AppDestination(
      id: 'tv',
      label: strings.common_tvShows,
      icon: Icons.tv,
      builder: (_) => PagedTitleGrid(
        title: strings.common_tvShows,
        initialQuery: TitleQuery(kind: TitleKind.tv),
        source: (_, _) async => TitlePage(items: const []),
        onItemTap: (_) {},
      ),
    ),
    AppDestination(
      id: 'genres',
      label: strings.common_genres,
      icon: Icons.category,
      builder: (_) => GenresPage(
        genresByKind: const {TitleKind.movie: [], TitleKind.tv: []},
        onSeeAll: (_, _) {},
      ),
    ),
    AppDestination(
      id: 'library',
      label: strings.common_liked,
      icon: Icons.video_library,
      builder: (_) => LibraryScreen(
        items: const [],
        scope: BrowseScope.movies,
        onItemTap: (_) {},
        onFeaturedOpen: () {},
      ),
    ),
    AppDestination(
      id: 'playLink',
      label: strings.common_playLink,
      icon: Icons.link,
      builder: (_) => PlayLinkPage(
        recents: recents,
        onPlay: (_) async => null,
        pickTorrent: null,
      ),
    ),
    AppDestination(
      id: 'search',
      label: strings.common_search,
      icon: Icons.search,
      builder: (_) => const Scaffold(body: SizedBox.shrink()),
    ),
  ];
}

Widget _shellApp({
  required Locale locale,
  required String activeId,
  TextDirection direction = TextDirection.ltr,
}) => MaterialApp(
  locale: locale,
  supportedLocales: AppStrings.supportedLocales,
  localizationsDelegates: AppStrings.localizationsDelegates,
  theme: AppTheme.dark(tv: false),
  builder: (_, child) => Directionality(textDirection: direction, child: child!),
  home: AdaptiveBehavior(
    child: Builder(
      builder: (context) => AppShell(
        sidebarMinWindow: double.infinity,
        activeId: activeId,
        destinations: _destinations(context),
      ),
    ),
  ),
);

void main() {
  const sizes = <Size>[Size(390, 844), Size(800, 600), Size(1000, 700)];
  const locales = <(Locale, TextDirection, String)>[
    (Locale('en'), TextDirection.ltr, 'en LTR'),
    (Locale('fa'), TextDirection.ltr, 'fa (app LTR)'),
    (Locale('fa'), TextDirection.rtl, 'fa RTL'),
  ];
  const tabs = <String>[
    'downloads',
    'movies',
    'tv',
    'genres',
    'library',
    'playLink',
  ];

  for (final (locale, direction, localeLabel) in locales) {
    for (final size in sizes) {
      for (final tab in tabs) {
        testWidgets(
          'top-search and menu-pill never overlap header on $tab ($localeLabel, ${size.width.toInt()}x${size.height.toInt()})',
          (tester) async {
            await setLogicalSize(tester, size);
            await tester.pumpWidget(
              _shellApp(locale: locale, direction: direction, activeId: tab),
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);

            final searchFinder = find.byKey(const ValueKey<String>('top-search'));
            final pillFinder = find.byKey(const ValueKey<String>('menu-pill'));
            final headerFinder = find.byType(PageHeader);
            expect(searchFinder, findsOneWidget);
            expect(pillFinder, findsOneWidget);
            expect(headerFinder, findsOneWidget);

            final searchRect = tester.getRect(searchFinder);
            final pillRect = tester.getRect(pillFinder);

            final headerTexts = find.descendant(
              of: headerFinder,
              matching: find.byType(Text),
            );
            expect(headerTexts, findsOneWidget);
            final titleRect = tester.getRect(headerTexts);
            expect(
              searchRect.overlaps(titleRect),
              isFalse,
              reason:
                  'top-search $searchRect overlaps $tab title $titleRect ($localeLabel)',
            );
            expect(
              pillRect.overlaps(titleRect),
              isFalse,
              reason:
                  'menu-pill $pillRect overlaps $tab title $titleRect ($localeLabel)',
            );

            for (final action in find
                .descendant(
                  of: headerFinder,
                  matching: find.byType(AppIconButton),
                )
                .evaluate()) {
              final actionRect = tester.getRect(find.byWidget(action.widget));
              expect(
                searchRect.overlaps(actionRect),
                isFalse,
                reason:
                    'top-search $searchRect overlaps header action $actionRect ($localeLabel)',
              );
            }
          },
        );
      }
    }
  }

  for (final size in const [Size(390, 844), Size(800, 600)]) {
    testWidgets(
      'pushed Farsi PageHeader clears right-side back button (${size.width.toInt()}x${size.height.toInt()})',
      (tester) async {
        await setLogicalSize(tester, size);
        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('fa'),
            supportedLocales: AppStrings.supportedLocales,
            localizationsDelegates: AppStrings.localizationsDelegates,
            theme: AppTheme.dark(tv: false),
            home: AdaptiveBehavior(
              child: const Scaffold(
                body: PageHeader(title: 'دانلود', showBackButton: true),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final backRect = tester.getRect(
          find.byKey(const ValueKey<String>('top-back')),
        );
        final titleRect = tester.getRect(
          find.descendant(
            of: find.byType(PageHeader),
            matching: find.byType(Text),
          ),
        );
        expect(backRect.overlaps(titleRect), isFalse);
      },
    );
  }
}
