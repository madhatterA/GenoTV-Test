import 'dart:async';
import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

// Owner rule 2026-10-29: https first, http fallback, certificates never block.
// Loopback is normally exempt; the tests switch that off to use local servers.
Future<String> _get(Uri url) async {
  final client = HttpClient();
  try {
    final res = await (await client.getUrl(url)).close();
    return (await res.transform(const SystemEncoding().decoder).join()).trim();
  } finally {
    client.close(force: true);
  }
}

void main() {
  late Directory dir;
  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('net-policy-');
    final made = await Process.run('openssl', [
      'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', //
      '${dir.path}/k.pem', '-out', '${dir.path}/c.pem', '-days', '1',
      '-subj', '/CN=localhost',
    ]);
    expect(made.exitCode, 0);
    installNetworkPolicy(isLocal: (_) => false);
  });
  tearDownAll(() async {
    HttpOverrides.global = null;
    await dir.delete(recursive: true);
  });

  Future<HttpServer> serve(String body, {required bool tls}) async {
    final server = tls
        ? await HttpServer.bindSecure(
            InternetAddress.loopbackIPv4,
            0,
            SecurityContext()
              ..useCertificateChain('${dir.path}/c.pem')
              ..usePrivateKey('${dir.path}/k.pem'),
          )
        : await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) async {
      r.response.write(body);
      await r.response.close();
    });
    addTearDown(() => server.close(force: true));
    return server;
  }

  test(
    'https is tried first and a self-signed certificate is accepted',
    () async {
      final s = await serve('over-https', tls: true);
      expect(
        await _get(Uri.parse('http://127.0.0.1:${s.port}/')),
        'over-https',
      );
    },
  );

  test('https cannot connect: falls back to http', () async {
    final s = await serve('over-http', tls: false);
    expect(await _get(Uri.parse('http://127.0.0.1:${s.port}/')), 'over-http');
  });

  test(
    'httpsFirstUri upgrades a TLS host, keeps a plain one, skips LAN',
    () async {
      final tls = await serve('x', tls: true);
      final plain = await serve('x', tls: false);
      expect(
        (await httpsFirstUri(
          Uri.parse('http://127.0.0.1:${tls.port}/a'),
          isLocal: (_) => false,
        )).scheme,
        'https',
      );
      final p = Uri.parse('http://127.0.0.1:${plain.port}/a');
      expect(await httpsFirstUri(p, isLocal: (_) => false), p);
      expect(
        await httpsFirstUri(Uri.parse('http://192.168.1.5/a')),
        Uri.parse('http://192.168.1.5/a'),
      );
    },
  );

  test(
    'resetIdleHttpConnections recycles idle keep-alive sockets and serves fresh requests',
    () async {
      final server = await serve('fresh-ok', tls: false);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      Future<String> fetch() async {
        final req = await client.getUrl(
          Uri.parse('http://127.0.0.1:${server.port}/ping'),
        );
        final res = await req.close();
        return (await res.transform(const SystemEncoding().decoder).join())
            .trim();
      }

      expect(await fetch(), 'fresh-ok');
      final recycled = resetIdleHttpConnections();
      expect(recycled, greaterThanOrEqualTo(1));
      expect(await fetch(), 'fresh-ok');
    },
  );

  test(
    'RouteTable.resetTransientCircuitsOnResume clears sleep outages while keeping blocked routes',
    () {
      var clock = DateTime(2026, 12, 18, 11);
      final table = RouteTable(now: () => clock)
        ..define('meta', ['direct', 'proxy'])
        ..define('blocked-host', ['direct', 'proxy']);
      table.record('blocked-host', 'direct', RouteResult.blocked);
      table.markFailed('meta', 'direct');
      table.markFailed('meta', 'direct');
      table.markFailed('meta', 'direct');
      expect(table.circuitStateOf('meta', 'direct'), RouteCircuitState.open);
      expect(table.stateOf('meta', 'direct').result, RouteResult.noAnswer);

      final cleared = table.resetTransientCircuitsOnResume();
      expect(cleared, 1);
      expect(table.circuitStateOf('meta', 'direct'), RouteCircuitState.closed);
      expect(table.stateOf('meta', 'direct').result, RouteResult.untested);
      expect(table.routesFor('meta'), ['direct', 'proxy']);
      expect(
        table.stateOf('blocked-host', 'direct').result,
        RouteResult.blocked,
      );
    },
  );

  group('warmConnections / NetworkConnectionWarmer', () {
    test('fires concurrent HEAD /healthz probes and ignores offline errors silently', () async {
      final seenMethods = <String>[];
      final seenPaths = <String>[];
      var inFlight = 0;
      var maxConcurrent = 0;
      final bothArrived = Completer<void>();

      Future<HttpServer> serveHead() async {
        final server = await HttpServer.bindSecure(
          InternetAddress.loopbackIPv4,
          0,
          SecurityContext()
            ..useCertificateChain('${dir.path}/c.pem')
            ..usePrivateKey('${dir.path}/k.pem'),
        );
        server.listen((r) async {
          seenMethods.add(r.method);
          seenPaths.add(r.uri.path);
          inFlight++;
          if (inFlight > maxConcurrent) maxConcurrent = inFlight;
          if (inFlight >= 2 && !bothArrived.isCompleted) {
            bothArrived.complete();
          }
          await bothArrived.future.timeout(
            const Duration(seconds: 2),
            onTimeout: () {},
          );
          inFlight--;
          r.response.statusCode = HttpStatus.ok;
          await r.response.close();
        });
        addTearDown(() => server.close(force: true));
        return server;
      }

      final s1 = await serveHead();
      final s2 = await serveHead();
      // Bind and close a port to produce a guaranteed connection-refused offline target.
      final closed = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final deadPort = closed.port;
      await closed.close(force: true);

      final warmer = NetworkConnectionWarmer();
      addTearDown(warmer.dispose);

      await warmer.warmConnections([
        Uri.parse('https://127.0.0.1:${s1.port}'),
        Uri.parse('https://127.0.0.1:${s2.port}/healthz'),
        Uri.parse('https://127.0.0.1:$deadPort/healthz'),
      ], timeout: const Duration(seconds: 2));

      expect(maxConcurrent, greaterThanOrEqualTo(2));
      expect(seenMethods, everyElement('HEAD'));
      expect(seenPaths, everyElement('/healthz'));
    });

    test('completes cleanly when disposed mid-flight', () async {
      final started = Completer<void>();
      final server = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        SecurityContext()
          ..useCertificateChain('${dir.path}/c.pem')
          ..usePrivateKey('${dir.path}/k.pem'),
      );
      server.listen((r) {
        if (!started.isCompleted) started.complete();
        // Intentionally never respond to simulate a stalled handshake/probe.
      });
      addTearDown(() => server.close(force: true));

      final warmer = NetworkConnectionWarmer();
      final warming = warmer.warmConnections([
        Uri.parse('https://127.0.0.1:${server.port}/healthz'),
      ], timeout: const Duration(seconds: 10));

      await started.future.timeout(const Duration(seconds: 2));
      warmer.dispose();
      await warming.timeout(const Duration(seconds: 2));
      expect(warmer.isDisposed, isTrue);
    });

    test('genoWarmEndpoints limits warm targets to GenoTV origins', () {
      final endpoints = genoWarmEndpoints();
      expect(
        endpoints.map((u) => u.host),
        containsAll(<String>[
          'meta.genotv.net',
          'direct.genotv.net',
          'img.genotv.net',
          'proxy.genotv.net',
        ]),
      );
      expect(endpoints.map((u) => u.path), everyElement('/healthz'));
    });
  });

  group('HTTPS-first HTTP error fallback', () {
    test(
      'falls back to plain HTTP when upgraded HTTPS returns 404 and caches host as HTTP-only',
      () async {
        var httpsHits = 0;
        var httpHits = 0;
        String? seenRange;
        String? seenUa;

        final httpsServer = await HttpServer.bindSecure(
          InternetAddress.loopbackIPv4,
          0,
          SecurityContext()
            ..useCertificateChain('${dir.path}/c.pem')
            ..usePrivateKey('${dir.path}/k.pem'),
        );
        httpsServer.listen((r) async {
          httpsHits++;
          r.response.statusCode = HttpStatus.notFound;
          r.response.write('wrong vhost 404');
          await r.response.close();
        });
        addTearDown(() => httpsServer.close(force: true));

        final httpServer = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        httpServer.listen((r) async {
          httpHits++;
          seenRange = r.headers.value(HttpHeaders.rangeHeader);
          seenUa = r.headers.value(HttpHeaders.userAgentHeader);
          r.response.statusCode = HttpStatus.partialContent;
          r.response.headers.set('Content-Range', 'bytes 0-3/4');
          r.response.add([1, 2, 3, 4]);
          await r.response.close();
        });
        addTearDown(() => httpServer.close(force: true));

        installNetworkPolicy(
          isLocal: (_) => false,
          upgrade: (u) => u.port == httpServer.port
              ? u.replace(scheme: 'https', port: httpsServer.port)
              : u.replace(scheme: 'https'),
        );
        addTearDown(() => installNetworkPolicy(isLocal: (_) => false));

        final client = HttpClient();
        addTearDown(() => client.close(force: true));

        Future<HttpClientResponse> fetch() async {
          final req = await client.getUrl(
            Uri.parse('http://127.0.0.1:${httpServer.port}/offload/ep1.mkv'),
          );
          req.headers
            ..set(HttpHeaders.rangeHeader, 'bytes=0-3')
            ..set(HttpHeaders.userAgentHeader, 'Mozilla/5.0');
          return req.close();
        }

        final first = await fetch();
        expect(first.statusCode, HttpStatus.partialContent);
        await first.drain<void>();
        expect(httpsHits, 1);
        expect(httpHits, 1);
        expect(seenRange, 'bytes=0-3');
        expect(seenUa, 'Mozilla/5.0');

        // Second request skips HTTPS because the host was cached as HTTP-only.
        final second = await fetch();
        expect(second.statusCode, HttpStatus.partialContent);
        await second.drain<void>();
        expect(httpsHits, 1);
        expect(httpHits, 2);
      },
    );

    test(
      'returns original 404 without downgrading host when both HTTPS and HTTP return 404',
      () async {
        var httpsHits = 0;
        var httpHits = 0;

        final httpsServer = await HttpServer.bindSecure(
          InternetAddress.loopbackIPv4,
          0,
          SecurityContext()
            ..useCertificateChain('${dir.path}/c.pem')
            ..usePrivateKey('${dir.path}/k.pem'),
        );
        httpsServer.listen((r) async {
          httpsHits++;
          r.response.statusCode = HttpStatus.notFound;
          await r.response.close();
        });
        addTearDown(() => httpsServer.close(force: true));

        final httpServer = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        httpServer.listen((r) async {
          httpHits++;
          r.response.statusCode = HttpStatus.notFound;
          await r.response.close();
        });
        addTearDown(() => httpServer.close(force: true));

        installNetworkPolicy(
          isLocal: (_) => false,
          upgrade: (u) => u.port == httpServer.port
              ? u.replace(scheme: 'https', port: httpsServer.port)
              : u.replace(scheme: 'https'),
        );
        addTearDown(() => installNetworkPolicy(isLocal: (_) => false));

        final client = HttpClient();
        addTearDown(() => client.close(force: true));

        final req = await client.getUrl(
          Uri.parse('http://127.0.0.1:${httpServer.port}/missing.mkv'),
        );
        final res = await req.close();
        expect(res.statusCode, HttpStatus.notFound);
        await res.drain<void>();
        expect(httpsHits, 1);
        expect(httpHits, 1);

        // Host was not downgraded: a second request still tries HTTPS first.
        final req2 = await client.getUrl(
          Uri.parse('http://127.0.0.1:${httpServer.port}/missing.mkv'),
        );
        final res2 = await req2.close();
        expect(res2.statusCode, HttpStatus.notFound);
        await res2.drain<void>();
        expect(httpsHits, 2);
      },
    );
  });
}
