import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:contracts/fakes.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/fixture_artwork.dart';
import 'support/surface_size.dart';

Widget _app(Widget child) => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  theme: AppTheme.dark(tv: false),
  home: Scaffold(body: child),
);

SeriesViewModel _model() => SeriesViewModel(seasons: fixtureSeriesSeasons());

Future<void> _pumpSeries(
  WidgetTester tester,
  SeriesViewModel model, {
  ValueChanged<SeriesEpisode>? onPlay,
  ValueChanged<SeriesEpisode>? onShowEpisodeDetails,
}) async {
  await setLogicalSize(tester, const Size(1920, 1080));
  await tester.pumpWidget(
    _app(
      SeriesDetailScreen(
        presentation: fixtureSeriesPresentation(),
        viewModel: model,
        onPlay: onPlay ?? (_) {},
        onShowEpisodeDetails: onShowEpisodeDetails,
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
  await _reveal(tester, find.byKey(const ValueKey<String>('season-selector')));
}

/// Scrolls [finder] into view at the bottom of the viewport.
Future<void> _reveal(WidgetTester tester, Finder finder) async {
  await Scrollable.ensureVisible(tester.element(finder), alignment: 1);
  await tester.pump();
}

void main() {
  group('season chips', () {
    testWidgets('the selected season is the filled chip; tapping swaps', (
      tester,
    ) async {
      final model = _model();
      await _pumpSeries(tester, model);
      AppChip chip(int i) => tester.widget<AppChip>(
        find.byKey(ValueKey<String>('season-chip-$i')),
      );
      expect(chip(0).selected, isTrue);
      expect(chip(1).selected, isFalse);
      await tester.tap(find.byKey(const ValueKey<String>('season-chip-1')));
      await tester.pump();
      expect(model.selectedSeason, 2);
      expect(chip(0).selected, isFalse);
      expect(chip(1).selected, isTrue);
    });
  });

  group('episode row text', () {
    for (final size in const <Size>[
      Size(480, 700),
      Size(800, 700),
      Size(1920, 1080),
    ]) {
      testWidgets('title, length and overview at ${size.width.toInt()}', (
        tester,
      ) async {
        await setLogicalSize(tester, size);
        await tester.pumpWidget(
          _app(
            EpisodeRow(
              episode: SeriesEpisode(
                season: 1,
                episode: 1,
                title: 'A very long episode title that cannot possibly fit on one line',
                duration: const Duration(minutes: 43),
                description:
                    'The crew follows a lead that surfaces after the storm, and Elena has to decide how much of the truth she can afford to tell before the harbor board meets again.' *
                    6,
              ),
              onPlay: () {},
            ),
          ),
        );
        final desc = find.textContaining('The crew follows');
        expect(find.text('43 min'), findsOneWidget);
        if (size.width < 600) {
          // Phone: no overview (DESIGN_SPEC §8.5).
          expect(desc, findsNothing);
          return;
        }
        final text = tester.widget<Text>(desc);
        expect(text.maxLines, 2);
        expect(text.overflow, TextOverflow.ellipsis);
        expect(
          tester.renderObject<RenderParagraph>(desc).didExceedMaxLines,
          isTrue,
        );
        expect(
          tester.getRect(desc).top,
          greaterThanOrEqualTo(tester.getRect(find.text('43 min')).bottom),
        );
      });
    }
  });

  group('episode list', () {
    testWidgets('tapping an episode plays exactly that season/episode', (
      tester,
    ) async {
      final model = _model();
      final played = <SeriesEpisode>[];
      await _pumpSeries(tester, model, onPlay: played.add);
      await tester.tap(find.byKey(const ValueKey<String>('season-chip-1')));
      await tester.pump();
      final row = find.byKey(const ValueKey<String>('episode-row-2-5'));
      await tester.dragUntilVisible(
        row,
        find.byType(CustomScrollView),
        const Offset(0, -300),
      );
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pump();
      expect(played, hasLength(1));
      expect(played.single.season, 2);
      expect(played.single.episode, 5);
      expect(model.focusedEpisode?.episode, 5);
    });

    testWidgets('Play plays the next-up episode', (tester) async {
      final seasons = fixtureSeriesSeasons();
      final nextUpEpisode = seasons
          .singleWhere((s) => s.number == 2)
          .episodes[6];
      final model = SeriesViewModel(seasons: seasons);
      // Simulate an already-loaded next-up without a repository round trip.
      await model.setNextUp(nextUpEpisode);
      final played = <SeriesEpisode>[];
      await _pumpSeries(tester, model, onPlay: played.add);
      await tester.tap(
        find.byKey(const ValueKey<String>('detail-play-action')),
      );
      await tester.pump();
      expect(played.single, nextUpEpisode);
    });

    testWidgets('playback-return refresh keeps season and focused row', (
      tester,
    ) async {
      final model = _model();
      await _pumpSeries(tester, model);
      await tester.tap(find.byKey(const ValueKey<String>('season-chip-1')));
      await tester.pump();
      final row = find.byKey(const ValueKey<String>('episode-row-2-1'));
      await _reveal(tester, row);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pump();
      final stateBefore = tester.state<SeriesDetailScreenState>(
        find.byType(SeriesDetailScreen),
      );
      // A refreshed presentation (same item id, new progress) must not
      // remount the page.
      await tester.pumpWidget(
        _app(
          SeriesDetailScreen(
            presentation: fixtureSeriesPresentation(),
            viewModel: model,
            onPlay: (_) {},
          ),
        ),
      );
      await tester.pump();
      final stateAfter = tester.state<SeriesDetailScreenState>(
        find.byType(SeriesDetailScreen),
      );
      expect(identical(stateBefore, stateAfter), isTrue);
      expect(model.selectedSeason, 2);
    });
  });

  group('cast popup and person navigation', () {
    testWidgets('late Known For from previous actor is discarded', (
      tester,
    ) async {
      final pending = Completer<TitlePage>();
      final memory = FocusMemory();
      final movies = fixturePersonFilmography();
      Widget screen(int id) => _app(
        PersonDetailScreen(
          person: CastMember(name: 'Actor $id', id: id),
          memory: memory,
          source: (query, _) async => query.personId == 101
              ? pending.future
              : TitlePage(items: [movies.last]),
        ),
      );
      await tester.pumpWidget(screen(101));
      await tester.pumpWidget(screen(202));
      pending.complete(TitlePage(items: [movies.first]));
      await tester.pumpAndSettle();
      final row = tester.widget<MediaRow>(
        find.byKey(const ValueKey('person-known-for')),
      );
      expect(row.items.single.id, movies.last.id);
    });
    testWidgets('Known For follows a refreshed first grid page', (
      tester,
    ) async {
      final movies = fixturePersonFilmography();
      var item = movies.first;
      await tester.pumpWidget(
        _app(
          PersonDetailScreen(
            person: const CastMember(name: 'Actor', id: 101),
            memory: FocusMemory(),
            source: (_, _) async => TitlePage(items: [item]),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final grid = tester.widget<PagedTitleGrid>(find.byType(PagedTitleGrid));
      item = movies.last;
      await grid.source(grid.initialQuery, 1);
      await tester.pumpAndSettle();
      final row = tester.widget<MediaRow>(
        find.byKey(const ValueKey('person-known-for')),
      );
      expect(row.items.single.id, item.id);
    });
    testWidgets('Known For and grid switch together from movies to TV', (
      tester,
    ) async {
      await setLogicalSize(tester, const Size(1440, 1000));
      final movies = fixturePersonFilmography();
      await tester.pumpWidget(
        _app(
          PersonDetailScreen(
            person: const CastMember(name: 'Actor', id: 101),
            memory: FocusMemory(),
            source: (q, _) async => TitlePage(
              items: [q.kind == TitleKind.tv ? movies.last : movies.first],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('title-kind-tv')));
      await tester.pumpAndSettle();
      final row = tester.widget<MediaRow>(
        find.byKey(const ValueKey('person-known-for')),
      );
      expect(row.items.single.id, movies.last.id);
      expect(
        tester
            .widget<PagedTitleGrid>(find.byType(PagedTitleGrid))
            .initialQuery
            .kind,
        TitleKind.tv,
      );
    });
    testWidgets('person detail renders portrait, name, and filmography', (
      tester,
    ) async {
      final memory = FocusMemory();
      final person = fixtureCastMembers().first;
      await tester.pumpWidget(
        _app(
          PersonDetailScreen(
            person: person,
            memory: memory,
            source: (_, _) async =>
                TitlePage(items: fixturePersonFilmography()),
          ),
        ),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('person-portrait')),
        findsOneWidget,
      );
      expect(find.text(person.name), findsOneWidget);
      expect(find.byType(PagedTitleGrid), findsOneWidget);
      expect(find.byType(FilterBar), findsOneWidget);
    });
  });

  group('series page layout sweep', () {
    for (final size in const [
      Size(480, 480),
      Size(800, 600),
      Size(1280, 800),
    ]) {
      testWidgets(
        'no overflow at ${size.width.toInt()}x${size.height.toInt()}',
        (tester) async {
          await setLogicalSize(tester, size);
          await tester.pumpWidget(
            _app(
              SeriesDetailScreen(
                presentation: fixtureSeriesPresentation(),
                viewModel: _model(),
                onPlay: (_) {},
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 300));
          expect(tester.takeException(), isNull);
        },
      );
    }
  });

  group('episode thumbnail size', () {
    for (final (width, expected) in <(double, double)>[
      (480, 160),
      (1400, 240),
    ]) {
      testWidgets(
        'thumbnail is $expected wide, 16:9, in a ${width.toInt()} window',
        (tester) async {
          await setLogicalSize(tester, Size(width, 900));
          await tester.pumpWidget(
            _app(
              SeriesDetailScreen(
                presentation: fixtureSeriesPresentation(),
                viewModel: _model(),
                onPlay: (_) {},
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 300));
          final thumb = tester.getSize(
            find.byKey(const ValueKey<String>('episode-thumb')).first,
          );
          expect(thumb.width, expected);
          expect(thumb.height, closeTo(expected * 9 / 16, 0.5));
          expect(tester.takeException(), isNull);
        },
      );
    }
  });

  group('2x text and goldens', () {
    testWidgets('season/episode layout is safe at 2x text scale', (
      tester,
    ) async {
      final resolver = await loadFixtureArtworkResolver(tester);
      await setLogicalSize(tester, const Size(1920, 1080));
      final model = _model();
      await tester.pumpWidget(
        Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: ArtworkResolverScope(
              resolver: resolver,
              child: _app(
                SeriesDetailScreen(
                  presentation: fixtureSeriesPresentation(),
                  viewModel: model,
                  onPlay: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
    });

    testWidgets('series detail golden at 1920x1080', (tester) async {
      final resolver = await loadFixtureArtworkResolver(tester);
      await setLogicalSize(tester, const Size(1920, 1080));
      await tester.pumpWidget(
        ArtworkResolverScope(
          resolver: resolver,
          child: _app(
            SeriesDetailScreen(
              presentation: fixtureSeriesPresentation(),
              viewModel: _model(),
              onPlay: (_) {},
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await expectLater(
        find.byType(SeriesDetailScreen),
        matchesGoldenFile('goldens/series_detail_1920.png'),
      );
    });

    testWidgets('person detail golden at 1920x1080', (tester) async {
      final resolver = await loadFixtureArtworkResolver(tester);
      await setLogicalSize(tester, const Size(1920, 1080));
      final memory = FocusMemory();
      await tester.pumpWidget(
        ArtworkResolverScope(
          resolver: resolver,
          child: _app(
            PersonDetailScreen(
              person: fixtureCastMembers().first,
              memory: memory,
              source: (_, _) async =>
                  TitlePage(items: fixturePersonFilmography()),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await expectLater(
        find.byType(PersonDetailScreen),
        matchesGoldenFile('goldens/person_detail_1920.png'),
      );
    });
  });

  group('callback idempotence', () {
    testWidgets('selecting the same season twice notifies once', (
      tester,
    ) async {
      final model = _model();
      await _pumpSeries(tester, model);
      var notifications = 0;
      model.addListener(() => notifications++);
      model.selectSeason(1); // already selected season 1: no-op
      expect(notifications, 0);
      model.selectSeason(2);
      expect(notifications, 1);
      model.selectSeason(2); // repeat select: idempotent
      expect(notifications, 1);
    });
  });

  group('watch marks and search person tap (phase-12)', () {
    testWidgets(
      'Mark Season as Watched eye icon button toggles watched state and episode badges',
      (tester) async {
        final model = _model();
        addTearDown(model.dispose);
        final markedCalls = <int>[];
        await setLogicalSize(tester, const Size(1280, 900));
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppStrings.localizationsDelegates,
            supportedLocales: AppStrings.supportedLocales,
            theme: AppTheme.dark(tv: false),
            home: SeriesDetailScreen(
              presentation: fixtureSeriesPresentation(),
              viewModel: model,
              onPlay: (_) {},
              onMarkSeasonWatched: (season) {
                markedCalls.add(season);
                final current = model.season!;
                model.setSeasonWatched(season, !current.allWatched);
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        final buttonFinder = find.byKey(
          const ValueKey<String>('mark-season-watched'),
        );
        expect(buttonFinder, findsOneWidget);
        expect(find.text('Mark Season as Watched'), findsNothing);

        var button = tester.widget<AppIconButton>(buttonFinder);
        expect(button.icon, PhosphorIconsRegular.eye);
        expect(button.semanticLabel, 'Mark Season as Watched');
        expect(
          find.byKey(const ValueKey<String>('episode-watched-1-1')),
          findsNothing,
        );

        // Tap once -> marks active season watched immediately.
        await tester.tap(buttonFinder);
        await tester.pumpAndSettle();
        expect(markedCalls, <int>[1]);
        button = tester.widget<AppIconButton>(buttonFinder);
        expect(button.icon, PhosphorIconsRegular.eyeSlash);
        expect(button.semanticLabel, 'Mark Unwatched');
        for (final ep in model.season!.episodes) {
          expect(ep.watched, isTrue);
          expect(ep.progress, isNull);
        }
        expect(
          find.byKey(const ValueKey<String>('episode-watched-1-1')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('episode-watched-1-2')),
          findsOneWidget,
        );
        // Season 2 remains untouched.
        expect(model.seasons[1].allWatched, isFalse);

        // Tap again -> toggles active season back to unwatched.
        await tester.tap(buttonFinder);
        await tester.pumpAndSettle();
        expect(markedCalls, <int>[1, 1]);
        button = tester.widget<AppIconButton>(buttonFinder);
        expect(button.icon, PhosphorIconsRegular.eye);
        expect(button.semanticLabel, 'Mark Season as Watched');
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
      'per-episode watched button toggles independently without playing and dims episode and completed season tab',
      (tester) async {
        final model = SeriesViewModel(
          seasons: <SeriesSeason>[
            const SeriesSeason(
              number: 1,
              title: 'Season 1',
              episodes: <SeriesEpisode>[
                SeriesEpisode(
                  season: 1,
                  episode: 1,
                  title: 'S01E01 · First',
                  duration: Duration(minutes: 40),
                  description: 'Ep 1 description',
                ),
                SeriesEpisode(
                  season: 1,
                  episode: 2,
                  title: 'S01E02 · Second',
                  duration: Duration(minutes: 42),
                  description: 'Ep 2 description',
                ),
              ],
            ),
            const SeriesSeason(
              number: 2,
              title: 'Season 2',
              episodes: <SeriesEpisode>[
                SeriesEpisode(
                  season: 2,
                  episode: 1,
                  title: 'S02E01 · Next',
                  duration: Duration(minutes: 45),
                  description: 'Ep 3 description',
                ),
              ],
            ),
          ],
        );
        addTearDown(model.dispose);
        final played = <SeriesEpisode>[];
        await setLogicalSize(tester, const Size(1280, 900));
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppStrings.localizationsDelegates,
            supportedLocales: AppStrings.supportedLocales,
            theme: AppTheme.dark(tv: false),
            home: SeriesDetailScreen(
              presentation: fixtureSeriesPresentation(),
              viewModel: model,
              onPlay: played.add,
              onToggleEpisodeWatched: (ep) {
                model.setEpisodeWatched(ep.season, ep.episode, !ep.watched);
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        final ep1Toggle = find.byKey(
          const ValueKey<String>('episode-toggle-watched-1-1'),
        );
        final ep2Toggle = find.byKey(
          const ValueKey<String>('episode-toggle-watched-1-2'),
        );
        await _reveal(tester, ep2Toggle);
        await tester.pumpAndSettle();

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

        // Toggle episode 1 watched -> does not trigger play, dims episode 1,
        // season 1 tab stays full opacity because episode 2 is still unwatched.
        await tester.tap(ep1Toggle);
        await tester.pumpAndSettle();
        expect(played, isEmpty);
        expect(model.seasons[0].episodes[0].watched, isTrue);
        expect(model.seasons[0].allWatched, isFalse);
        expect(
          tester.widget<AppIconButton>(ep1Toggle).icon,
          PhosphorIconsRegular.eyeSlash,
        );
        expect(
          tester
              .widget<Opacity>(
                find.byKey(const ValueKey<String>('episode-text-1-1')),
              )
              .opacity,
          EpisodeRow.watchedOpacity,
        );
        expect(
          tester
              .widget<Opacity>(
                find.byKey(const ValueKey<String>('episode-thumb-dim-1-1')),
              )
              .opacity,
          EpisodeRow.watchedOpacity,
        );
        expect(
          find.byKey(const ValueKey<String>('episode-watched-1-1')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('season-chip-watched-0')),
          findsNothing,
        );

        // Toggle episode 2 watched -> season 1 is now fully watched and dimmed.
        await tester.tap(ep2Toggle);
        await tester.pumpAndSettle();
        expect(played, isEmpty);
        expect(model.seasons[0].allWatched, isTrue);
        final chip0Dim = find.byKey(
          const ValueKey<String>('season-chip-watched-0'),
        );
        expect(chip0Dim, findsOneWidget);
        expect(tester.widget<Opacity>(chip0Dim).opacity, lessThan(1.0));
        expect(
          find.byKey(const ValueKey<String>('season-chip-watched-1')),
          findsNothing,
        );

        // Select season 2 -> season 1 chip remains dimmed (unselected opacity).
        await tester.tap(find.byKey(const ValueKey<String>('season-chip-1')));
        await tester.pumpAndSettle();
        expect(tester.widget<Opacity>(chip0Dim).opacity, lessThan(0.7));

        // Return to season 1 and unmark episode 1 -> restores full opacity on
        // episode 1 and season 1 tab.
        await tester.tap(find.byKey(const ValueKey<String>('season-chip-0')));
        await tester.pumpAndSettle();
        await tester.tap(ep1Toggle);
        await tester.pumpAndSettle();
        expect(played, isEmpty);
        expect(model.seasons[0].episodes[0].watched, isFalse);
        expect(model.seasons[0].allWatched, isFalse);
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

    for (final locale in const <Locale>[Locale('en'), Locale('fa')]) {
      testWidgets(
        'mark-season-watched icon button never overlaps season tabs at 390x800 (${locale.languageCode})',
        (tester) async {
          final model = SeriesViewModel(
            seasons: <SeriesSeason>[
              for (var s = 1; s <= 6; s++)
                SeriesSeason(
                  number: s,
                  title: locale.languageCode == 'fa'
                      ? 'فصل $s'
                      : 'Season $s',
                  episodes: <SeriesEpisode>[
                    SeriesEpisode(
                      season: s,
                      episode: 1,
                      title: 'S${s}E1 · Episode',
                      duration: const Duration(minutes: 42),
                      description: '',
                    ),
                  ],
                ),
            ],
          );
          addTearDown(model.dispose);
          await setLogicalSize(tester, const Size(390, 800));
          await tester.pumpWidget(
            MaterialApp(
              locale: locale,
              localizationsDelegates: AppStrings.localizationsDelegates,
              supportedLocales: AppStrings.supportedLocales,
              theme: AppTheme.dark(tv: false),
              home: SeriesDetailScreen(
                presentation: fixtureSeriesPresentation(),
                viewModel: model,
                onPlay: (_) {},
                onMarkSeasonWatched: (season) {
                  model.setSeasonWatched(season, !model.season!.allWatched);
                },
              ),
            ),
          );
          await tester.pumpAndSettle();

          final selectorFinder = find.byKey(
            const ValueKey<String>('season-selector'),
          );
          final buttonFinder = find.byKey(
            const ValueKey<String>('mark-season-watched'),
          );
          await _reveal(tester, selectorFinder);
          await tester.pumpAndSettle();

          expect(tester.takeException(), isNull);
          expect(find.text('علامت فصل به‌عنوان دیده‌شده'), findsNothing);
          expect(find.text('Mark Season as Watched'), findsNothing);

          final selectorRect = tester.getRect(selectorFinder);
          final buttonRect = tester.getRect(buttonFinder);
          expect(
            selectorRect.overlaps(buttonRect),
            isFalse,
            reason:
                'season selector $selectorRect overlapped button $buttonRect',
          );
          if (locale.languageCode == 'fa') {
            expect(
              buttonRect.right,
              lessThanOrEqualTo(selectorRect.left - RivuletSpacing.s8 + 0.01),
            );
          } else {
            expect(
              selectorRect.right,
              lessThanOrEqualTo(buttonRect.left - RivuletSpacing.s8 + 0.01),
            );
          }
          expect(buttonRect.width, lessThanOrEqualTo(56));
          expect(buttonRect.right, lessThanOrEqualTo(390));
          expect(buttonRect.left, greaterThanOrEqualTo(0));
        },
      );
    }

    testWidgets(
      'mediaActionsFor toggles Mark as Watched and Mark Unwatched via ProgressScope',
      (tester) async {
        final progress = FakeProgressRepository();
        const item = MediaItem(
          id: 'movie-1',
          title: 'Test Movie',
          kind: MediaKind.movie,
          duration: Duration(minutes: 100),
        );
        List<MediaContextAction>? actions;
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppStrings.localizationsDelegates,
            supportedLocales: AppStrings.supportedLocales,
            theme: AppTheme.dark(tv: false),
            home: ProgressScope(
              repository: progress,
              child: Builder(
                builder: (context) {
                  return TextButton(
                    onPressed: () async {
                      actions = await mediaActionsFor(
                        context,
                        item,
                        onDetails: (_) {},
                      );
                    },
                    child: const Text('load'),
                  );
                },
              ),
            ),
          ),
        );
        await tester.tap(find.text('load'));
        await tester.pumpAndSettle();
        final markAction = actions!.firstWhere(
          (a) => a.label == 'Mark as Watched',
        );
        markAction.onSelected();
        await tester.pumpAndSettle();
        expect((await progress.get(item.id))?.completed, isTrue);

        await tester.tap(find.text('load'));
        await tester.pumpAndSettle();
        final unmarkAction = actions!.firstWhere(
          (a) => a.label == 'Mark Unwatched',
        );
        unmarkAction.onSelected();
        await tester.pumpAndSettle();
        expect(await progress.get(item.id), isNull);
      },
    );

    testWidgets('SearchScreen invokes onPersonTap when a person result is tapped', (
      tester,
    ) async {
      UiPerson? tapped;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppStrings.localizationsDelegates,
          supportedLocales: AppStrings.supportedLocales,
          theme: AppTheme.dark(tv: false),
          home: SearchScreen(
            debounce: Duration.zero,
            source: (_, _) async => TitlePage(
              items: const <MediaItem>[],
              nextPage: null,
              metadata: const {},
            ),
            peopleSearch: (_, {cancel}) async => const <UiPerson>[
              UiPerson(id: 'nm1', name: 'Bryan Cranston', role: 'Actor'),
            ],
            onPersonTap: (p) => tapped = p,
            onItemTap: (_) {},
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), 'Bryan');
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Bryan Cranston'));
      await tester.pump();
      expect(tapped?.id, 'nm1');
    });
  });
}
