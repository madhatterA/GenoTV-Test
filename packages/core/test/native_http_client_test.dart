import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

void main() {
  tearDown(() {
    nativeHttpClientFactoryOverride = null;
  });

  test('resolveNativeHttpBackend always returns io across all OSes', () {
    for (final os in const [
      'macos',
      'ios',
      'tvos',
      'android',
      'windows',
      'linux',
    ]) {
      expect(
        resolveNativeHttpBackend(operatingSystem: os, isTest: false),
        NativeHttpBackend.io,
        reason: 'OS $os must use dart:io HTTP/1.1 Connection: close',
      );
      expect(
        resolveNativeHttpBackend(operatingSystem: os, isTest: true),
        NativeHttpBackend.io,
      );
    }
    expect(isHeadlessFlutterTest, isTrue);
    expect(resolveNativeHttpBackend(), NativeHttpBackend.io);
  });

  test('createNativeHttpClient enforces HTTP/1.1 Connection: close and fresh TCP connections', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final connectionHeaders = <String?>[];
    final remotePorts = <int>[];
    server.listen((req) async {
      connectionHeaders.add(req.headers.value(HttpHeaders.connectionHeader));
      final port = req.connectionInfo?.remotePort;
      if (port != null) remotePorts.add(port);
      req.response
        ..statusCode = HttpStatus.ok
        ..headers.set('x-ua', req.headers.value(HttpHeaders.userAgentHeader) ?? '')
        ..write('ok');
      await req.response.close();
    });

    final client = createNativeHttpClient(
      connectTimeout: const Duration(seconds: 3),
      idleTimeout: const Duration(seconds: 15),
      maxConnectionsPerHost: 6,
      userAgent: 'GenoTV-Test/1.0',
    );
    addTearDown(client.close);

    expect(client, isA<IOClient>());
    expect(client, isA<ClosingIoClient>());
    for (var i = 0; i < 3; i++) {
      final response = await client.get(
        Uri.parse('http://127.0.0.1:${server.port}/ping/$i'),
      );
      expect(response.statusCode, HttpStatus.ok);
      expect(response.body, 'ok');
      expect(response.headers['x-ua'], 'GenoTV-Test/1.0');
    }
    expect(
      connectionHeaders.map((h) => h?.toLowerCase()),
      everyElement('close'),
    );
    // Fresh TCP socket per request -> distinct ephemeral client ports.
    expect(remotePorts.toSet().length, 3);
  });

  test('BoundedRetryPolicy.isTransientError retries http.ClientException and HttpException stalls', () {
    expect(
      BoundedRetryPolicy.isTransientError(
        http.ClientException('Connection closed before full header was received'),
      ),
      isTrue,
    );
    expect(
      BoundedRetryPolicy.isTransientError(
        const HttpException('Truncated range response'),
      ),
      isTrue,
    );
    expect(
      BoundedRetryPolicy.isTransientError(const RequestCancelledException()),
      isFalse,
    );
    expect(
      BoundedRetryPolicy.isTransientError(const FormatException('bad json')),
      isFalse,
    );
    expect(
      BoundedRetryPolicy.isTransientError(const HttpStatusException(404)),
      isFalse,
    );
  });

  test('nativeHttpClientFactoryOverride receives full config', () {
    NativeHttpClientConfig? seen;
    final fake = http.Client();
    addTearDown(fake.close);
    nativeHttpClientFactoryOverride = (config) {
      seen = config;
      return fake;
    };

    final got = createNativeHttpClient(
      connectTimeout: const Duration(seconds: 4),
      idleTimeout: const Duration(seconds: 22),
      maxConnectionsPerHost: 10,
      userAgent: 'CustomUA',
      useCache: false,
      autoUncompress: false,
    );

    expect(identical(got, fake), isTrue);
    expect(seen, isNotNull);
    expect(seen!.connectTimeout, const Duration(seconds: 4));
    expect(seen!.idleTimeout, const Duration(seconds: 22));
    expect(seen!.maxConnectionsPerHost, 10);
    expect(seen!.userAgent, 'CustomUA');
    expect(seen!.useCache, isFalse);
    expect(seen!.autoUncompress, isFalse);
  });
}
