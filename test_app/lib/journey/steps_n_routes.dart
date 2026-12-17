import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:contracts/contracts.dart';
import 'package:ui/src/components/routed_network_image.dart';

import 'journey_core.dart';

class _RouteTestSource implements SourceProvider {
  _RouteTestSource(this.id, this.title);
  @override
  final String id;
  final String title;
  @override
  String get displayName => id;
  @override
  Future<MediaPage> browse(BrowseQuery query) async => MediaPage(
    items: [MediaItem(id: id, title: title, kind: MediaKind.movie)],
    hasMore: false,
  );
  @override
  Future<MediaPage> search(String query, {int limit = 50}) =>
      browse(const BrowseQuery());
  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async => [];
  @override
  Future<void> dispose() async {}
}

StepList stepsN() => [
  JourneyStep(
    id: 'N1',
    section: 'N',
    title: 'Database and score route fallback',
    action: 'Use two local server fixtures',
    expectation: 'The second route supplies metadata and scores',
    run: (c) async {
      final bad = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final good = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var rejected = 0;
      final paths = <String>[];
      bad.listen((r) {
        rejected++;
        r.response.statusCode = 503;
        r.response.close();
      });
      good.listen((r) {
        paths.add(r.uri.path);
        r.response.headers.contentType = ContentType.json;
        r.response.write('{"ok":true}');
        r.response.close();
      });
      final badRoute = 'http://127.0.0.1:${bad.port}/3';
      final goodRoute = 'http://127.0.0.1:${good.port}/3';
      final table = RouteTable()
        ..define(metaTarget, [badRoute, goodRoute])
        ..confirm(metaTarget, badRoute);
      final http = ProviderHttp(null, BackupRouter(proxyUriOf: (_) => null));
      try {
        final routes = MetadataRoutes(
          table,
          http,
          retryPolicy: BoundedRetryPolicy(maxRetries: 0),
        );
        final expectedPaths = <String>[];
        for (var i = 1; i <= table.failureThreshold; i++) {
          await routes.getJson(Uri.parse('https://meta.genotv.net/3/movie/$i'));
          expectedPaths.add('/3/movie/$i');
        }
        c.check(
          rejected == table.failureThreshold &&
              table.circuitStateOf(metaTarget, badRoute) ==
                  RouteCircuitState.open,
          'bad metadata route did not trip after ${table.failureThreshold} failures (rejected=$rejected, circuit=${table.circuitStateOf(metaTarget, badRoute).name})',
        );
        await routes.getJson(Uri.parse('https://meta.genotv.net/omdb/?i=tt1'));
        expectedPaths.add('/omdb/');
        c.check(
          rejected == table.failureThreshold &&
              paths.join(',') == expectedPaths.join(','),
          'tripped metadata route was not skipped or score fallback failed (rejected=$rejected, paths=${paths.join(',')})',
        );
        return 'tripped after ${table.failureThreshold} failures; subsequent score request skipped bad route';
      } finally {
        http.close();
        await bad.close(force: true);
        await good.close(force: true);
      }
    },
  ),
  JourneyStep(
    id: 'N2',
    section: 'N',
    title: 'Picture route fallback',
    action: 'Load pictures through a failing primary route and a working backup',
    expectation: 'Circuit opens at failureThreshold and subsequent picture skips the bad route',
    run: (c) async {
      final bad = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final good = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var rejected = 0;
      var received = 0;
      bad.listen((r) {
        rejected++;
        r.response.statusCode = 503;
        r.response.close();
      });
      good.listen((r) {
        received++;
        r.response.headers.contentType = ContentType('image', 'jpeg');
        r.response.add([1, 2, 3]);
        r.response.close();
      });
      final badRoute = 'http://127.0.0.1:${bad.port}';
      final goodRoute = 'http://127.0.0.1:${good.port}';
      final table = RouteTable()
        ..define(imgTarget, [badRoute, goodRoute])
        ..confirm(imgTarget, badRoute);
      final policy = BoundedRetryPolicy(maxRetries: 0);
      final client = HttpClient();
      try {
        for (var i = 0; i < table.failureThreshold; i++) {
          await RoutedNetworkImage.fetchTmdb(
            client,
            '/t/p/w92/trip_$i.jpg',
            table: table,
            policy: policy,
          );
        }
        c.check(
          rejected == table.failureThreshold &&
              table.circuitStateOf(imgTarget, badRoute) ==
                  RouteCircuitState.open,
          'bad picture route did not trip after ${table.failureThreshold} failures (rejected=$rejected, circuit=${table.circuitStateOf(imgTarget, badRoute).name})',
        );
        await RoutedNetworkImage.fetchTmdb(
          client,
          '/t/p/w92/after_trip.jpg',
          table: table,
          policy: policy,
        );
        c.check(
          rejected == table.failureThreshold &&
              received == table.failureThreshold + 1,
          'tripped picture route was not skipped (rejected=$rejected, received=$received)',
        );
        return 'tripped after ${table.failureThreshold} failures; subsequent picture skipped bad route';
      } finally {
        client.close(force: true);
        await bad.close(force: true);
        await good.close(force: true);
      }
    },
  ),
  JourneyStep(
    id: 'N3',
    section: 'N',
    title: 'Provider and video routing',
    action: 'Inspect the production route rules',
    expectation: 'Provider proxy is current; video stays direct',
    run: (c) async {
      c.check(
        builtInBackupProxy.host == 'proxy.genotv.net',
        'old provider proxy is still configured',
      );
      c.check(
        isMediaRequest(Uri.parse('https://example.com/movie.mkv'), const {}),
        'video was not recognized',
      );
      c.check(
        metadataRoutes(null).length == 2 &&
            imageRoutes.length == 1 &&
            Uri.parse(imageRoutes.single).host == 'img.genotv.net',
        'catalogue or artwork routing left the approved first-party host',
      );
      return 'current provider proxy and direct-video rule';
    },
  ),
  JourneyStep(
    id: 'N4',
    section: 'N',
    title: 'Offline catalogue and recovery',
    action: 'Simulate unavailable and restored metadata routes',
    expectation: 'Saved titles remain available and the catalogue recovers',
    run: (c) async {
      final catalogue = FallbackCatalogue(
        sources: [
          _RouteTestSource('tmdb', 'Saved title'),
          _RouteTestSource('fallback', 'Fallback'),
        ],
        externalRouteChecks: true,
      );
      try {
        catalogue.databaseReachable(false);
        final cached = await catalogue.browse(const BrowseQuery());
        c.check(
          catalogue.limited && cached.items.single.title == 'Saved title',
          'offline saved titles unavailable',
        );
        catalogue.databaseReachable(true);
        c.check(
          !catalogue.limited && catalogue.activeId == 'tmdb',
          'metadata route did not recover',
        );
        return 'saved title available offline; primary route restored';
      } finally {
        await catalogue.dispose();
      }
    },
  ),
];
