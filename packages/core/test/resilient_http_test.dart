import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'pre-timeout bulkhead: 60 simultaneous requests under 6-slot cap have 0 starvation timeouts',
    () async {
      HttpOverrides.global = null;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      var live = 0;
      var peak = 0;
      server.listen((req) async {
        live++;
        if (live > peak) peak = live;
        await Future<void>.delayed(const Duration(milliseconds: 35));
        live--;
        req.response.write('ok:${req.uri.path}');
        await req.response.close();
      });

      final client = HttpClient()..maxConnectionsPerHost = 6;
      addTearDown(() => client.close(force: true));

      // Per-attempt timeout (220ms) is SHORTER than total queue drain time
      // (~10 batches * 35ms = 350ms), proving the timer starts AFTER acquiring
      // a bulkhead slot.
      final scheduler = ResilientHttpScheduler.images(
        maxConcurrentPerHost: 6,
        policy: BoundedRetryPolicy(
          maxRetries: 0,
          attemptTimeout: const Duration(milliseconds: 220),
          wallTimeout: const Duration(seconds: 2),
        ),
      );

      final host = '127.0.0.1:${server.port}';
      final results = await Future.wait([
        for (var i = 0; i < 60; i++)
          scheduler.run<String>(
            host: host,
            task: (_) async {
              final req = await client.getUrl(
                Uri.parse('http://$host/poster/$i'),
              );
              final res = await req.close();
              final bytes = await res.fold<List<int>>(
                <int>[],
                (out, chunk) => out..addAll(chunk),
              );
              return String.fromCharCodes(bytes);
            },
          ),
      ]);

      expect(results, hasLength(60));
      for (var i = 0; i < 60; i++) {
        expect(results[i], 'ok:/poster/$i');
      }
      expect(peak, lessThanOrEqualTo(6));
      expect(scheduler.activeForHost(host), 0);
      expect(scheduler.queuedForHost(host), 0);
    },
  );

  test(
    'queued work honours priority and cancels cleanly before starting',
    () async {
      final scheduler = ResilientHttpScheduler(
        maxConcurrentPerHost: 1,
        policy: BoundedRetryPolicy.none,
      );
      final gate = Completer<void>();
      final order = <String>[];

      final first = scheduler.run<String>(
        host: 'img.example',
        task: (_) async {
          order.add('first');
          await gate.future;
          return 'first';
        },
      );
      final cancelToken = RequestCancelToken();
      final cancelled = scheduler.run<String>(
        host: 'img.example',
        cancel: cancelToken,
        task: (_) async {
          order.add('cancelled');
          return 'cancelled';
        },
      );
      final low = scheduler.run<String>(
        host: 'img.example',
        priority: 0,
        task: (_) async {
          order.add('low');
          return 'low';
        },
      );
      final hero = scheduler.run<String>(
        host: 'img.example',
        priority: 10,
        task: (_) async {
          order.add('hero');
          return 'hero';
        },
      );

      cancelToken.cancel();
      await expectLater(cancelled, throwsA(isA<RequestCancelledException>()));

      gate.complete();
      expect(await Future.wait([first, hero, low]), ['first', 'hero', 'low']);
      expect(order, ['first', 'hero', 'low']);
    },
  );

  test(
    'transient 503 recovers within bounded retries; persistent 503 caps strictly at 4 attempts',
    () async {
      final delays = <Duration>[];
      final scheduler = ResilientHttpScheduler.metadata(
        random: Random(42),
        sleep: (d) async => delays.add(d),
        policy: BoundedRetryPolicy(
          // Even requesting 99 retries is clamped to hard cap 3 (4 attempts).
          maxRetries: 99,
          baseDelay: const Duration(milliseconds: 200),
          backoffMultiplier: 2.0,
        ),
      );
      expect(scheduler.policy.maxRetries, 3);
      expect(scheduler.policy.maxAttempts, 4);

      // Transient 503 on attempt 1 recovers on attempt 2.
      var transientCalls = 0;
      final recovered = await scheduler.run<String>(
        host: 'meta.example',
        task: (_) async {
          transientCalls++;
          if (transientCalls == 1) {
            throw const HttpStatusException(503);
          }
          return 'ok';
        },
      );
      expect(recovered, 'ok');
      expect(transientCalls, 2);
      expect(delays, hasLength(1));
      expect(delays.single.inMilliseconds, inInclusiveRange(0, 200));

      // Persistent 503 stops strictly at 4 attempts (initial + 3 retries).
      delays.clear();
      var persistentCalls = 0;
      await expectLater(
        scheduler.run<String>(
          host: 'meta.example',
          task: (_) async {
            persistentCalls++;
            throw const HttpStatusException(503);
          },
        ),
        throwsA(isA<HttpStatusException>()),
      );
      expect(persistentCalls, 4);
      expect(delays, hasLength(3));
      expect(delays[0].inMilliseconds, inInclusiveRange(0, 200));
      expect(delays[1].inMilliseconds, inInclusiveRange(0, 400));
      expect(delays[2].inMilliseconds, inInclusiveRange(0, 800));
    },
  );

  test(
    'non-transient 400/401/403/404 and FormatException never retry',
    () async {
      final scheduler = ResilientHttpScheduler.metadata(
        sleep: (_) async {},
      );

      for (final status in [400, 401, 403, 404]) {
        var calls = 0;
        await expectLater(
          scheduler.run<void>(
            host: 'meta.example',
            task: (_) async {
              calls++;
              throw HttpStatusException(status);
            },
          ),
          throwsA(isA<HttpStatusException>()),
        );
        expect(calls, 1, reason: 'HTTP $status must not retry');
      }

      var parseCalls = 0;
      await expectLater(
        scheduler.run<void>(
          host: 'meta.example',
          task: (_) async {
            parseCalls++;
            throw const FormatException('bad json');
          },
        ),
        throwsA(isA<FormatException>()),
      );
      expect(parseCalls, 1);
    },
  );

  test(
    'honors Retry-After header and stops when wall timeout budget is exhausted',
    () async {
      var now = DateTime.utc(2026, 12, 16, 12);
      final delays = <Duration>[];
      final scheduler = ResilientHttpScheduler.metadata(
        now: () => now,
        random: Random(1),
        sleep: (d) async {
          delays.add(d);
          now = now.add(d);
        },
        policy: BoundedRetryPolicy(
          maxRetries: 2,
          attemptTimeout: const Duration(seconds: 8),
          wallTimeout: const Duration(seconds: 10),
          baseDelay: const Duration(milliseconds: 250),
        ),
      );

      var attempts = 0;
      final value = await scheduler.run<String>(
        host: 'meta.example',
        task: (_) async {
          attempts++;
          if (attempts == 1) {
            throw const HttpStatusException(
              429,
              retryAfter: Duration(seconds: 3),
            );
          }
          return 'after-retry';
        },
      );
      expect(value, 'after-retry');
      expect(attempts, 2);
      expect(delays.single, const Duration(seconds: 3));

      // Wall cap stops retries when Retry-After exceeds remaining wall budget.
      delays.clear();
      var wallAttempts = 0;
      await expectLater(
        scheduler.run<String>(
          host: 'meta.example',
          task: (_) async {
            wallAttempts++;
            throw const HttpStatusException(
              503,
              retryAfter: Duration(seconds: 30),
            );
          },
        ),
        throwsA(isA<HttpStatusException>()),
      );
      expect(wallAttempts, 1);
      expect(delays, isEmpty);

      // parseRetryAfter supports delta seconds and IMF-fixdate.
      expect(parseRetryAfter('5'), const Duration(seconds: 5));
      expect(parseRetryAfter('0'), Duration.zero);
      expect(parseRetryAfter('invalid'), isNull);
      final target = DateTime.utc(2026, 12, 16, 12, 0, 15);
      expect(
        parseRetryAfter(
          HttpDate.format(target),
          now: DateTime.utc(2026, 12, 16, 12, 0, 10),
        ),
        const Duration(seconds: 5),
      );
    },
  );

  test(
    'per-host retry token bucket caps concurrent retries at <= 4',
    () async {
      final retrySleepGates = <Completer<void>>[];
      var peakRetries = 0;
      late final ResilientHttpScheduler scheduler;
      scheduler = ResilientHttpScheduler(
        maxConcurrentPerHost: 10,
        policy: BoundedRetryPolicy(
          maxRetries: 2,
          maxConcurrentRetriesPerHost: 4,
          baseDelay: const Duration(milliseconds: 50),
        ),
        sleep: (_) async {
          final current = scheduler.activeRetriesForHost('meta.example');
          if (current > peakRetries) peakRetries = current;
          final gate = Completer<void>();
          retrySleepGates.add(gate);
          await gate.future;
        },
      );

      final attempts = List<int>.filled(8, 0);
      final futures = <Future<String>>[
        for (var i = 0; i < 8; i++)
          scheduler
              .run<String>(
                host: 'meta.example',
                task: (_) async {
                  attempts[i]++;
                  if (attempts[i] == 1) {
                    throw const HttpStatusException(503);
                  }
                  return 'ok-$i';
                },
              )
              .catchError((Object _) => 'failed-$i'),
      ];

      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(retrySleepGates, hasLength(4));
      expect(peakRetries, 4);

      for (final g in retrySleepGates) {
        g.complete();
      }
      final outcomes = await Future.wait(futures);
      expect(outcomes.where((o) => o.startsWith('ok-')), hasLength(4));
      expect(outcomes.where((o) => o.startsWith('failed-')), hasLength(4));
      expect(scheduler.activeRetriesForHost('meta.example'), 0);
    },
  );

  test(
    'in-flight coalescing shares one execution and preserves waiters on single cancellation',
    () async {
      final scheduler = ResilientHttpScheduler.metadata();
      final gate = Completer<String>();
      var calls = 0;

      final c1 = RequestCancelToken();
      final c2 = RequestCancelToken();
      final f1 = scheduler.run<String>(
        host: 'meta.example',
        coalesceKey: 'GET /discover/movie?page=1',
        cancel: c1,
        task: (attemptCancel) async {
          calls++;
          expect(attemptCancel.isCancelled, isFalse);
          return gate.future;
        },
      );
      final f2 = scheduler.run<String>(
        host: 'meta.example',
        coalesceKey: 'GET /discover/movie?page=1',
        cancel: c2,
        task: (_) async {
          calls++;
          return 'should-not-run';
        },
      );

      await Future<void>.delayed(Duration.zero);
      expect(calls, 1);

      c1.cancel();
      await expectLater(f1, throwsA(isA<RequestCancelledException>()));

      gate.complete('shared-result');
      expect(await f2, 'shared-result');
      expect(calls, 1);
    },
  );

  test('NegativeCache remembers missing keys until TTL expires', () {
    var now = DateTime.utc(2026, 12, 16, 12);
    final cache = NegativeCache(
      defaultTtl: const Duration(hours: 1),
      maxEntries: 2,
      now: () => now,
    );
    cache.mark('/t/p/w342/missing1.jpg');
    expect(cache.contains('/t/p/w342/missing1.jpg'), isTrue);

    now = now.add(const Duration(minutes: 59));
    expect(cache.contains('/t/p/w342/missing1.jpg'), isTrue);

    now = now.add(const Duration(minutes: 2));
    expect(cache.contains('/t/p/w342/missing1.jpg'), isFalse);

    cache
      ..mark('a')
      ..mark('b')
      ..mark('c');
    expect(cache.contains('a'), isFalse);
    expect(cache.contains('b'), isTrue);
    expect(cache.contains('c'), isTrue);
  });
}
