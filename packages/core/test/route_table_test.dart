import 'dart:async';
import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

const _jpeg = [0xFF, 0xD8, 0xFF, 0xE0, 0, 1, 2, 3];

void main() {
  late HttpServer server;
  late Uri base;
  var live = 0, peak = 0;
  final held = <Completer<void>>[];

  setUp(() async {
    live = 0;
    peak = 0;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = Uri.parse('http://127.0.0.1:${server.port}');
    server.listen((request) async {
      final response = request.response;
      switch (request.uri.path) {
        case '/healthz':
          response.write('ok');
        case '/block':
          response.headers.contentType = ContentType.html;
          response.write('<html>Access denied by your network</html>');
        case '/forbidden':
          response.statusCode = 403;
        case '/poster':
          response.headers.contentType = ContentType('image', 'jpeg');
          response.add(_jpeg);
        case '/json':
          response.write('{"ok":true}');
        case '/hang':
          final c = Completer<void>();
          held.add(c);
          await c.future;
        case '/slow':
          live++;
          if (live > peak) peak = live;
          await Future<void>.delayed(const Duration(milliseconds: 40));
          live--;
          response.write('ok');
      }
      await response.close().catchError((Object _) {});
    });
  });

  tearDown(() async {
    for (final c in held) {
      if (!c.isCompleted) c.complete();
    }
    held.clear();
    await server.close(force: true);
  });

  RouteCheck check(String path, AnswerRule rule, {String target = 't'}) =>
      RouteCheck(
        target: target,
        route: path,
        url: base.resolve(path),
        rule: rule,
      );

  test('good answers pass: exact text, JPEG bytes, parses', () async {
    final table = RouteTable();
    await RouteRunner(table).run([
      check('/healthz', exactText('ok')),
      check('/poster', jpegBytes),
      check('/json', parses((b) => b.contains('"ok"') || (throw 'no'))),
    ]);
    for (final p in ['/healthz', '/poster', '/json']) {
      final s = table.stateOf('t', p);
      expect(s.result, RouteResult.working, reason: p);
      expect(s.ms, isNotNull);
      expect(s.checkedAt, isNotNull);
    }
  });

  test('200 with a block page is a wrong answer; other status is blocked', () async {
    final table = RouteTable();
    await RouteRunner(table).run([
      check('/block', exactText('ok')),
      check('/block', jpegBytes, target: 'img'),
      check('/block', parses((b) => throw FormatException(b)), target: 'p'),
      check('/forbidden', exactText('ok'), target: 'f'),
    ]);
    expect(table.stateOf('t', '/block').result, RouteResult.wrongAnswer);
    expect(table.stateOf('img', '/block').result, RouteResult.wrongAnswer);
    expect(table.stateOf('p', '/block').result, RouteResult.wrongAnswer);
    expect(table.stateOf('f', '/forbidden').result, RouteResult.blocked);
  });

  test('no answer inside the limit is no answer; refused connection too', () async {
    final table = RouteTable();
    final watch = Stopwatch()..start();
    await RouteRunner(table, timeout: const Duration(milliseconds: 200)).run([
      check('/hang', exactText('ok')),
      RouteCheck(
        target: 't',
        route: 'dead',
        url: Uri.parse('http://127.0.0.1:1/'),
        rule: exactText('ok'),
      ),
    ]);
    expect(watch.elapsedMilliseconds, lessThan(2000));
    expect(table.stateOf('t', '/hang').result, RouteResult.noAnswer);
    expect(table.stateOf('t', 'dead').result, RouteResult.noAnswer);
  });

  test('order: working first by preference, then untested, then failed', () {
    final table = RouteTable()..define('t', ['a', 'b', 'c', 'd', 'e']);
    expect(table.routesFor('t'), ['a', 'b', 'c', 'd', 'e']);
    table
      ..record('t', 'a', RouteResult.blocked)
      ..record('t', 'c', RouteResult.working, ms: 900)
      ..record('t', 'e', RouteResult.working, ms: 5)
      ..record('t', 'd', RouteResult.wrongAnswer);
    expect(table.routesFor('t'), ['c', 'e', 'b', 'a', 'd']);
    expect(table.routesFor('unknown'), isEmpty);
  });

  test('30 checks never run more than 6 at once', () async {
    final table = RouteTable();
    await RouteRunner(table).run([
      for (var i = 0; i < 30; i++)
        RouteCheck(
          target: 't',
          route: 'r$i',
          url: base.resolve('/slow?$i'),
          rule: exactText('ok'),
        ),
    ]);
    expect(peak, 6);
    expect(
      [for (var i = 0; i < 30; i++) table.stateOf('t', 'r$i').result],
      everyElement(RouteResult.working),
    );
  });

  test('only one warning per route failure episode', () {
    final log = MemoryLogger();
    final table = RouteTable(logger: log)..define(imgTarget, ['a', 'b']);
    for (var i = 1; i <= 59; i++) {
      expect(table.markFailed(imgTarget, 'a'), i >= 3);
    }
    expect(table.failuresInRow(imgTarget, 'a'), 59);
    expect(log.records, hasLength(1));
    table
      ..confirm(imgTarget, 'a')
      ..markFailed(imgTarget, 'a')
      ..markFailed(imgTarget, 'a')
      ..markFailed(imgTarget, 'a')
      ..markFailed(imgTarget, 'b')
      ..markFailed(imgTarget, 'b')
      ..markFailed(imgTarget, 'b');
    expect(log.records, hasLength(3));
  });

  test(
    'circuit breaker: opens only after 3 failures, cools down 30s->60s, and permits 1 half-open probe',
    () {
      var now = DateTime.utc(2026, 12, 16, 12);
      final table = RouteTable(now: () => now)
        ..define('t', ['primary', 'backup'])
        ..confirm('t', 'primary', ms: 10);

      // 1st and 2nd failures do NOT demote or open the primary circuit.
      expect(table.markFailed('t', 'primary'), isFalse);
      expect(table.circuitStateOf('t', 'primary'), RouteCircuitState.closed);
      expect(table.routesFor('t'), ['primary', 'backup']);

      expect(table.markFailed('t', 'primary'), isFalse);
      expect(table.circuitStateOf('t', 'primary'), RouteCircuitState.closed);
      expect(table.routesFor('t'), ['primary', 'backup']);

      // 3rd consecutive failure opens the circuit for 30s and demotes primary.
      expect(table.markFailed('t', 'primary'), isTrue);
      expect(table.failuresInRow('t', 'primary'), 3);
      expect(table.circuitStateOf('t', 'primary'), RouteCircuitState.open);
      expect(
        table.openUntilOf('t', 'primary'),
        now.add(const Duration(seconds: 30)),
      );
      expect(table.routesFor('t'), ['backup', 'primary']);

      table.confirm('t', 'backup', ms: 15);
      expect(table.routesFor('t'), ['backup', 'primary']);

      // Still open at 29s: primary stays demoted.
      now = now.add(const Duration(seconds: 29));
      expect(table.circuitStateOf('t', 'primary'), RouteCircuitState.open);
      expect(table.acquireRoutes('t').halfOpenProbeRoute, isNull);
      expect(table.routesFor('t'), ['backup', 'primary']);

      // At 30s: circuit is half-open; strictly ONE probe request is permitted.
      now = now.add(const Duration(seconds: 1));
      expect(table.circuitStateOf('t', 'primary'), RouteCircuitState.halfOpen);
      final probe1 = table.acquireRoutes('t');
      expect(probe1.halfOpenProbeRoute, 'primary');
      expect(probe1.routes, ['primary', 'backup']);
      expect(table.isHalfOpenProbeInFlight('t', 'primary'), isTrue);

      // Concurrent request while probe is in flight uses backup, no 2nd probe.
      final concurrent = table.acquireRoutes('t');
      expect(concurrent.halfOpenProbeRoute, isNull);
      expect(concurrent.routes, ['backup', 'primary']);

      // If probe fails, circuit re-opens immediately with exponential 60s cooldown.
      expect(table.markFailed('t', 'primary'), isTrue);
      expect(table.circuitStateOf('t', 'primary'), RouteCircuitState.open);
      expect(table.isHalfOpenProbeInFlight('t', 'primary'), isFalse);
      expect(
        table.openUntilOf('t', 'primary'),
        now.add(const Duration(seconds: 60)),
      );

      // Still open at 59s.
      now = now.add(const Duration(seconds: 59));
      expect(table.circuitStateOf('t', 'primary'), RouteCircuitState.open);

      // At 60s: next half-open probe succeeds -> primary restored & backoff reset.
      now = now.add(const Duration(seconds: 1));
      final probe2 = table.acquireRoutes('t');
      expect(probe2.halfOpenProbeRoute, 'primary');
      expect(probe2.routes, ['primary', 'backup']);

      table.confirm('t', 'primary', ms: 12);
      expect(table.circuitStateOf('t', 'primary'), RouteCircuitState.closed);
      expect(table.failuresInRow('t', 'primary'), 0);
      expect(table.routesFor('t'), ['primary', 'backup']);

      // Cancelled half-open probe releases its permit cleanly.
      table
        ..markFailed('t', 'primary')
        ..markFailed('t', 'primary')
        ..markFailed('t', 'primary');
      expect(
        table.openUntilOf('t', 'primary'),
        now.add(const Duration(seconds: 30)),
        reason: 'successful recovery reset exponential cooldown back to 30s',
      );
      now = now.add(const Duration(seconds: 30));
      final cancelledProbe = table.acquireRoutes('t');
      expect(cancelledProbe.halfOpenProbeRoute, 'primary');
      table.releaseHalfOpenProbe('t', 'primary');
      expect(table.isHalfOpenProbeInFlight('t', 'primary'), isFalse);
      expect(table.acquireRoutes('t').halfOpenProbeRoute, 'primary');
    },
  );

  test('file round trip; missing file and corrupt file start empty (corrupt is logged)', () async {
    final dir = Directory.systemTemp.createTempSync('routes-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/routes.json');
    final when = DateTime.utc(2026, 11, 15, 9);
    final table = RouteTable(now: () => when)
      ..define('t', ['a', 'b'])
      ..record('t', 'a', RouteResult.working, ms: 42)
      ..record('t', 'b', RouteResult.wrongAnswer);
    await table.save(file);

    final back = RouteTable()..define('t', ['a', 'b']);
    await back.load(file);
    expect(back.stateOf('t', 'a').result, RouteResult.working);
    expect(back.stateOf('t', 'a').ms, 42);
    expect(back.stateOf('t', 'a').checkedAt, when);
    expect(back.stateOf('t', 'b').result, RouteResult.wrongAnswer);
    expect(back.routesFor('t'), ['a', 'b']);

    final none = RouteTable();
    await none.load(File('${dir.path}/missing.json'));
    expect(none.stateOf('t', 'a').result, RouteResult.untested);

    file.writeAsStringSync('{"targets": [1, 2');
    final log = MemoryLogger();
    final bad = RouteTable(logger: log)..define('t', ['a']);
    await bad.load(file);
    expect(bad.stateOf('t', 'a').result, RouteResult.untested);
    expect(log.records.where((r) => r.level == LogLevel.warn), hasLength(1));
  });

  test('reachable: false only when the routes are known and none works', () {
    final table = RouteTable()..define('h', ['direct', 'proxy']);
    expect(table.reachable('h'), isTrue, reason: 'untested');
    expect(table.reachable('unknown'), isTrue, reason: 'no routes');
    table.record('h', 'direct', RouteResult.blocked);
    expect(table.reachable('h'), isTrue, reason: 'the proxy is still untested');
    table.record('h', 'proxy', RouteResult.wrongAnswer);
    expect(table.reachable('h'), isFalse);
    table.record('h', 'proxy', RouteResult.working);
    expect(table.reachable('h'), isTrue);
  });

  test('listeners hear every recorded result until removed', () {
    final table = RouteTable()..define('h', ['direct']);
    var heard = 0;
    void listener() => heard++;
    table
      ..addListener(listener)
      ..record('h', 'direct', RouteResult.working)
      ..markFailed('h', 'direct');
    expect(heard, 2);
    table
      ..removeListener(listener)
      ..record('h', 'direct', RouteResult.working);
    expect(heard, 2);
  });

  test('single-route table never opens a blackout circuit breaker', () {
    final now = DateTime.utc(2026, 12, 28, 12);
    final table = RouteTable(now: () => now)..define(imgTarget, imageRoutes);
    final route = imageRoutes.single;

    for (var i = 0; i < 10; i++) {
      expect(table.markFailed(imgTarget, route), isFalse);
      expect(
        table.circuitStateOf(imgTarget, route),
        RouteCircuitState.closed,
      );
      expect(table.openUntilOf(imgTarget, route), isNull);
    }

    table.record(imgTarget, route, RouteResult.noAnswer);
    expect(table.circuitStateOf(imgTarget, route), RouteCircuitState.closed);
    expect(table.openUntilOf(imgTarget, route), isNull);
    expect(table.acquireRoutes(imgTarget).routes, [route]);
  });
}
