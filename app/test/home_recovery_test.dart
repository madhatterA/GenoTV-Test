import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:contracts/fakes.dart';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/catalogue_views.dart';

void main() {
  testWidgets('home recovers by itself once the network is back', (
    tester,
  ) async {
    HttpOverrides.global = null;
    await tester.runAsync(() async {
      var up = false;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        if (up) {
          request.response.write('{"page":1,"total_pages":1,"results":[]}');
        } else {
          request.response.statusCode = 503;
        }
        await request.response.close();
      });
      final dir = await Directory.systemTemp.createTemp('home-recovery');
      addTearDown(() => dir.delete(recursive: true));
      final http = ProviderHttp();
      addTearDown(http.close);
      final catalogue = TmdbCatalogue(
        client: TmdbClient(
          http: http,
          baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
        ),
        omdb: OmdbRatings(http: http, logger: MemoryLogger()),
      );
      addTearDown(catalogue.dispose);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: TmdbHomeView(
            catalogue: catalogue,
            favourites: FakeFavouritesRepository(),
            progress: FakeProgressRepository(),
            onItemTap: (_, _) {},
            retryDelay: const Duration(milliseconds: 100),
          ),
        ),
      );
      Future<void> settle(bool Function() done) async {
        for (var i = 0; i < 100 && !done(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump();
        }
      }

      await settle(() => find.byType(ErrorView).evaluate().isNotEmpty);
      expect(find.byType(ErrorView), findsOneWidget);
      up = true;
      await settle(() => find.byType(HomeScreen).evaluate().isNotEmpty);
      expect(find.byType(HomeScreen), findsOneWidget);
      expect(find.byType(ErrorView), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      http.close();
      await server.close(force: true);
    });
  });

  testWidgets('home shows its rows from the saved answers after a restart with the network down', (
    tester,
  ) async {
    HttpOverrides.global = null;
    await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final tv = request.uri.path.contains('/tv/');
        request.response.write(
          tv
              ? '{"page":1,"total_pages":1,"results":[{"id":2,"name":"Saved Show","first_air_date":"2021-01-01"}]}'
              : '{"page":1,"total_pages":1,"results":[{"id":1,"title":"Saved Movie","release_date":"2020-01-01"}]}',
        );
        await request.response.close();
      });
      final base = Uri.parse('http://127.0.0.1:${server.port}');
      final dir = await Directory.systemTemp.createTemp('home-saved');
      addTearDown(() => dir.delete(recursive: true));
      final http = ProviderHttp();
      addTearDown(http.close);
      TmdbCatalogue launch() => TmdbCatalogue(
        client: TmdbClient(
          http: http,
          baseUrl: base,
          disk: JsonDiskCache(dir, MemoryLogger(), maxBytes: 1 << 20),
        ),
        omdb: OmdbRatings(http: http, logger: MemoryLogger()),
      );
      // First launch: the rows load and are saved by the client.
      final first = launch();
      await first.browse(const BrowseQuery(kind: MediaKind.movie, sort: 'trending', limit: 20));
      await first.browse(const BrowseQuery(kind: MediaKind.episode, sort: 'trending', limit: 20));
      await server.close(force: true);

      // Restart, network down, no home_snapshot.json: Home still has both rows.
      final catalogue = launch();
      addTearDown(catalogue.dispose);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: TmdbHomeView(
            catalogue: catalogue,
            favourites: FakeFavouritesRepository(),
            progress: FakeProgressRepository(),
            onItemTap: (_, _) {},
          ),
        ),
      );
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await tester.pump();
        final home = find.byType(HomeScreen).evaluate();
        if (home.isNotEmpty &&
            tester
                    .widget<HomeScreen>(find.byType(HomeScreen))
                    .viewModel
                    .rows
                    .length >=
                2) {
          break;
        }
      }
      final rows = tester.widget<HomeScreen>(find.byType(HomeScreen)).viewModel.rows;
      expect(rows.map((r) => r.title), containsAll(['Trending Movies', 'Trending Shows']));
      expect(rows.expand((r) => r.items).map((i) => i.title), containsAll(['Saved Movie', 'Saved Show']));
      expect(find.byType(ErrorView), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
