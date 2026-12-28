import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:core/core.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

// 1x1 PNG.
final Uint8List _png = Uint8List.fromList(const <int>[
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
  0x00,
  0x00,
  0x00,
  0x0d,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x01,
  0x08,
  0x06,
  0x00,
  0x00,
  0x00,
  0x1f,
  0x15,
  0xc4,
  0x89,
  0x00,
  0x00,
  0x00,
  0x0d,
  0x49,
  0x44,
  0x41,
  0x54,
  0x78,
  0x9c,
  0x63,
  0xf8,
  0xcf,
  0xc0,
  0xf0,
  0x1f,
  0x00,
  0x05,
  0x00,
  0x01,
  0xff,
  0x89,
  0x99,
  0x3d,
  0x1d,
  0x00,
  0x00,
  0x00,
  0x00,
  0x49,
  0x45,
  0x4e,
  0x44,
  0xae,
  0x42,
  0x60,
  0x82,
]);

void main() {
  testWidgets(
    'parallel hero and poster release stalled body slots before fallback',
    (tester) async {
      HttpOverrides.global = null;
      await tester.runAsync(() async {
        final original = RoutedNetworkImage.fetchTimeout;
        RoutedNetworkImage.fetchTimeout = const Duration(milliseconds: 250);
        final bad = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final good = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final client = HttpClient()..maxConnectionsPerHost = 2;
        final first = 'http://127.0.0.1:${bad.port}';
        final second = 'http://127.0.0.1:${good.port}';
        final table = RouteTable()..define(imgTarget, [first, second]);
        addTearDown(() async {
          RoutedNetworkImage.fetchTimeout = original;
          client.close(force: true);
          await bad.close(force: true);
          await good.close(force: true);
        });
        var blocked = 0;
        bad.listen((r) async {
          if (r.uri.path == '/probe') {
            r.response.write('ok');
            await r.response.close();
            return;
          }
          blocked++;
          r.response.headers.contentType = ContentType('image', 'png');
          r.response.contentLength = _png.length;
          r.response.add(_png.sublist(0, 8));
          await r.response.flush();
        });
        good.listen((r) async {
          r.response.headers.contentType = ContentType('image', 'png');
          r.response.add(_png);
          await r.response.close();
        });
        final got = await Future.wait([
          for (final name in ['hero', 'poster'])
            RoutedNetworkImage.fetchTmdb(
              client,
              '/t/p/w500/$name.png',
              table: table,
              scheduler: ResilientHttpScheduler.images(
                maxConcurrentPerHost: 2,
                sleep: (_) async {},
              ),
              policy: BoundedRetryPolicy(
                maxRetries: 2,
                attemptTimeout: const Duration(milliseconds: 250),
                wallTimeout: const Duration(seconds: 4),
                baseDelay: Duration.zero,
              ),
            ),
        ]).timeout(const Duration(seconds: 5));
        expect(blocked, 6);
        expect(got, everyElement(orderedEquals(_png)));
        expect(table.failuresInRow(imgTarget, first), 2);
        expect(table.stateOf(imgTarget, second).result, RouteResult.working);
        final response = await client
            .getUrl(Uri.parse('$first/probe'))
            .then((r) => r.close())
            .timeout(const Duration(seconds: 1));
        await response.drain<void>();
        table.define(imgTarget, [first]);
        await expectLater(
          RoutedNetworkImage.fetchTmdb(
            client,
            '/t/p/w500/all.png',
            table: table,
            scheduler: ResilientHttpScheduler.images(
              maxConcurrentPerHost: 2,
              sleep: (_) async {},
            ),
            policy: BoundedRetryPolicy(
              maxRetries: 2,
              attemptTimeout: const Duration(milliseconds: 250),
              wallTimeout: const Duration(seconds: 4),
              baseDelay: Duration.zero,
            ),
          ),
          throwsA(isA<TimeoutException>()),
        );
      });
    },
  );
  connectionCapTest();
  // The first response stalls mid-body forever; the image must retry and load.
  testWidgets('a stalled artwork response is retried, never hangs', (
    tester,
  ) async {
    HttpOverrides.global = null; // flutter_test stubs every request with 400
    await tester.runAsync(() async {
      final saved = RoutedNetworkImage.fetchTimeout;
      RoutedNetworkImage.fetchTimeout = const Duration(milliseconds: 300);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        RoutedNetworkImage.fetchTimeout = saved;
        await server.close(force: true);
      });
      var hits = 0;
      server.listen((request) async {
        hits++;
        request.response.contentLength = _png.length;
        if (hits == 1) {
          request.response.add(_png.sublist(0, 10));
          await request.response.flush(); // then never finishes
          return;
        }
        request.response.add(_png);
        await request.response.close();
      });
      final done = Completer<void>();
      final stream = RoutedNetworkImage('http://127.0.0.1:${server.port}/a.png')
          .resolve(ImageConfiguration.empty);
      stream.addListener(
        ImageStreamListener(
          (_, _) => done.isCompleted ? null : done.complete(),
          onError: (e, _) => done.completeError(e),
        ),
      );
      await done.future.timeout(const Duration(seconds: 10));
      expect(hits, 2);
    });
  });

  // Several pictures load at once and two of them stall: replacing the dead
  // pool must not close the fresh pool again and fail every other picture
  // ("Client is closed").
  testWidgets('concurrent artwork loads survive a stalled pool', (
    tester,
  ) async {
    HttpOverrides.global = null;
    await tester.runAsync(() async {
      final saved = RoutedNetworkImage.fetchTimeout;
      RoutedNetworkImage.fetchTimeout = const Duration(milliseconds: 300);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        RoutedNetworkImage.fetchTimeout = saved;
        await server.close(force: true);
      });
      var hits = 0;
      server.listen((request) async {
        hits++;
        request.response.contentLength = _png.length;
        if (hits <= 2) {
          request.response.add(_png.sublist(0, 10));
          await request.response.flush();
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
        request.response.add(_png);
        await request.response.close();
      });
      final loads = <Future<void>>[];
      for (var i = 0; i < 6; i++) {
        final done = Completer<void>();
        RoutedNetworkImage('http://127.0.0.1:${server.port}/c$i.png')
            .resolve(ImageConfiguration.empty)
            .addListener(
              ImageStreamListener(
                (_, _) => done.isCompleted ? null : done.complete(),
                onError: (e, _) => done.completeError(e),
              ),
            );
        loads.add(done.future);
      }
      await Future.wait(loads).timeout(const Duration(seconds: 15));
    });
  });

  testWidgets(
    'P07: 60 simultaneous posters behind 6-slot bulkhead complete with 0 queue-starvation timeouts',
    (tester) async {
      HttpOverrides.global = null;
      await tester.runAsync(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final client = RoutedNetworkImage.newClient();
        final table = RouteTable()
          ..define(imgTarget, ['http://127.0.0.1:${server.port}']);
        final scheduler = ResilientHttpScheduler.images(
          maxConcurrentPerHost: 6,
        );
        addTearDown(() async {
          client.close(force: true);
          await server.close(force: true);
        });

        var inFlight = 0;
        var maxInFlight = 0;
        var served = 0;
        server.listen((request) async {
          inFlight++;
          if (inFlight > maxInFlight) maxInFlight = inFlight;
          await Future<void>.delayed(const Duration(milliseconds: 120));
          request.response.headers.contentType = ContentType('image', 'png');
          request.response.add(_png);
          await request.response.close();
          inFlight--;
          served++;
        });

        // 60 posters / 6 slots * 120ms = 1.2s total wall across queue, which
        // would time out under a 500ms pre-bulkhead timer, but succeeds with
        // zero timeouts because the bulkhead permit is acquired first.
        final policy = BoundedRetryPolicy(
          maxRetries: 0,
          attemptTimeout: const Duration(milliseconds: 500),
          wallTimeout: const Duration(seconds: 2),
        );
        final results = await Future.wait([
          for (var i = 0; i < 60; i++)
            RoutedNetworkImage.fetchTmdb(
              client,
              '/t/p/w342/poster_$i.png',
              table: table,
              scheduler: scheduler,
              policy: policy,
            ),
        ]).timeout(const Duration(seconds: 10));

        expect(results, hasLength(60));
        expect(results, everyElement(orderedEquals(_png)));
        expect(served, 60);
        expect(maxInFlight, lessThanOrEqualTo(6));
      });
    },
  );

  testWidgets(
    'P07: transient 503 retries and succeeds; persistent 503 caps at 3 attempts, opens circuit after 3 ops, and recovers via half-open probe',
    (tester) async {
      HttpOverrides.global = null;
      await tester.runAsync(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final backup = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final client = RoutedNetworkImage.newClient();
        var clock = DateTime.utc(2026, 1, 1, 12);
        // Circuit breaking applies only when a fallback route exists (single-
        // route tables like img.genotv.net never black out).
        final table = RouteTable(
          now: () => clock,
          failureThreshold: 3,
          baseCooldown: const Duration(seconds: 30),
        )..define(imgTarget, [
            'http://127.0.0.1:${server.port}',
            'http://127.0.0.1:${backup.port}',
          ]);
        final scheduler = ResilientHttpScheduler.images(
          now: () => clock,
          sleep: (_) async {},
        );
        final policy = BoundedRetryPolicy(
          maxRetries: 2,
          attemptTimeout: const Duration(seconds: 2),
          wallTimeout: const Duration(seconds: 10),
          baseDelay: Duration.zero,
        );
        addTearDown(() async {
          client.close(force: true);
          await server.close(force: true);
          await backup.close(force: true);
        });
        backup.listen((request) async {
          request.response.statusCode = HttpStatus.serviceUnavailable;
          await request.response.close();
        });

        var transientHits = 0;
        var persistentHits = 0;
        var recoverMode = false;
        server.listen((request) async {
          if (request.uri.path.contains('transient')) {
            transientHits++;
            if (transientHits == 1) {
              request.response.statusCode = HttpStatus.serviceUnavailable;
              await request.response.close();
              return;
            }
            request.response.headers.contentType = ContentType('image', 'png');
            request.response.add(_png);
            await request.response.close();
            return;
          }
          persistentHits++;
          if (recoverMode) {
            request.response.headers.contentType = ContentType('image', 'png');
            request.response.add(_png);
            await request.response.close();
            return;
          }
          request.response.statusCode = HttpStatus.serviceUnavailable;
          await request.response.close();
        });

        // 1. Transient 503 succeeds on retry.
        final ok = await RoutedNetworkImage.fetchTmdb(
          client,
          '/t/p/w342/transient.png',
          table: table,
          scheduler: scheduler,
          policy: policy,
        );
        expect(ok, orderedEquals(_png));
        expect(transientHits, 2);

        // 2. Persistent 503 caps at strictly 3 attempts per op and opens circuit after 3 ops.
        final route = 'http://127.0.0.1:${server.port}';
        for (var op = 1; op <= 3; op++) {
          final before = persistentHits;
          await expectLater(
            RoutedNetworkImage.fetchTmdb(
              client,
              '/t/p/w342/fail_$op.png',
              table: table,
              scheduler: scheduler,
              policy: policy,
            ),
            throwsA(
              isA<HttpStatusException>().having((e) => e.statusCode, 'code', 503),
            ),
          );
          expect(persistentHits - before, 3);
        }
        expect(
          table.circuitStateOf(imgTarget, route),
          RouteCircuitState.open,
        );

        // 3. Advance clock past cooldown -> half-open probe restores circuit on success.
        clock = clock.add(const Duration(seconds: 31));
        expect(
          table.circuitStateOf(imgTarget, route),
          RouteCircuitState.halfOpen,
        );

        // Cancelled probe must release the half-open permit via releaseHalfOpenProbe.
        final cancelled = RequestCancelToken()..cancel();
        await expectLater(
          RoutedNetworkImage.fetchTmdb(
            client,
            '/t/p/w342/cancelled_probe.png',
            table: table,
            scheduler: scheduler,
            policy: policy,
            cancel: cancelled,
          ),
          throwsA(isA<RequestCancelledException>()),
        );
        expect(table.isHalfOpenProbeInFlight(imgTarget, route), isFalse);

        recoverMode = true;
        final recovered = await RoutedNetworkImage.fetchTmdb(
          client,
          '/t/p/w342/recover.png',
          table: table,
          scheduler: scheduler,
          policy: policy,
        );
        expect(recovered, orderedEquals(_png));
        expect(
          table.circuitStateOf(imgTarget, route),
          RouteCircuitState.closed,
        );
        expect(table.stateOf(imgTarget, route).result, RouteResult.working);
      });
    },
  );

  testWidgets(
    'P07: coalesces duplicate URLs, negatively caches 404 for 1h, and cancels unstarted queued requests',
    (tester) async {
      HttpOverrides.global = null;
      await tester.runAsync(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final client = RoutedNetworkImage.newClient();
        var clock = DateTime.utc(2026, 1, 1, 12);
        final table = RouteTable(now: () => clock)
          ..define(imgTarget, ['http://127.0.0.1:${server.port}']);
        final scheduler = ResilientHttpScheduler.images(
          maxConcurrentPerHost: 1,
          now: () => clock,
          sleep: (_) async {},
        );
        final negCache = NegativeCache(
          defaultTtl: const Duration(hours: 1),
          now: () => clock,
        );
        addTearDown(() async {
          client.close(force: true);
          await server.close(force: true);
        });

        final hitsByPath = <String, int>{};
        final holdBlocker = Completer<void>();
        final blockerStarted = Completer<void>();
        server.listen((request) async {
          final path = request.uri.path;
          hitsByPath[path] = (hitsByPath[path] ?? 0) + 1;
          if (path.endsWith('coalesce.png')) {
            await Future<void>.delayed(const Duration(milliseconds: 60));
            request.response.headers.contentType = ContentType('image', 'png');
            request.response.add(_png);
            await request.response.close();
          } else if (path.endsWith('missing.png')) {
            request.response.statusCode = HttpStatus.notFound;
            await request.response.close();
          } else if (path.endsWith('blocker.png')) {
            if (!blockerStarted.isCompleted) blockerStarted.complete();
            await holdBlocker.future;
            request.response.headers.contentType = ContentType('image', 'png');
            request.response.add(_png);
            await request.response.close();
          } else {
            request.response.headers.contentType = ContentType('image', 'png');
            request.response.add(_png);
            await request.response.close();
          }
        });

        // Coalescing: 4 simultaneous fetches of the same URL hit server once.
        final coalesced = await Future.wait([
          for (var i = 0; i < 4; i++)
            RoutedNetworkImage.fetchTmdb(
              client,
              '/t/p/w342/coalesce.png',
              table: table,
              scheduler: scheduler,
              negativeCache: negCache,
            ),
        ]);
        expect(coalesced, everyElement(orderedEquals(_png)));
        expect(hitsByPath['/t/p/w342/coalesce.png'], 1);

        // Negative cache: 404 hits once (0 retries), does not trip route failure,
        // and serves negative cache for 1h.
        final route = 'http://127.0.0.1:${server.port}';
        await expectLater(
          RoutedNetworkImage.fetchTmdb(
            client,
            '/t/p/w342/missing.png',
            table: table,
            scheduler: scheduler,
            negativeCache: negCache,
          ),
          throwsA(
            isA<HttpStatusException>().having((e) => e.statusCode, 'code', 404),
          ),
        );
        expect(hitsByPath['/t/p/w342/missing.png'], 1);
        expect(table.failuresInRow(imgTarget, route), 0);

        await expectLater(
          RoutedNetworkImage.fetchTmdb(
            client,
            '/t/p/w342/missing.png',
            table: table,
            scheduler: scheduler,
            negativeCache: negCache,
          ),
          throwsA(
            isA<HttpStatusException>().having((e) => e.statusCode, 'code', 404),
          ),
        );
        expect(hitsByPath['/t/p/w342/missing.png'], 1);

        // Cancel unstarted queued request before bulkhead slot opens.
        final blockerFuture = RoutedNetworkImage.fetchTmdb(
          client,
          '/t/p/w342/blocker.png',
          table: table,
          scheduler: scheduler,
          negativeCache: negCache,
        );
        await blockerStarted.future;

        final queuedCancel = RequestCancelToken();
        final queuedFuture = RoutedNetworkImage.fetchTmdb(
          client,
          '/t/p/w342/offscreen.png',
          table: table,
          scheduler: scheduler,
          negativeCache: negCache,
          cancel: queuedCancel,
        );
        queuedCancel.cancel();
        await expectLater(queuedFuture, throwsA(isA<RequestCancelledException>()));

        holdBlocker.complete();
        expect(await blockerFuture, orderedEquals(_png));
        expect(hitsByPath['/t/p/w342/offscreen.png'], isNull);
      });
    },
  );

  test(
    'S37: RoutedNetworkImage.sized wraps ImageProvider in ResizeImage with DPR-scaled bounds',
    () {
      final w = RoutedNetworkImage.decodeDimension(160, 2.0);
      final h = RoutedNetworkImage.decodeDimension(240, 2.0);
      expect(w, 350);
      expect(h, 500);

      final resized = RoutedNetworkImage.sized(
        'https://img.genotv.net/t/p/w342/poster.jpg',
        decodeWidth: w,
        decodeHeight: h,
      );
      expect(resized, isA<ResizeImage>());
      final resizeImage = resized as ResizeImage;
      expect(resizeImage.width, 350);
      expect(resizeImage.height, 500);
      expect(resizeImage.imageProvider, isA<RoutedNetworkImage>());

      final unsized = const RoutedNetworkImage(
        'https://img.genotv.net/t/p/w342/poster.jpg',
      ).resized();
      expect(unsized, isA<RoutedNetworkImage>());
    },
  );
}

void connectionCapTest() {
  test('picture client opens at most 8 connections per host', () async {
    HttpOverrides.global = null; // the test binding blocks real sockets
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final held = <HttpRequest>[];
    server.listen(held.add);
    final client = RoutedNetworkImage.newClient();
    expect(client.maxConnectionsPerHost, 8);
    for (var i = 0; i < 16; i++) {
      unawaited(
        client
            .getUrl(Uri.parse('http://127.0.0.1:${server.port}/$i'))
            .then((r) => r.close())
            .then((_) {}, onError: (Object _) {}),
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(held.length, 8);
    client.close(force: true);
    await server.close(force: true);
  });
}
