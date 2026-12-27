import 'dart:async';
import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/route_checker.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late File file;
  late MemoryLogger log;
  late HttpServer server;
  late Uri base;
  var hang = false;
  final held = <Completer<void>>[];

  setUp(() async {
    hang = false;
    dir = Directory.systemTemp.createTempSync('route-checker-');
    file = File('${dir.path}/routes.json');
    log = MemoryLogger();
    HttpOverrides.global = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = Uri.parse('http://127.0.0.1:${server.port}');
    server.listen((request) async {
      if (hang) {
        final c = Completer<void>();
        held.add(c);
        await c.future;
      }
      request.response.write('{"images":{"base_url":"x"}}');
      await request.response.close().catchError((Object _) {});
    });
  });

  tearDown(() async {
    for (final c in held) {
      if (!c.isCompleted) c.complete();
    }
    held.clear();
    await server.close(force: true);
    dir.deleteSync(recursive: true);
  });

  test('metadata health checks use both server doors and the image proxy', () {
    final checks = routeChecks();
    final meta = checks.where((c) => c.target == metaTarget).toList();
    expect(meta.map((c) => c.url.toString()), [
      'https://meta.genotv.net/healthz',
      'https://direct.genotv.net/healthz',
    ]);
    final custom = routeChecks(metaOverride: Uri.parse('https://t.example'));
    expect(custom.first.url.toString(), 'https://t.example/healthz');
    final img = checks.where((c) => c.target == imgTarget).toList();
    expect(img, hasLength(1));
    expect(img.single.url.host, 'img.genotv.net');
  });

  RouteChecker checker(
    List<RouteCheck> Function() checks, {
    Duration away = const Duration(minutes: 10),
    Duration every = const Duration(minutes: 30),
    DateTime Function()? now,
    RouteTable? table,
    Future<void> Function()? afterRun,
  }) {
    table ??= RouteTable(logger: log);
    return RouteChecker(
      table: table,
      file: file,
      checks: checks,
      logger: log,
      away: away,
      every: every,
      now: now,
      afterRun: afterRun,
      runner: RouteRunner(
        table,
        timeout: const Duration(seconds: 5),
        logger: log,
      ),
    );
  }

  RouteCheck local(String route) => RouteCheck(
    target: metaTarget,
    route: route,
    url: base.resolve('/3/configuration'),
    rule: parses((b) => b.contains('"images"')),
  );

  test('a check that never answers blocks nothing: start() returns at once, load() reads only the file', () async {
    hang = true;
    final c = checker(() => [local('a')]);
    await c.load(); // returns without any check
    final watch = Stopwatch()..start();
    c.start(); // void: nothing to wait for
    expect(watch.elapsedMilliseconds, lessThan(100));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(c.table.stateOf(metaTarget, 'a').result, RouteResult.untested);
    expect(
      log.records.where((r) => r.message.startsWith('routes: checked')),
      isEmpty,
    );
    c.dispose();
  });

  test('a run logs "routes: checked N in M ms" and saves routes.json; the next start loads it', () async {
    final c = checker(() => [local('a'), local('b')]);
    await c.runNow();
    expect(
      log.records.map((r) => r.message),
      contains(matches(RegExp(r'^routes: checked 2 in \d+ ms$'))),
    );
    expect(file.existsSync(), isTrue);
    final again = checker(() => const []);
    await again.load();
    expect(again.table.stateOf(metaTarget, 'a').result, RouteResult.working);
  });

  test('runNow while a run is going joins it', () async {
    var runs = 0;
    final c = checker(() {
      runs++;
      return [local('a')];
    });
    await Future.wait([c.runNow(), c.runNow()]);
    expect(runs, 1);
  });

  test('every 30 minutes while open (scaled): the timer re-runs', () async {
    var runs = 0;
    final c = checker(() {
      runs++;
      return const [];
    }, every: const Duration(milliseconds: 60));
    c.start(); // run 1
    await Future<void>.delayed(const Duration(milliseconds: 250));
    c.dispose();
    expect(runs, greaterThanOrEqualTo(3));
  });

  test('back to the front: re-run only after 10 minutes away', () async {
    var runs = 0;
    var clock = DateTime(2026, 11, 15, 9);
    final c = checker(() {
      runs++;
      return const [];
    }, now: () => clock);
    c.didChangeAppLifecycleState(AppLifecycleState.paused);
    clock = clock.add(const Duration(minutes: 9, seconds: 59));
    c.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(runs, 0);
    c.didChangeAppLifecycleState(AppLifecycleState.inactive);
    c.didChangeAppLifecycleState(
      AppLifecycleState.paused,
    ); // earliest leave counts
    clock = clock.add(const Duration(minutes: 10));
    c.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(runs, 1);
  });

  test(
    'a route in use failing N=3 times in a row opens the circuit and starts a run; fewer does not',
    () async {
      var runs = 0;
      final c = checker(() {
        runs++;
        return const [];
      });
      c.table.define(metaTarget, ['a', 'b']);
      c.routeFailed(metaTarget, 'a');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(runs, 0);
      expect(c.table.routesFor(metaTarget), ['a', 'b']);
      c.routeFailed(metaTarget, 'a');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(runs, 0);
      expect(c.table.routesFor(metaTarget), ['a', 'b']);
      c.routeFailed(metaTarget, 'a');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(c.table.routesFor(metaTarget), ['b', 'a']);
      expect(runs, 1);
    },
  );

  test(
    'afterRun starts once per finished run and its failure is only logged',
    () async {
      var calls = 0;
      final c = checker(
        () => [local('a')],
        afterRun: () async {
          calls++;
          throw StateError('probe failed');
        },
      );
      await c.runNow();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(calls, 1);
      expect(
        log.records.where((r) => r.message.contains('after-run failed')),
        hasLength(1),
      );
      c.dispose();
    },
  );

  test(
    'refreshOnResume triggers a single coalesced probe at >= 30s and ignores brief < 5s focus switches',
    () async {
      var runs = 0;
      final c = checker(() {
        runs++;
        return [local('a')];
      });
      await c.refreshOnResume(const Duration(seconds: 4));
      expect(runs, 0);

      await Future.wait([
        c.refreshOnResume(const Duration(seconds: 30)),
        c.refreshOnResume(const Duration(seconds: 45)),
      ]);
      expect(runs, 1);
      c.dispose();
    },
  );
}
