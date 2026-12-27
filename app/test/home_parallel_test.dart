import 'dart:async';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:contracts/fakes.dart';
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/catalogue_views.dart';

const _call = Duration(milliseconds: 300);

/// Every catalogue call takes 300 ms.
class _SlowCatalogue extends TmdbCatalogue {
  _SlowCatalogue(this.prefix) : super(client: TmdbClient(http: ProviderHttp()));

  final String prefix;

  @override
  Future<MediaPage> browse(BrowseQuery query) async {
    await Future<void>.delayed(_call);
    return MediaPage(
      items: [
        MediaItem(
          id: query.kind == MediaKind.movie ? 'tmdb:movie:1' : 'tmdb:tv:2',
          title: '$prefix ${query.kind!.name}',
          kind: query.kind!,
        ),
      ],
      hasMore: false,
    );
  }

  @override
  Future<TmdbDetails> details(MediaItem item) async {
    await Future<void>.delayed(_call);
    return TmdbDetails(item: item);
  }
}

Widget _home(
  TmdbCatalogue catalogue,
  FavouritesRepository favourites,
  ProgressRepository progress,
) => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  theme: AppTheme.dark(tv: false),
  home: TmdbHomeView(
    catalogue: catalogue,
    favourites: favourites,
    progress: progress,
    onItemTap: (_, _) {},
  ),
);

void main() {
  testWidgets('home first row is ready after one call, not a serial chain', (
    tester,
  ) async {
    final catalogue = _SlowCatalogue('Fresh');
    addTearDown(catalogue.client.http.close);
    final favourites = FakeFavouritesRepository();
    await favourites.setFavourite('tmdb:movie:7', true);
    final progress = FakeProgressRepository();
    await progress.upsert(
      PlaybackProgress(
        mediaId: 'tmdb:movie:9',
        position: const Duration(minutes: 90),
        duration: const Duration(minutes: 100),
        updatedAt: DateTime.utc(2026, 10, 1),
        completed: true,
      ),
    );
    await tester.pumpWidget(_home(catalogue, favourites, progress));
    var elapsed = Duration.zero;
    while (find.byType(HomeScreen).evaluate().isEmpty) {
      await tester.pump(const Duration(milliseconds: 50));
      elapsed += const Duration(milliseconds: 50);
      expect(elapsed, lessThan(const Duration(seconds: 2)));
    }
    // ignore: avoid_print
    print('HOME_FIRST_ROW_MS ${elapsed.inMilliseconds}');
    expect(elapsed, lessThanOrEqualTo(const Duration(milliseconds: 350)));
    final model = tester.widget<HomeScreen>(find.byType(HomeScreen)).viewModel;
    expect(model.rows.map((r) => r.title), contains('Trending Movies'));
    // The slower personal rows join the same screen when they arrive.
    await tester.pump(_call * 2);
    expect(model.rows.map((r) => r.title), [
      'Trending Movies',
      'Trending Shows',
      'Liked',
      'Watched',
    ]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'S35: warm startup with preloaded JsonDiskCache paints Home rows on frame 1 with 0 skeleton frame',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('home_preload_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final disk = JsonDiskCache(dir, MemoryLogger(), maxBytes: 1 << 20);
      await tester.runAsync(() async {
        await disk.write('/trending/movie/week?language=en-US&page=1', {
          'page': 1,
          'total_pages': 1,
          'results': [
            {
              'id': 27205,
              'title': 'Preloaded Inception',
              'release_date': '2010-07-16',
              'poster_path': '/p.jpg',
              'backdrop_path': '/b.jpg',
            },
          ],
        });
      });

      final http = ProviderHttp();
      addTearDown(http.close);
      final networkGate = Completer<Object?>();
      final client = TmdbClient(
        http: http,
        disk: disk,
        fetchJson: (_) => networkGate.future,
      );
      await tester.runAsync(() => client.preloadFromDisk());
      final catalogue = TmdbCatalogue(client: client);
      addTearDown(catalogue.dispose);

      await tester.pumpWidget(
        _home(
          catalogue,
          FakeFavouritesRepository(),
          FakeProgressRepository(),
        ),
      );
      // Frame 1 (immediately after pumpWidget, 0 ms elapsed): HomeScreen is painted
      // with real preloaded rows and ZERO LoadingView/Skeletonizer!
      expect(find.byType(LoadingView), findsNothing);
      expect(find.byType(HomeScreen), findsOneWidget);
      final model = tester.widget<HomeScreen>(find.byType(HomeScreen)).viewModel;
      expect(model.loadState, HomeLoadState.content);
      expect(model.rows.map((r) => r.title), contains('Trending Movies'));
      expect(model.rows.first.items.first.title, 'Preloaded Inception');
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
