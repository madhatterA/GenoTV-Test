import 'dart:async';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/catalogue_views.dart';

Widget _app(Widget child) => MaterialApp(
  theme: AppTheme.dark(tv: false),
  supportedLocales: AppStrings.supportedLocales,
  localizationsDelegates: AppStrings.localizationsDelegates,
  home: child,
);

void main() {
  testWidgets(
    'openTmdbDetail hydrates More Like This shelf excluding current title',
    (tester) async {
      final client = TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('https://meta.genotv.net'),
        fetchJson: (uri) async {
          if (uri.path.contains('/movie/100')) {
            return {
              'id': 100,
              'title': 'Current Movie',
              'release_date': '2024-01-01',
              'genres': [
                {'id': 28, 'name': 'Action'},
                {'id': 18, 'name': 'Drama'},
              ],
              'external_ids': {'imdb_id': 'tt0000100'},
            };
          }
          return {
            'page': 1,
            'total_pages': 1,
            'results': [
              {'id': 100, 'title': 'Current Movie', 'genre_ids': [28]},
              {'id': 200, 'title': 'Related Alpha', 'genre_ids': [28]},
              {'id': 201, 'title': 'Related Beta', 'genre_ids': [28]},
            ],
          };
        },
      );
      final catalogue = TmdbCatalogue(client: client);
      final item = MediaItem(
        id: 'tmdb:movie:100',
        title: 'Current Movie',
        kind: MediaKind.movie,
        tmdbId: 100,
        imdbId: 'tt0000100',
      );

      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => unawaited(
                openTmdbDetail(
                  context,
                  catalogue: catalogue,
                  item: item,
                  onPlayMovie: (_, _) async {},
                  onPlayEpisode: (_, _, _) async {},
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('detail-section-related')),
        findsOneWidget,
      );
      expect(find.text('Related Alpha'), findsOneWidget);
      expect(find.text('Related Beta'), findsOneWidget);
    },
  );

  testWidgets(
    'openTmdbDetail degrades cleanly when related discover request fails',
    (tester) async {
      final client = TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('https://meta.genotv.net'),
        fetchJson: (uri) async {
          if (uri.path.contains('/movie/100')) {
            return {
              'id': 100,
              'title': 'Current Movie',
              'release_date': '2024-01-01',
              'genres': [
                {'id': 28, 'name': 'Action'},
              ],
            };
          }
          throw Exception('discover unavailable');
        },
      );
      final catalogue = TmdbCatalogue(client: client);
      final item = MediaItem(
        id: 'tmdb:movie:100',
        title: 'Current Movie',
        kind: MediaKind.movie,
        tmdbId: 100,
      );

      await tester.pumpWidget(
        _app(
          Builder(
            builder: (context) => TextButton(
              onPressed: () => unawaited(
                openTmdbDetail(
                  context,
                  catalogue: catalogue,
                  item: item,
                  onPlayMovie: (_, _) async {},
                  onPlayEpisode: (_, _, _) async {},
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(find.text('Current Movie'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('detail-section-related')),
        findsNothing,
      );
    },
  );
}
