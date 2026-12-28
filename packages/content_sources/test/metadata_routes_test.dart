import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'metadata and scores fall back to direct and remember the working door',
    () async {
      final first = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final second = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var firstCalls = 0;
      final paths = <String>[];
      first.listen((r) {
        firstCalls++;
        r.response.statusCode = 503;
        r.response.close();
      });
      second.listen((r) {
        paths.add(r.uri.toString());
        r.response.headers.contentType = ContentType.json;
        r.response.write('{"ok":true}');
        r.response.close();
      });
      final table = RouteTable()
        ..define(metaTarget, [
          'http://127.0.0.1:${first.port}$cataloguePath',
          'http://127.0.0.1:${second.port}$cataloguePath',
        ]);
      final http = ProviderHttp(null, BackupRouter(proxyUriOf: (_) => null));
      final routes = MetadataRoutes(
        table,
        http,
        scheduler: ResilientHttpScheduler.metadata(sleep: (_) async {}),
      );
      try {
        expect(
          await routes.getJson(
            Uri.parse('$builtInMetaRoute/movie/1?language=en-US'),
          ),
          {'ok': true},
        );
        expect(
          await routes.getJson(Uri.parse('$builtInMetaRoute/omdb/?i=tt1')),
          {'ok': true},
        );
        expect(
          await routes.getJson(
            Uri.parse('https://meta.genotv.net/api/search?q=one'),
          ),
          {'ok': true},
        );
        // Bounded retry on first door: strictly 4 attempts (1 + 3 retries) on
        // the first call, then remembered second door serves subsequent calls.
        expect(firstCalls, 4);
        expect(paths, [
          '$cataloguePath/movie/1?language=en-US',
          '$cataloguePath/omdb/?i=tt1',
          '/api/search?q=one',
        ]);
      } finally {
        http.close();
        await first.close(force: true);
        await second.close(force: true);
      }
    },
  );

  test(
    'transient HTTP 503 on discover and genres recovers within <= 2 retries and populates tiles',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      var discoverHits = 0;
      var genreHits = 0;
      server.listen((r) async {
        if (r.uri.path.endsWith('/discover/movie')) {
          discoverHits++;
          if (discoverHits <= 2) {
            r.response
              ..statusCode = 503
              ..headers.set('Retry-After', '1');
            await r.response.close();
            return;
          }
          r.response.headers.contentType = ContentType.json;
          r.response.write(
            jsonEncode({
              'page': 1,
              'total_pages': 1,
              'results': [
                {'id': 27205, 'title': 'Inception'},
              ],
            }),
          );
          await r.response.close();
          return;
        }
        if (r.uri.path.endsWith('/genre/movie/list')) {
          genreHits++;
          if (genreHits == 1) {
            r.response.statusCode = 503;
            await r.response.close();
            return;
          }
          r.response.headers.contentType = ContentType.json;
          r.response.write(
            jsonEncode({
              'genres': [
                {'id': 28, 'name': 'Action'},
              ],
            }),
          );
          await r.response.close();
          return;
        }
        r.response.statusCode = 404;
        await r.response.close();
      });

      var now = DateTime.utc(2026, 12, 16, 12);
      final table = RouteTable(now: () => now)
        ..define(metaTarget, ['http://127.0.0.1:${server.port}$cataloguePath']);
      final http = ProviderHttp(null, BackupRouter(proxyUriOf: (_) => null));
      addTearDown(http.close);
      final delays = <Duration>[];
      final routes = MetadataRoutes(
        table,
        http,
        scheduler: ResilientHttpScheduler.metadata(
          now: () => now,
          sleep: (d) async {
            delays.add(d);
            now = now.add(d);
          },
        ),
      );
      final client = TmdbClient(
        http: http,
        fetchJson: routes.getJson,
        clock: () => now,
      );

      final page = await client.titlePage(isTv: false, page: 1);
      expect(page.items.map((t) => t.title), ['Inception']);
      expect(discoverHits, 3);
      expect(delays.first, const Duration(seconds: 1));

      final genres = await client.genres(isTv: false);
      expect(genres.map((g) => g.name), ['Action']);
      expect(genreHits, 2);

      // Genres cached for 24h: repeated call inside 24h makes 0 network hits.
      now = now.add(const Duration(hours: 23));
      expect((await client.genres(isTv: false)).map((g) => g.name), ['Action']);
      expect(genreHits, 2);
    },
  );

  test(
    'persistent 503 stops after 3 attempts, never caches empty genres, opens circuit, and recovers on half-open probe',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      var healthy = false;
      var hits = 0;
      server.listen((r) async {
        hits++;
        if (!healthy) {
          r.response.statusCode = 503;
          await r.response.close();
          return;
        }
        r.response.headers.contentType = ContentType.json;
        r.response.write(
          jsonEncode({
            'genres': [
              {'id': 18, 'name': 'Drama'},
            ],
          }),
        );
        await r.response.close();
      });

      var now = DateTime.utc(2026, 12, 16, 12);
      final route = 'http://127.0.0.1:${server.port}$cataloguePath';
      // Circuit breaking applies only to multi-route targets (single-route
      // tables like img.genotv.net never black out). Add a second route whose
      // circuit is already open so this test exercises primary circuit opening
      // and half-open probe recovery cleanly.
      const backupRoute = 'http://127.0.0.1:1$cataloguePath';
      final table = RouteTable(now: () => now)
        ..define(metaTarget, [route, backupRoute])
        ..record(metaTarget, backupRoute, RouteResult.noAnswer);
      final http = ProviderHttp(null, BackupRouter(proxyUriOf: (_) => null));
      addTearDown(http.close);
      final routes = MetadataRoutes(
        table,
        http,
        scheduler: ResilientHttpScheduler.metadata(
          now: () => now,
          sleep: (_) async {},
        ),
      );
      final client = TmdbClient(
        http: http,
        fetchJson: routes.getJson,
        clock: () => now,
      );

      // 3 consecutive failed operations (each strictly 4 attempts = 12 hits)
      // open the circuit; empty genres are never cached.
      for (var op = 1; op <= 3; op++) {
        await expectLater(
          client.genres(isTv: false),
          throwsA(isA<ContentSourceFailure>()),
        );
        expect(hits, op * 4);
      }
      expect(table.circuitStateOf(metaTarget, route), RouteCircuitState.open);

      // During 30s cooldown, circuit short-circuits with 0 network calls.
      await expectLater(
        client.genres(isTv: false),
        throwsA(isA<ContentSourceFailure>()),
      );
      expect(hits, 12);

      // After 30s cooldown, server is healthy -> 1 half-open probe restores
      // the primary route and populates genres.
      healthy = true;
      now = now.add(const Duration(seconds: 30));
      final genres = await client.genres(isTv: false);
      expect(genres.map((g) => g.name), ['Drama']);
      expect(hits, 13);
      expect(table.circuitStateOf(metaTarget, route), RouteCircuitState.closed);
    },
  );

  test(
    'discover and trending fall back to stale cache on 503 after TTL expiry',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      var now = DateTime.utc(2026, 12, 16, 12);
      var fail = false;
      var calls = 0;
      server.listen((r) async {
        calls++;
        if (fail) {
          r.response.statusCode = 503;
          await r.response.close();
          return;
        }
        r.response.headers.contentType = ContentType.json;
        r.response.write(
          jsonEncode({
            'page': 1,
            'total_pages': 1,
            'results': [
              {'id': 42, 'title': 'Cached Hit'},
            ],
          }),
        );
        await r.response.close();
      });

      final route = 'http://127.0.0.1:${server.port}$cataloguePath';
      final table = RouteTable(now: () => now)..define(metaTarget, [route]);
      final http = ProviderHttp(null, BackupRouter(proxyUriOf: (_) => null));
      addTearDown(http.close);
      final routes = MetadataRoutes(
        table,
        http,
        scheduler: ResilientHttpScheduler.metadata(
          now: () => now,
          sleep: (_) async {},
        ),
      );
      final client = TmdbClient(
        http: http,
        clock: () => now,
        fetchJson: routes.getJson,
      );

      final first = await client.trending(isTv: false);
      expect(first.single.title, 'Cached Hit');
      expect(calls, 1);

      // Advance past 10m short TTL and fail with persistent 503.
      now = now.add(const Duration(minutes: 15));
      fail = true;
      final fallback = await client.trending(isTv: false);
      expect(fallback.single.title, 'Cached Hit');
      // Strictly 4 bounded attempts (1 initial + 3 retries) before SWR fallback.
      expect(calls, 5);
    },
  );

  test('Playtorrio title resolution uses the shared metadata route', () async {
    final seen = <Uri>[];
    TmdbHelper.metadataGet = (uri) async {
      seen.add(uri);
      return {
        'media': [
          {'tmdb_id': 42, 'imdb_id': 'tt999999999'},
        ],
      };
    };
    try {
      expect(
        await TmdbHelper.resolveTmdbId(
          imdbId: 'tt999999999',
          title: 'synthetic',
          type: 'movie',
        ),
        42,
      );
      expect(seen.single.host, 'meta.genotv.net');
      expect(seen.single.path, '/api/search');
      expect(seen.single.queryParameters, {
        'q': 'tt999999999',
        'mode': 'full',
        'type': 'movie',
      });
    } finally {
      TmdbHelper.metadataGet = null;
    }
  });

  test('T03: genoImageUri normalizes all 5 artwork roles strictly to img.genotv.net', () {
    expect(
      genoImageUri('https://image.tmdb.org/t/p/w500/p.jpg', TmdbImageSize.card)
          .toString(),
      'https://img.genotv.net/t/p/w342/p.jpg',
    );
    expect(
      genoImageUri('https://img.old.example/t/p/original/b.jpg', TmdbImageSize.backdrop)
          .toString(),
      'https://img.genotv.net/t/p/w1280/b.jpg',
    );
    expect(
      genoImageUri('/s.jpg', TmdbImageSize.still).toString(),
      'https://img.genotv.net/t/p/w300/s.jpg',
    );
    expect(
      genoImageUri('prof.jpg', TmdbImageSize.profile).toString(),
      'https://img.genotv.net/t/p/w185/prof.jpg',
    );
    expect(
      genoImageUri('/t/p/original/logo.png', TmdbImageSize.logo).toString(),
      'https://img.genotv.net/t/p/w500/logo.png',
    );
  });

  test('S45: MetadataRoutes.getJsonConditional emits If-None-Match and handles 304', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final seenIfNoneMatch = <String?>[];
    server.listen((req) async {
      final inm = req.headers.value(HttpHeaders.ifNoneMatchHeader);
      seenIfNoneMatch.add(inm);
      if (inm == 'W/"rev-1"') {
        req.response
          ..statusCode = HttpStatus.notModified
          ..headers.set(HttpHeaders.etagHeader, 'W/"rev-1"');
        await req.response.close();
        return;
      }
      req.response
        ..headers.contentType = ContentType.json
        ..headers.set(HttpHeaders.etagHeader, 'W/"rev-1"')
        ..write('{"ok":true}');
      await req.response.close();
    });
    final table = RouteTable()
      ..define(metaTarget, ['http://127.0.0.1:${server.port}$cataloguePath']);
    final http = ProviderHttp(null, BackupRouter(proxyUriOf: (_) => null));
    addTearDown(http.close);
    final routes = MetadataRoutes(table, http);
    addTearDown(routes.close);

    final first = await routes.getJsonConditional(
      Uri.parse('$builtInMetaRoute/discover/movie?page=1'),
    );
    expect(first.notModified, isFalse);
    expect(first.etag, 'W/"rev-1"');
    expect(first.json, {'ok': true});

    final second = await routes.getJsonConditional(
      Uri.parse('$builtInMetaRoute/discover/movie?page=1'),
      ifNoneMatch: first.etag,
    );
    expect(second.notModified, isTrue);
    expect(second.json, isNull);
    expect(second.etag, 'W/"rev-1"');
    expect(seenIfNoneMatch, [null, 'W/"rev-1"']);
  });

  test(
    'getJsonConditional decodes >= 40 KB payload with active RequestCancelToken without isolate capture error',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final largePayload = jsonEncode({
        'id': 1101383,
        'title': 'Large Detail Payload',
        'padding': 'x' * (48 * 1024),
      });
      expect(largePayload.length, greaterThanOrEqualTo(40 * 1024));
      server.listen((req) async {
        req.response
          ..headers.contentType = ContentType.json
          ..headers.set(HttpHeaders.etagHeader, 'W/"large-1"')
          ..write(largePayload);
        await req.response.close();
      });

      final table = RouteTable()
        ..define(metaTarget, ['http://127.0.0.1:${server.port}$cataloguePath']);
      final http = ProviderHttp(null, BackupRouter(proxyUriOf: (_) => null));
      addTearDown(http.close);
      final routes = MetadataRoutes(table, http);
      addTearDown(routes.close);

      final cancel = RequestCancelToken();
      final response = await routes.getJsonConditional(
        Uri.parse('$builtInMetaRoute/movie/1101383?language=en-US'),
        cancel: cancel,
      );

      expect(response.notModified, isFalse);
      expect(response.etag, 'W/"large-1"');
      final map = response.json! as Map;
      expect(map['id'], 1101383);
      expect((map['padding'] as String).length, 48 * 1024);
    },
  );

  test(
    'HTTP 501 from /api/collection/{id} fails fast without retries or tripping route failure',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var hits = 0;
      server.listen((req) async {
        hits++;
        req.response.statusCode = HttpStatus.notImplemented;
        await req.response.close();
      });

      final route = 'http://127.0.0.1:${server.port}$cataloguePath';
      final table = RouteTable()..define(metaTarget, [route]);
      final http = ProviderHttp(null, BackupRouter(proxyUriOf: (_) => null));
      addTearDown(http.close);
      final routes = MetadataRoutes(
        table,
        http,
        scheduler: ResilientHttpScheduler.metadata(sleep: (_) async {}),
      );
      addTearDown(routes.close);
      final client = TmdbClient(
        http: http,
        baseUrl: Uri.parse(route),
        fetchJson: routes.getJson,
      );
      addTearDown(client.close);

      final result = await client.collection(2344);
      expect(result, isNull);
      expect(hits, 1);
      expect(table.failuresInRow(metaTarget, route), 0);
      expect(table.circuitStateOf(metaTarget, route), RouteCircuitState.closed);
    },
  );

  test(
    'hedged GenoMeta failover tries backup route within the same search call when primary stalls',
    () async {
      final primary = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final backup = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final held = <Completer<void>>[];
      addTearDown(() async {
        for (final c in held) {
          if (!c.isCompleted) c.complete();
        }
        await primary.close(force: true);
        await backup.close(force: true);
      });

      var primaryHits = 0;
      var backupHits = 0;
      primary.listen((req) async {
        primaryHits++;
        // Stall primary beyond hedgeDelay.
        final c = Completer<void>();
        held.add(c);
        await c.future;
        await req.response.close().catchError((Object _) {});
      });
      backup.listen((req) async {
        backupHits++;
        req.response.headers.contentType = ContentType.json;
        req.response.write('{"media":[{"tmdb_id":7,"title":"Ray Gunn"}]}');
        await req.response.close();
      });

      final table = RouteTable()
        ..define(metaTarget, [
          'http://127.0.0.1:${primary.port}$cataloguePath',
          'http://127.0.0.1:${backup.port}$cataloguePath',
        ]);
      final http = ProviderHttp(null, BackupRouter(proxyUriOf: (_) => null));
      addTearDown(http.close);
      final routes = MetadataRoutes(
        table,
        http,
        hedgeDelay: const Duration(milliseconds: 100),
      );
      addTearDown(routes.close);

      final watch = Stopwatch()..start();
      final result = await routes.getJson(
        Uri.parse('https://meta.genotv.net/api/search?q=ray+gunn'),
      );
      watch.stop();

      expect(result, {
        'media': [
          {'tmdb_id': 7, 'title': 'Ray Gunn'},
        ],
      });
      expect(primaryHits, 1);
      expect(backupHits, 1);
      // Must settle rapidly via backup route rather than timing out at 12s.
      expect(watch.elapsedMilliseconds, lessThan(2000));
      expect(
        table.stateOf(
          metaTarget,
          'http://127.0.0.1:${backup.port}$cataloguePath',
        ).result,
        RouteResult.working,
      );
    },
  );
}
