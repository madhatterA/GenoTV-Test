import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late HttpServer server;
  late ProviderHttp http;
  late MemoryLogger log;
  String? requestPath;
  late bool slowFirstRequest;
  var requestCount = 0;

  setUp(() async {
    slowFirstRequest = false;
    requestCount = 0;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      requestPath = request.uri.path;
      if (slowFirstRequest) {
        if (++requestCount == 1) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      } else {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      // CCloud searches need their `posters` list to pass its schema check.
      request.response.write(
        request.uri.path.startsWith('/api/search/matrix/')
            ? '{"posters":[]}'
            : '{"ok":true}',
      );
      await request.response.close();
    });
    log = MemoryLogger();
    ProviderHttp.requestLog = log;
    addTearDown(() => ProviderHttp.requestLog = null);
    // Real host names map to the local server, as the backup-route tests do.
    http = ProviderHttp(
      null,
      BackupRouter(
        proxyUriOf: (t) =>
            Uri.parse('http://127.0.0.1:${server.port}${t.path}?${t.query}'),
      ),
    );
    addTearDown(http.close);
  });

  test('a failed request logs host, path and outcome, never the query', () async {
    // RC4 removed the always-logged metadata hosts: a fast success is not
    // logged, a failure always is, and the query is never part of the line.
    final fail = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => fail.close(force: true));
    fail.listen((request) async {
      request.response.statusCode = 401;
      await request.response.close();
    });
    final failHttp = ProviderHttp(null, BackupRouter(proxyUriOf: (t) => null));
    addTearDown(failHttp.close);
    await expectLater(
      failHttp.getJson(
        Uri.parse('http://127.0.0.1:${fail.port}/3/movie/1?token=secret123'),
      ),
      throwsA(
        isA<ContentSourceFailure>().having(
          (error) => error.message,
          'message',
          contains('HTTP 401'),
        ),
      ),
    );
    final lines = [for (final r in log.records) r.message];
    expect(lines, hasLength(1));
    expect(
      lines.single,
      matches(
        RegExp(
          r'^http GET 127\.0\.0\.1/3/movie/1 -> failed \S+ HTTP 401 in \d+ ms$',
        ),
      ),
    );
    expect(lines.single, isNot(contains('secret123')));
    expect(log.records.single.level, LogLevel.debug);
  });

  test('retry logs redact the credential in the final path segment', () async {
    slowFirstRequest = true;
    final retryHttp = ProviderHttp(
      null,
      BackupRouter(
        idempotentTimeout: const Duration(milliseconds: 50),
        routeTimeout: const Duration(milliseconds: 50),
        proxyUriOf: (target) =>
            Uri.parse('http://127.0.0.1:${server.port}${target.path}'),
      ),
    );
    addTearDown(retryHttp.close);
    final target = Uri.parse(
      'https://provider.example/api/search/title/secretCcloud',
    );
    expect(
      await retryHttp.getText(target, redactLastPathSegment: true),
      '{"ok":true}',
    );
    final line = log.records.single.message;
    expect(line, contains('/api/search/title/*'));
    expect(line, isNot(contains('secretCcloud')));
  });

  test('redacts a credential in the last path segment', () async {
    final fail = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => fail.close(force: true));
    fail.listen((request) async {
      request.response.statusCode = 401;
      await request.response.close();
    });
    final failHttp = ProviderHttp(null, BackupRouter(proxyUriOf: (t) => null));
    addTearDown(failHttp.close);
    await expectLater(
      failHttp.getJson(
        Uri.parse(
          'http://127.0.0.1:${fail.port}/api/search/title/secretCcloud/',
        ),
        redactLastPathSegment: true,
      ),
      throwsA(isA<ContentSourceFailure>()),
    );
    final line = log.records.single.message;
    expect(line, contains('/api/search/title/*/'));
    expect(line, isNot(contains('secretCcloud')));
  });

  test('CCloud uses the supplied runtime key in requests', () async {
    final provider = CCloudProvider(
      http: http,
      logger: log,
      apiKey: 'runtime-only-key',
      roots: [Uri.parse('http://127.0.0.1:${server.port}')],
    );
    await provider.search('matrix');
    expect(requestPath, '/api/search/matrix/runtime-only-key/');
  });

  test('CCloud uses its built-in key when no override is saved', () async {
    final provider = CCloudProvider(
      http: http,
      logger: log,
      roots: [Uri.parse('http://127.0.0.1:${server.port}')],
    );
    await provider.search('matrix');
    final path = requestPath ?? '';
    expect(path.startsWith('/api/search/matrix/'), isTrue);
    expect(path.endsWith('/'), isTrue);
    expect(path.split('/').where((segment) => segment.length >= 20).length, 1);
  });

  test('clearing a CCloud override restores the built-in key', () async {
    final provider = CCloudProvider(
      http: http,
      logger: log,
      apiKey: 'runtime-only-key',
      roots: [Uri.parse('http://127.0.0.1:${server.port}')],
    )..updateApiKey(null);
    await provider.search('matrix');
    final path = requestPath ?? '';
    expect(path.startsWith('/api/search/matrix/'), isTrue);
    expect(path.endsWith('/'), isTrue);
    expect(path.split('/').where((segment) => segment.length >= 20).length, 1);
  });

  test('a fast successful request is not logged', () async {
    http = ProviderHttp(null, BackupRouter(proxyUriOf: (t) => null));
    addTearDown(http.close);
    await http.getJson(Uri.parse('http://127.0.0.1:${server.port}/x'));
    expect(log.records, isEmpty);
  });

  test(
    'manual POST sends the scoped cookie without replaying it across hosts',
    () async {
      final redirectServer = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => redirectServer.close(force: true));
      final methods = <String>[];
      final cookies = <String?>[];
      redirectServer.listen((request) async {
        methods.add(request.method);
        cookies.add(request.headers.value(HttpHeaders.cookieHeader));
        request.response.statusCode = HttpStatus.found;
        request.response.headers
          ..set(HttpHeaders.locationHeader, '/profile/')
          ..add(HttpHeaders.setCookieHeader, 'session=test-only; Path=/');
        await request.response.close();
      });
      final noRedirectHttp = ProviderHttp();
      addTearDown(noRedirectHttp.close);

      final response = await noRedirectHttp.sendWithoutRedirects(
        'POST',
        Uri.parse('http://127.0.0.1:${redirectServer.port}/profile/'),
        headers: {
          'Content-Type': 'application/x-www-form-urlencoded',
          'Cookie': 'profile=fixture-cookie',
        },
        body: [97, 61, 49],
      );

      expect(methods, ['POST']);
      expect(cookies, ['profile=fixture-cookie']);
      expect(response.statusCode, HttpStatus.found);
      expect(response.location, '/profile/');
      expect(response.setCookies, contains('session=test-only; Path=/'));

      // The response cookie is not reused for a different host.
      await noRedirectHttp.sendWithoutRedirects(
        'GET',
        Uri.parse('http://localhost:${redirectServer.port}/other-host/'),
      );
      expect(methods, ['POST', 'GET']);
      expect(cookies, ['profile=fixture-cookie', isNull]);
    },
  );
}
