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

  test('live feed: a failure drops the route at once, success confirms, twice in a row is reported', () {
    final table = RouteTable()
      ..define('t', ['a', 'b'])
      ..confirm('t', 'a', ms: 10);
    expect(table.routesFor('t'), ['a', 'b']);
    expect(table.markFailed('t', 'a'), isFalse);
    expect(table.routesFor('t'), ['b', 'a']);
    expect(table.markFailed('t', 'a'), isTrue);
    expect(table.failuresInRow('t', 'a'), 2);
    table.confirm('t', 'a');
    expect(table.failuresInRow('t', 'a'), 0);
    expect(table.routesFor('t'), ['a', 'b']);
  });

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
}
