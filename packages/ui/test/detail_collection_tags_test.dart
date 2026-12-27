import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

Widget _wrap(Widget child, {Locale locale = const Locale('en')}) => MaterialApp(
  locale: locale,
  localizationsDelegates: AppStrings.localizationsDelegates,
  supportedLocales: AppStrings.supportedLocales,
  theme: AppTheme.dark(tv: false),
  home: Scaffold(body: SingleChildScrollView(child: child)),
);

const _movie = MediaItem(
  id: 'tmdb:movie:120',
  title: 'The Fellowship of the Ring',
  kind: MediaKind.movie,
  year: 2001,
  tmdbId: 120,
);

const _collectionItems = <MediaItem>[
  _movie,
  MediaItem(
    id: 'tmdb:movie:121',
    title: 'The Two Towers',
    kind: MediaKind.movie,
    year: 2002,
    tmdbId: 121,
  ),
  MediaItem(
    id: 'tmdb:movie:122',
    title: 'The Return of the King',
    kind: MediaKind.movie,
    year: 2003,
    tmdbId: 122,
  ),
];

void main() {
  testWidgets(
    'S11: collection MediaRow renders when non-empty, is focusable, and invokes onCollectionTap',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 900));
      MediaItem? tapped;
      final presentation = MovieDetailPresentation(
        item: _movie,
        collectionName: 'The Lord of the Rings Collection',
        collectionItems: _collectionItems,
      );

      await tester.pumpWidget(
        _wrap(
          DetailSections(
            presentation: presentation,
            memory: FocusMemory(),
            onCollectionTap: (item) => tapped = item,
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const ValueKey<String>('detail-section-collection')),
        findsOneWidget,
      );
      expect(find.text('The Lord of the Rings Collection'), findsOneWidget);
      expect(find.text('The Two Towers'), findsOneWidget);

      await tester.tap(find.text('The Two Towers'));
      await tester.pump();
      expect(tapped?.id, 'tmdb:movie:121');
    },
  );

  testWidgets('S11: collection section is omitted when collectionItems is empty', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(1280, 900));
    final presentation = MovieDetailPresentation(
      item: _movie,
      collectionName: 'Empty Collection',
      collectionItems: const <MediaItem>[],
    );

    await tester.pumpWidget(
      _wrap(
        DetailSections(
          presentation: presentation,
          memory: FocusMemory(),
        ),
      ),
    );
    await tester.pump();

    expect(
      find.byKey(const ValueKey<String>('detail-section-collection')),
      findsNothing,
    );
  });

  testWidgets(
    'S12: deduplicates Reality/Reality-TV & Talk/Talk-Show genres and emits exact tag key on tap',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 900));
      String? tappedTag;
      final presentation = MovieDetailPresentation(
        item: _movie,
        links: const <DetailLink>[
          DetailLink('Reality', '10764', 'with_genres'),
          DetailLink('Reality-TV', '10764', 'with_genres'),
          DetailLink('Talk', '10767', 'with_genres'),
          DetailLink('Talk-Show', '10767', 'with_genres'),
        ],
        tags: const <String>['anime', 'kdrama', 'standup'],
      );

      await tester.pumpWidget(
        _wrap(
          DetailSections(
            presentation: presentation,
            memory: FocusMemory(),
            onTagTap: (tag) => tappedTag = tag,
          ),
        ),
      );
      await tester.pump();

      // Deduplicated genre chips: 1 Reality + 1 Talk, not duplicates.
      expect(find.text('Reality'), findsOneWidget);
      expect(find.text('Reality-TV'), findsNothing);
      expect(find.text('Talk'), findsOneWidget);
      expect(find.text('Talk-Show'), findsNothing);

      // Focusable preserved tag chips.
      expect(find.byKey(const ValueKey<String>('detail-tag-anime')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('detail-tag-kdrama')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('detail-tag-standup')), findsOneWidget);
      expect(find.text('K-Drama'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('detail-tag-kdrama')));
      await tester.pump();
      expect(tappedTag, 'kdrama');
    },
  );

  testWidgets('S12: preserved tag chips render localized Farsi labels', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(1280, 900));
    final presentation = MovieDetailPresentation(
      item: _movie,
      tags: const <String>['anime', 'bollywood'],
    );

    await tester.pumpWidget(
      _wrap(
        DetailSections(
          presentation: presentation,
          memory: FocusMemory(),
          onTagTap: (_) {},
        ),
        locale: const Locale('fa'),
      ),
    );
    await tester.pump();

    expect(find.text('انیمه'), findsOneWidget);
    expect(find.text('بالیوود'), findsOneWidget);
  });
}
