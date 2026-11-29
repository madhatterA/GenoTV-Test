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
      final table = RouteTable()
        ..define(metaTarget, [
          'http://127.0.0.1:${bad.port}/3',
          'http://127.0.0.1:${good.port}/3',
        ]);
      final http = ProviderHttp(null, BackupRouter(proxyUriOf: (_) => null));
      try {
        final routes = MetadataRoutes(table, http);
        await routes.getJson(Uri.parse('https://meta.genotv.net/3/movie/1'));
        await routes.getJson(Uri.parse('https://meta.genotv.net/omdb/?i=tt1'));
        c.check(
          rejected == 1 && paths.join(',') == '/3/movie/1,/omdb/',
          'metadata or score fallback failed',
        );
        return 'both requests used the working server route';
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
    action: 'Load two pictures from local fixtures',
    expectation: 'The failed route is skipped for the second picture',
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
      final table = RouteTable()
        ..define(imgTarget, [
          'http://127.0.0.1:${bad.port}',
          'http://127.0.0.1:${good.port}',
        ]);
      final client = HttpClient();
      try {
        await RoutedNetworkImage.fetchTmdb(
          client,
          '/t/p/w92/a.jpg',
          table: table,
        );
        await RoutedNetworkImage.fetchTmdb(
          client,
          '/t/p/w92/b.jpg',
          table: table,
        );
        c.check(
          rejected == 1 && received == 2,
          'picture route was not remembered',
        );
        return 'both pictures used the working route';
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
