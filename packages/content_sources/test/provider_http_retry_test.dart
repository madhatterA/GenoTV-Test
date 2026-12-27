import 'dart:async';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late HttpServer server;
  late List<String> methods;
  late FutureOr<void> Function(HttpRequest r, int n) handle;
  late ProviderHttp http;

  setUp(() async {
    methods = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) async {
      methods.add(r.method);
      await handle(r, methods.length);
    });
    http = ProviderHttp(
      null,
      BackupRouter(
        idempotentTimeout: const Duration(milliseconds: 300),
        routeTimeout: const Duration(milliseconds: 300),
        proxyUriOf: (_) => null,
      ),
      const Duration(milliseconds: 300),
    );
  });

  tearDown(() async {
    http.close();
    await server.close(force: true);
  });

  Uri url() => Uri.parse('http://127.0.0.1:${server.port}/x');

  Future<void> answer(HttpRequest r, int status, String text) async {
    r.response.statusCode = status;
    r.response.write(text);
    await r.response.close();
  }

  test('GET that never answers is resent once and returns data', () async {
    handle = (r, n) async {
      if (n > 1) await answer(r, 200, 'ok');
    };
    expect(await http.getText(url()), 'ok');
    expect(methods, ['GET', 'GET']);
  });

  test('POST that times out is not resent', () async {
    handle = (r, n) async {};
    await expectLater(
      http.postJson(url(), {'a': 1}),
      throwsA(isA<ContentSourceFailure>()),
    );
    // POST goes through a HEAD reachability probe, then exactly one POST.
    expect(methods.where((m) => m == 'POST'), hasLength(1));
  });

  test('HTTP 500 is not resent', () async {
    handle = (r, n) => answer(r, 500, 'boom');
    await expectLater(
      http.getText(url()),
      throwsA(isA<ContentSourceFailure>()),
    );
    expect(methods, ['GET']);
  });

  test('idempotent POST retries once on timeout while non-idempotent POST never retries', () async {
    handle = (r, n) async {
      if (r.method == 'POST' && n > 1) {
        await answer(r, 200, '{"ok":true}');
      }
    };
    final res = await http.postForm(url(), {'q': 'tt1'}, idempotent: true);
    expect(res, {'ok': true});
    expect(methods, ['POST', 'POST']);
  });
}
