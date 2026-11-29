import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late HttpServer server;
  late ProviderHttp http;
  late MemoryLogger log;
  String? requestPath;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      requestPath = request.uri.path;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      request.response.write('{"ok":true}');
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

  test(
    'a failed request logs host, path and outcome, never the query',
    () async {
      // RC4 removed the always-logged metadata hosts: a fast success is not
      // logged, a failure always is, and the query is never part of the line.
      final fail = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => fail.close(force: true));
      fail.listen((request) async {
        request.response.statusCode = 401;
        await request.response.close();
      });
      final failHttp = ProviderHttp(
        null,
        BackupRouter(proxyUriOf: (t) => null),
      );
      addTearDown(failHttp.close);
      await expectLater(
        failHttp.getJson(
          Uri.parse('http://127.0.0.1:${fail.port}/3/movie/1?token=secret123'),
        ),
        throwsA(isA<ContentSourceFailure>()),
      );
      final lines = [for (final r in log.records) r.message];
      expect(lines, hasLength(1));
      expect(
        lines.single,
        matches(
          RegExp(r'^http GET 127\.0\.0\.1/3/movie/1 -> failed \S+ in \d+ ms$'),
        ),
      );
      expect(lines.single, isNot(contains('secret123')));
      expect(log.records.single.level, LogLevel.debug);
    },
  );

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
}
