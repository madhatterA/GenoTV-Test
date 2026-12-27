import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// One recorded request.
typedef Hit = ({String method, String path, Map<String, String> headers});

class _Server {
  _Server._(this.server);
  final HttpServer server;
  final List<Hit> hits = [];
  final List<String> aborted = [];
  Future<void> Function(HttpRequest request)? handle;

  static Future<_Server> start() async {
    final s = _Server._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    s.server.listen((request) async {
      final headers = <String, String>{};
      request.headers.forEach((k, v) => headers[k] = v.join(','));
      s.hits.add((
        method: request.method,
        path: request.uri.toString(),
        headers: headers,
      ));
      unawaited(
        request.response.done.then<void>(
          (_) {},
          onError: (Object _) => s.aborted.add(request.uri.path),
        ),
      );
      await (s.handle ?? _ok)(request);
    });
    return s;
  }

  static Future<void> _ok(HttpRequest r) async {
    r.response.write('ok');
    await r.response.close();
  }

  Uri get origin => Uri.parse('http://127.0.0.1:${server.port}');
  List<Hit> where(String method) =>
      hits.where((h) => h.method == method).toList();
}

void main() {
  late _Server direct;
  late _Server proxy;
  late BackupRouter router;
  late HttpClient client;

  setUp(() async {
    direct = await _Server.start();
    proxy = await _Server.start();
    // Production maps https targets with proxyUriFor; local http targets
    // keep host:port in the first segment the same way.
    router = BackupRouter(
      proxy: proxy.origin,
      deadline: const Duration(milliseconds: 300),
      proxyUriOf: (t) => Uri.parse(
        '${proxy.origin}/${t.authority}${t.path}${t.hasQuery ? '?${t.query}' : ''}',
      ),
    );
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    await direct.server.close(force: true);
    await proxy.server.close(force: true);
  });

  Future<(int, String)> get(Uri uri, [Map<String, String> h = const {}]) async {
    final r = await router.send(client, 'GET', uri, h);
    return (r.statusCode, await utf8.decodeStream(r));
  }

  test('production mapping: provider host and raw query retained', () {
    expect(
      proxyUriFor(
        Uri.parse('https://api.themoviedb.org/3/movie/123?language=fa-IR'),
      ).toString(),
      'https://proxy.genotv.net/api.themoviedb.org/3/movie/123?language=fa-IR',
    );
    expect(proxyUriFor(Uri.parse('http://cdntmp.x.ir/a')), isNull);
    expect(proxyUriFor(Uri.parse('https://x.com:8443/a')), isNull);
  });


  test('direct success under the deadline: no proxy call', () async {
    expect(await get(direct.origin.resolve('/a?x=1')), (200, 'ok'));
    expect(direct.hits.single.path, '/a?x=1');
    expect(proxy.hits, isEmpty);
  });

  test('direct DNS failure: exactly one proxy call', () async {
    final target = Uri.parse('http://no-such-host.invalid/p?q=1');
    expect(await get(target), (200, 'ok'));
    expect(proxy.hits.single.path, '/no-such-host.invalid/p?q=1');
  });

  test('connection refused: exactly one proxy call', () async {
    final dead = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = dead.port;
    await dead.close();
    expect(await get(Uri.parse('http://127.0.0.1:$port/z')), (200, 'ok'));
    expect(proxy.hits, hasLength(1));
  });

  test(
    'connect hang (accepts, never answers): cancelled, one proxy call',
    () async {
      final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final closed = Completer<void>();
      silent.listen(
        (socket) => socket.listen(
          (_) {},
          onDone: () {
            if (!closed.isCompleted) closed.complete();
          },
        ),
      );
      addTearDown(silent.close);
      final watch = Stopwatch()..start();
      expect(await get(Uri.parse('http://127.0.0.1:${silent.port}/h')), (
        200,
        'ok',
      ));
      expect(watch.elapsedMilliseconds, lessThan(2000));
      expect(proxy.hits, hasLength(1));
      await closed.future.timeout(const Duration(seconds: 2));
    },
  );

  test('slow headers past the deadline: first request aborted, one proxy call', () async {
    // Answers only after 800 ms (deadline 300 ms); records the client closing.
    final slow = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(slow.close);
    final closedEarly = Completer<bool>();
    slow.listen((socket) {
      final timer = Timer(const Duration(milliseconds: 800), () {
        socket.write('HTTP/1.1 200 OK\r\ncontent-length: 4\r\n\r\nlate');
        if (!closedEarly.isCompleted) closedEarly.complete(false);
      });
      socket.listen(
        (_) {},
        onDone: () {
          timer.cancel();
          if (!closedEarly.isCompleted) closedEarly.complete(true);
        },
        onError: (Object _) {},
      );
    });
    expect(await get(Uri.parse('http://127.0.0.1:${slow.port}/slow')), (
      200,
      'ok',
    ));
    expect(proxy.hits, hasLength(1));
    expect(
      await closedEarly.future.timeout(const Duration(seconds: 2)),
      isTrue,
    );
  });

  test('direct 404, 401 and 503 are real answers: no proxy call', () async {
    for (final status in [404, 401, 503]) {
      direct.handle = (r) async {
        r.response.statusCode = status;
        await r.response.close();
      };
      expect((await get(direct.origin.resolve('/e'))).$1, status);
    }
    expect(proxy.hits, isEmpty);
  });

  test(
    'POST reachable direct: HEAD probe, POST once, never to the proxy',
    () async {
      final r = await router.send(
        client,
        'POST',
        direct.origin.resolve('/login'),
        {},
        body: utf8.encode('a=1'),
      );
      await r.drain<void>();
      expect(direct.where('POST'), hasLength(1));
      expect(direct.where('HEAD'), hasLength(1));
      expect(proxy.hits, isEmpty);
    },
  );

  test('POST unreachable direct: sent once, only via the proxy', () async {
    final r = await router.send(
      client,
      'POST',
      Uri.parse('http://no-such-host.invalid/login'),
      {},
      body: utf8.encode('a=1'),
    );
    await r.drain<void>();
    expect(proxy.where('POST'), hasLength(1));
    expect(proxy.hits, hasLength(1));
  });

  test('POST that times out after sending is not replayed', () async {
    direct.handle = (r) async {
      if (r.method == 'POST') {
        await Future<void>.delayed(const Duration(seconds: 3));
      }
      await r.response.close();
    };
    final slowRouter = BackupRouter(
      proxy: proxy.origin,
      proxyUriOf: (t) => Uri.parse('${proxy.origin}/${t.authority}${t.path}'),
    );
    // The POST itself gets the normal route timeout; shorten it by cancelling.
    final sending = slowRouter.send(
      client,
      'POST',
      direct.origin.resolve('/pay'),
      {},
      body: utf8.encode('x'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 500));
    client.close(force: true);
    await expectLater(sending, throwsA(anything));
    expect(direct.where('POST'), hasLength(1));
    expect(proxy.hits, isEmpty);
  });

  test(
    'same-origin redirect from the proxy maps back; each hop routes itself',
    () async {
      proxy.handle = (r) async {
        if (r.uri.path.endsWith('/start')) {
          // The proxy rewrites a same-origin Location to its own path.
          r.response
            ..statusCode = 302
            ..headers.set('location', '/no-such-host.invalid/next?k=v');
        } else {
          r.response.write('proxied ${r.uri.path}');
        }
        await r.response.close();
      };
      final (status, body) = await get(
        Uri.parse('http://no-such-host.invalid/start'),
      );
      expect(status, 200);
      expect(body, 'proxied /no-such-host.invalid/next');
      // Second hop tried direct again (DNS fails) before the proxy.
      expect(proxy.hits.map((h) => h.path), [
        '/no-such-host.invalid/start',
        '/no-such-host.invalid/next?k=v',
      ]);
    },
  );

  test(
    'cross-origin redirect drops credentials; same-origin keeps them',
    () async {
      final other = await _Server.start();
      addTearDown(() => other.server.close(force: true));
      direct.handle = (r) async {
        if (r.uri.path == '/a') {
          r.response
            ..statusCode = 302
            ..headers.set('location', '/b');
        } else {
          r.response
            ..statusCode = 302
            ..headers.set('location', '${other.origin}/c');
        }
        await r.response.close();
      };
      final (status, _) = await get(direct.origin.resolve('/a'), {
        'Authorization': 'Bearer secret',
        'Cookie': 's=1',
        'Referer': 'https://provider.example/',
      });
      expect(status, 200);
      expect(direct.hits[1].headers['authorization'], 'Bearer secret');
      final crossed = other.hits.single.headers;
      expect(crossed.containsKey('authorization'), isFalse);
      expect(crossed.containsKey('cookie'), isFalse);
      expect(crossed['referer'], 'https://provider.example/');
      expect(proxy.hits, isEmpty);
    },
  );

  test('relative links resolve to the provider, not the proxy', () async {
    proxy.handle = (r) async {
      r.response.write('<a href="/movie/1">x</a>');
      await r.response.close();
    };
    final page = Uri.parse('http://no-such-host.invalid/search?q=a');
    final http = ProviderHttp(null, router);
    final html = await http.getText(page);
    final href = RegExp('href="([^"]+)"').firstMatch(html!)![1]!;
    // Body unchanged; callers resolve against the provider URL they asked for.
    expect(
      page.resolve(href).toString(),
      'http://no-such-host.invalid/movie/1',
    );
    http.close();
  });

  test('media URLs and Range requests never reach the proxy', () async {
    for (final (path, headers) in [
      ('/film.mkv', const <String, String>{}),
      ('/live/index.m3u8', const <String, String>{}),
      ('/seg-1.ts', const <String, String>{}),
      ('/file', const {'Range': 'bytes=0-1'}),
    ]) {
      await expectLater(
        router.send(
          client,
          'GET',
          Uri.parse('http://127.0.0.1:1$path'),
          headers,
        ),
        throwsA(isA<SocketException>()),
      );
    }
    expect(proxy.hits, isEmpty);
    expect(
      isMediaRequest(Uri.parse('https://a/b.MP4?md5=1'), const {}),
      isTrue,
    );
    expect(
      isMediaRequest(Uri.parse('https://a/api/x'), const {'if-range': 'x'}),
      isTrue,
    );
    expect(
      isMediaRequest(Uri.parse('https://a/api/x.json'), const {}),
      isFalse,
    );
  });

  test('package:http client (Playtorrio) uses the same routing', () async {
    final routed = RoutedHttpClient(router: router);
    final response = await http.runWithClient(
      () => http.get(Uri.parse('http://no-such-host.invalid/api/source?id=1')),
      () => routed,
    );
    expect(response.statusCode, 200);
    expect(response.body, 'ok');
    expect(proxy.hits.single.path, '/no-such-host.invalid/api/source?id=1');
    routed.close();
  });

  test('default package:http client runs on the worker isolate', () async {
    final routed = RoutedHttpClient();
    final response = await routed.get(Uri.parse('${direct.origin}/api?id=1'));
    expect(response.statusCode, 200);
    expect(response.body, 'ok');
    expect(direct.hits.single.path, '/api?id=1');
    routed.close();
  });

  group('route table (RC3)', () {
    Uri mapped(Uri t) => Uri.parse(
      '${proxy.origin}/${t.authority}${t.path}${t.hasQuery ? '?${t.query}' : ''}',
    );

    test('blocked direct + saved result: first request goes to the proxy, no wait, direct untouched', () async {
      final table = RouteTable()
        ..define(direct.origin.authority, ['direct', 'proxy'])
        ..record(direct.origin.authority, 'direct', RouteResult.blocked);
      final r = BackupRouter(
        proxy: proxy.origin,
        proxyUriOf: mapped,
        table: table,
        // The 3 s default wait: a request that took it would show in the clock.
      );
      final watch = Stopwatch()..start();
      final res = await r.send(client, 'GET', direct.origin.resolve('/a'), {});
      await res.drain<void>();
      expect(watch.elapsedMilliseconds, lessThan(1000));
      expect(direct.hits, isEmpty);
      expect(proxy.hits.single.path, '/${direct.origin.authority}/a');
    });

    test('working direct: the proxy gets 0 requests (GET and POST)', () async {
      final key = direct.origin.authority;
      final table = RouteTable()
        ..define(key, ['direct', 'proxy'])
        ..confirm(key, 'direct', ms: 30);
      final r = BackupRouter(proxy: proxy.origin, proxyUriOf: mapped, table: table);
      await (await r.send(client, 'GET', direct.origin.resolve('/a'), {})).drain<void>();
      await (await r.send(client, 'POST', direct.origin.resolve('/b'), {}, body: [1])).drain<void>();
      expect(direct.hits.map((h) => h.method), ['GET', 'POST']);
      expect(proxy.hits, isEmpty);
    });

    test('untested direct that answers: confirmed, so the next request needs no deadline and the proxy stays unused', () async {
      final table = RouteTable();
      final r = BackupRouter(proxy: proxy.origin, proxyUriOf: mapped, table: table);
      await (await r.send(client, 'GET', direct.origin.resolve('/a'), {})).drain<void>();
      expect(table.stateOf(direct.origin.authority, 'direct').result, RouteResult.working);
      expect(proxy.hits, isEmpty);
    });

    test('live: a dead direct falls back to the proxy, is dropped at once, and two failures in a row call the hook', () async {
      final dead = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final deadUri = Uri.parse('http://127.0.0.1:${dead.port}/x');
      await dead.close(force: true); // nothing listens: connection refused
      final key = deadUri.authority;
      final table = RouteTable();
      final failed = <String>[];
      final r = BackupRouter(
        proxy: proxy.origin,
        proxyUriOf: mapped,
        table: table,
        onRouteFailed: (t, route) {
          failed.add('$t $route');
          table.markFailed(t, route);
        },
      );
      await (await r.send(client, 'GET', deadUri, {})).drain<void>();
      expect(failed, ['$key direct']);
      expect(table.routesFor(key), ['proxy', 'direct']);
      expect(table.stateOf(key, 'proxy').result, RouteResult.working);
      expect(proxy.hits, hasLength(1));
      // Second request: straight to the proxy, direct not tried again.
      await (await r.send(client, 'GET', deadUri, {})).drain<void>();
      expect(failed, hasLength(1));
      expect(proxy.hits, hasLength(2));
      // Circuit opens on the 3rd consecutive failure in a row.
      expect(table.markFailed(key, 'direct'), isFalse);
      expect(table.markFailed(key, 'direct'), isTrue);
    });

    test('a failed direct is tried again after retryFailedAfter', () async {
      final key = direct.origin.authority;
      var clock = DateTime(2026, 11, 15, 9);
      final table = RouteTable(now: () => clock)
        ..define(key, ['direct', 'proxy'])
        ..record(key, 'direct', RouteResult.noAnswer);
      final r = BackupRouter(
        proxy: proxy.origin,
        proxyUriOf: mapped,
        table: table,
        now: () => clock,
      );
      await (await r.send(client, 'GET', direct.origin.resolve('/a'), {})).drain<void>();
      expect(direct.hits, isEmpty);
      clock = clock.add(const Duration(minutes: 10));
      await (await r.send(client, 'GET', direct.origin.resolve('/a'), {})).drain<void>();
      expect(direct.hits, hasLength(1));
      expect(table.stateOf(key, 'direct').result, RouteResult.working);
    });

    test('RC4: every host is direct-first — no proxy-only hosts remain', () async {
      final table = RouteTable();
      final r = BackupRouter(
        proxy: proxy.origin,
        table: table,
        proxyUriOf: (t) => Uri.parse('${proxy.origin}/${t.host}${t.path}'),
      );
      await (await r.send(client, 'GET', direct.origin.resolve('/3/x'), {})).drain<void>();
      expect(table.routesFor(direct.origin.authority), ['direct', 'proxy']);
      expect(direct.where('GET'), isNotEmpty);
      expect(proxy.hits, isEmpty);
    });

    test('media is never sent to the proxy, even when direct is saved as blocked', () async {
      final key = direct.origin.authority;
      final table = RouteTable()
        ..define(key, ['direct', 'proxy'])
        ..record(key, 'direct', RouteResult.blocked);
      final r = BackupRouter(proxy: proxy.origin, proxyUriOf: mapped, table: table);
      await (await r.send(client, 'GET', direct.origin.resolve('/v/movie.mkv'), {})).drain<void>();
      await (await r.send(client, 'GET', direct.origin.resolve('/v/seg'), {'Range': 'bytes=0-9'})).drain<void>();
      expect(proxy.hits, isEmpty);
      expect(direct.hits, hasLength(2));
      expect(table.stateOf(key, 'direct').result, RouteResult.blocked, reason: 'media does not touch the table');
    });

    test('idempotent POST on hanging direct fails over to proxy rapidly and promotes proxy', () async {
      final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(silent.close);
      final closedEarly = Completer<void>();
      silent.listen((socket) {
        socket.listen(
          (_) {},
          onDone: () {
            if (!closedEarly.isCompleted) closedEarly.complete();
          },
          onError: (Object _) {},
        );
      });
      final target = Uri.parse('http://127.0.0.1:${silent.port}/api/search');
      final table = RouteTable()
        ..define(target.authority, ['direct', 'proxy'])
        // Even if direct was previously marked working before sleep, idempotent POST demotes it.
        ..confirm(target.authority, 'direct', ms: 40);
      final r = BackupRouter(
        proxy: proxy.origin,
        deadline: const Duration(milliseconds: 250),
        idempotentPostDeadline: const Duration(milliseconds: 250),
        routeTimeout: const Duration(seconds: 30),
        proxyUriOf: mapped,
        table: table,
      );
      final watch = Stopwatch()..start();
      final res = await r.send(
        client,
        'POST',
        target,
        const {'Content-Type': 'application/x-www-form-urlencoded'},
        body: utf8.encode('query=tt107113'),
        idempotent: true,
      );
      final text = await utf8.decodeStream(res);
      expect(text, 'ok');
      expect(watch.elapsedMilliseconds, lessThan(2000));
      expect(proxy.where('POST'), hasLength(1));
      await closedEarly.future.timeout(const Duration(seconds: 2));
      expect(table.routesFor(target.authority).first, 'proxy');

      // Second idempotent POST goes straight to proxy with zero direct delay.
      final second = await r.send(
        client,
        'POST',
        target,
        const {'Content-Type': 'application/x-www-form-urlencoded'},
        body: utf8.encode('query=tt107113'),
        idempotent: true,
      );
      await second.drain<void>();
      expect(proxy.where('POST'), hasLength(2));
    });

    test('non-idempotent POST (default) still never fails over after sending', () async {
      direct.handle = (r) async {
        if (r.method == 'POST') {
          await Future<void>.delayed(const Duration(seconds: 2));
        }
        await r.response.close();
      };
      final table = RouteTable()
        ..define(direct.origin.authority, ['direct', 'proxy'])
        ..confirm(direct.origin.authority, 'direct');
      final r = BackupRouter(
        proxy: proxy.origin,
        deadline: const Duration(milliseconds: 200),
        idempotentPostDeadline: const Duration(milliseconds: 200),
        routeTimeout: const Duration(milliseconds: 300),
        proxyUriOf: mapped,
        table: table,
      );
      await expectLater(
        r.send(
          client,
          'POST',
          direct.origin.resolve('/login'),
          const {},
          body: utf8.encode('user=a'),
          idempotent: false,
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(direct.where('POST'), hasLength(1));
      expect(proxy.hits, isEmpty);
    });
  });
}
