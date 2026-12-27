import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:core/core.dart' show cataloguePath;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'package:video_player/catalogue_views.dart';

class _Http extends ProviderHttp {
  _Http({this.episodesPerSeason = 2});

  final int episodesPerSeason;
  final tmdb = <String>[];

  @override
  Future<Object?> getJson(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
  }) async {
    final path = uri.path;
    tmdb.add(path);
    final season = RegExp(r'/season/(\d+)$').firstMatch(path)?.group(1);
    if (season != null) {
      final n = int.parse(season);
      return {
        'name': 'Season $n',
        'episodes': [
          for (var e = 1; e <= episodesPerSeason; e++)
            {
              'season_number': n,
              'episode_number': e,
              'name': 'S${n}E$e name',
              'runtime': 40,
            },
        ],
      };
    }
    return {
      'name': 'Fifteen',
      'first_air_date': '2020-01-01',
      'seasons': [
        for (var n = 1; n <= 15; n++)
          {
            'season_number': n,
            'name': 'Season $n',
            'episode_count': episodesPerSeason,
          },
      ],
      'external_ids': {'imdb_id': 'tt7'},
      'original_language': 'en',
    };
  }
}

class _Progress implements ProgressRepository {
  _Progress(this.entries);
  final List<PlaybackProgress> entries;
  int getCalls = 0;
  int getManyCalls = 0;
  @override
  Future<PlaybackProgress?> get(String mediaId) async {
    getCalls++;
    return entries.where((e) => e.mediaId == mediaId).firstOrNull;
  }

  @override
  Future<Map<String, PlaybackProgress>> getMany(
    Iterable<String> mediaIds,
  ) async {
    getManyCalls++;
    final wanted = mediaIds.toSet();
    return <String, PlaybackProgress>{
      for (final e in entries)
        if (wanted.contains(e.mediaId)) e.mediaId: e,
    };
  }
  @override
  Future<void> upsert(PlaybackProgress progress) async {
    entries.removeWhere((e) => e.mediaId == progress.mediaId);
    entries.add(progress);
  }
  @override
  Future<List<PlaybackProgress>> continueWatching({int limit = 20}) async =>
      entries;
  @override
  Future<List<PlaybackProgress>> history({int limit = 20}) async => entries;
  @override
  Future<void> clear(String mediaId) async {
    entries.removeWhere((e) => e.mediaId == mediaId);
  }
  @override
  Stream<PlaybackProgress> watch(String mediaId) => const Stream.empty();
}

const _show = MediaItem(
  id: 'tmdb:tv:7',
  title: 'Fifteen',
  kind: MediaKind.episode,
  tmdbId: 7,
);

Future<_Http> _open(
  WidgetTester tester, {
  ProgressRepository? progress,
  VoidCallback? onProgressSaved,
  int episodesPerSeason = 2,
}) async {
  await tester.binding.setSurfaceSize(const Size(1440, 1000));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final http = _Http(episodesPerSeason: episodesPerSeason);
  addTearDown(http.close);
  final catalogue = TmdbCatalogue(client: TmdbClient(http: http));
  addTearDown(catalogue.dispose);
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: const [AppStrings.delegate],
      theme: AppTheme.dark(tv: false),
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => openTmdbDetail(
              context,
              catalogue: catalogue,
              item: _show,
              progress: progress,
              onProgressSaved: onProgressSaved,
              onPlayMovie: (_, _) {},
              onPlayEpisode: (_, _, _) {},
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
  return http;
}

List<String> _seasonCalls(_Http http) =>
    http.tmdb.where((p) => p.contains('/season/')).toList();

void main() {
  testWidgets(
    '15 seasons: the show and one season before the page fills; another season on its tab',
    (tester) async {
      final http = await _open(tester);
      expect(http.tmdb.where((p) => p == '$cataloguePath/tv/7'), hasLength(1));
      expect(_seasonCalls(http), ['$cataloguePath/tv/7/season/1']);
      expect(find.textContaining('S1E1 name'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('season-chip-2')));
      await tester.pumpAndSettle();
      expect(_seasonCalls(http), [
        '$cataloguePath/tv/7/season/1',
        '$cataloguePath/tv/7/season/3',
      ]);
      expect(find.textContaining('S3E1 name'), findsOneWidget);

      // Back to a loaded season: no new request.
      await tester.tap(find.byKey(const ValueKey<String>('season-chip-0')));
      await tester.pumpAndSettle();
      expect(_seasonCalls(http), hasLength(2));
    },
  );

  testWidgets('the season with saved progress is the one that opens', (
    tester,
  ) async {
    final http = await _open(
      tester,
      progress: _Progress([
        PlaybackProgress(
          mediaId: 'tmdb:tv:7:s4e2',
          position: const Duration(minutes: 10),
          duration: const Duration(minutes: 40),
          updatedAt: DateTime.utc(2026, 11, 1),
          completed: false,
        ),
      ]),
    );
    expect(_seasonCalls(http), ['$cataloguePath/tv/7/season/4']);
    expect(find.textContaining('S4E1 name'), findsOneWidget);
  });

  testWidgets(
    'S42: 25-episode season loads watch progress in 1 batched getMany call and 0 per-episode get calls',
    (tester) async {
      final progress = _Progress([
        PlaybackProgress(
          mediaId: 'tmdb:tv:7:s1e1',
          position: const Duration(minutes: 20),
          duration: const Duration(minutes: 40),
          updatedAt: DateTime.utc(2026, 11, 1),
          completed: false,
        ),
        PlaybackProgress(
          mediaId: 'tmdb:tv:7:s1e25',
          position: const Duration(minutes: 10),
          duration: const Duration(minutes: 40),
          updatedAt: DateTime.utc(2026, 11, 2),
          completed: false,
        ),
      ]);
      await _open(tester, progress: progress, episodesPerSeason: 25);
      expect(progress.getManyCalls, 1);
      expect(progress.getCalls, 0);
      expect(find.textContaining('S1E1 name'), findsOneWidget);
    },
  );

  testWidgets(
    'mark season watched toggles persistence, watched badges, and notifies listeners immediately',
    (tester) async {
      final progress = _Progress([]);
      var savedNotices = 0;
      await _open(
        tester,
        progress: progress,
        onProgressSaved: () => savedNotices++,
        episodesPerSeason: 2,
      );

      final markButton = find.byKey(
        const ValueKey<String>('mark-season-watched'),
      );
      expect(markButton, findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('episode-watched-1-1')),
        findsNothing,
      );

      await tester.tap(markButton);
      await tester.pumpAndSettle();

      expect(savedNotices, 1);
      expect(progress.entries.map((e) => e.mediaId).toSet(), {
        'tmdb:tv:7:s1e1',
        'tmdb:tv:7:s1e2',
      });
      expect(progress.entries.every((e) => e.completed), isTrue);
      expect(
        find.byKey(const ValueKey<String>('episode-watched-1-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('episode-watched-1-2')),
        findsOneWidget,
      );

      // Tapping again marks the whole season unwatched and clears persistence.
      await tester.tap(markButton);
      await tester.pumpAndSettle();

      expect(savedNotices, 2);
      expect(progress.entries, isEmpty);
      expect(
        find.byKey(const ValueKey<String>('episode-watched-1-1')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('episode-watched-1-2')),
        findsNothing,
      );
    },
  );

  testWidgets(
    'per-episode watched toggle persists via upsert/clear, avoids playing, and dims season tab when all watched',
    (tester) async {
      final progress = _Progress([]);
      var savedNotices = 0;
      await _open(
        tester,
        progress: progress,
        onProgressSaved: () => savedNotices++,
        episodesPerSeason: 2,
      );

      final ep1Toggle = find.byKey(
        const ValueKey<String>('episode-toggle-watched-1-1'),
      );
      final ep2Toggle = find.byKey(
        const ValueKey<String>('episode-toggle-watched-1-2'),
      );
      expect(ep1Toggle, findsOneWidget);
      expect(ep2Toggle, findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('season-chip-watched-0')),
        findsNothing,
      );

      // Mark episode 1 watched.
      await tester.tap(ep1Toggle);
      await tester.pumpAndSettle();
      expect(savedNotices, 1);
      expect(progress.entries.map((e) => e.mediaId), ['tmdb:tv:7:s1e1']);
      expect(progress.entries.single.completed, isTrue);
      expect(
        tester
            .widget<Opacity>(
              find.byKey(const ValueKey<String>('episode-text-1-1')),
            )
            .opacity,
        EpisodeRow.watchedOpacity,
      );
      expect(
        find.byKey(const ValueKey<String>('season-chip-watched-0')),
        findsNothing,
      );

      // Mark episode 2 watched -> season 1 tab becomes dimmed.
      await tester.tap(ep2Toggle);
      await tester.pumpAndSettle();
      expect(savedNotices, 2);
      expect(progress.entries.map((e) => e.mediaId).toSet(), {
        'tmdb:tv:7:s1e1',
        'tmdb:tv:7:s1e2',
      });
      expect(
        find.byKey(const ValueKey<String>('season-chip-watched-0')),
        findsOneWidget,
      );

      // Unmark episode 1 -> clears only episode 1 and un-dims season 1 tab.
      await tester.tap(ep1Toggle);
      await tester.pumpAndSettle();
      expect(savedNotices, 3);
      expect(progress.entries.map((e) => e.mediaId), ['tmdb:tv:7:s1e2']);
      expect(
        tester
            .widget<Opacity>(
              find.byKey(const ValueKey<String>('episode-text-1-1')),
            )
            .opacity,
        1.0,
      );
      expect(
        find.byKey(const ValueKey<String>('season-chip-watched-0')),
        findsNothing,
      );
    },
  );
}
