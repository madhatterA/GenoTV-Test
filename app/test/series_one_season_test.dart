import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:core/core.dart' show cataloguePath;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'package:video_player/catalogue_views.dart';

class _Http extends ProviderHttp {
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
          for (var e = 1; e <= 2; e++)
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
          {'season_number': n, 'name': 'Season $n', 'episode_count': 2},
      ],
      'external_ids': {'imdb_id': 'tt7'},
      'original_language': 'en',
    };
  }
}

class _Progress implements ProgressRepository {
  _Progress(this.entries);
  final List<PlaybackProgress> entries;
  @override
  Future<PlaybackProgress?> get(String mediaId) async =>
      entries.where((e) => e.mediaId == mediaId).firstOrNull;
  @override
  Future<void> upsert(PlaybackProgress progress) async {}
  @override
  Future<List<PlaybackProgress>> continueWatching({int limit = 20}) async =>
      entries;
  @override
  Future<List<PlaybackProgress>> history({int limit = 20}) async => entries;
  @override
  Future<void> clear(String mediaId) async {}
  @override
  Stream<PlaybackProgress> watch(String mediaId) => const Stream.empty();
}

const _show = MediaItem(
  id: 'tmdb:tv:7',
  title: 'Fifteen',
  kind: MediaKind.episode,
  tmdbId: 7,
);

Future<_Http> _open(WidgetTester tester, {ProgressRepository? progress}) async {
  await tester.binding.setSurfaceSize(const Size(1440, 1000));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final http = _Http();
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
}
