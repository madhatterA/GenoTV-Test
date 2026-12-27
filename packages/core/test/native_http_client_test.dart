import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

void main() {
  tearDown(() {
    nativeHttpClientFactoryOverride = null;
  });

  test('resolveNativeHttpBackend maps each platform and forces io in tests', () {
    expect(
      resolveNativeHttpBackend(operatingSystem: 'macos', isTest: false),
      NativeHttpBackend.cupertino,
    );
    expect(
      resolveNativeHttpBackend(operatingSystem: 'ios', isTest: false),
      NativeHttpBackend.cupertino,
    );
    expect(
      resolveNativeHttpBackend(operatingSystem: 'tvos', isTest: false),
      NativeHttpBackend.cupertino,
    );
    expect(
      resolveNativeHttpBackend(operatingSystem: 'android', isTest: false),
      NativeHttpBackend.cronet,
    );
    expect(
      resolveNativeHttpBackend(operatingSystem: 'windows', isTest: false),
      NativeHttpBackend.io,
    );
    expect(
      resolveNativeHttpBackend(operatingSystem: 'linux', isTest: false),
      NativeHttpBackend.io,
    );
    // Headless test runs must never load native ObjC/JNI bindings.
    expect(
      resolveNativeHttpBackend(operatingSystem: 'macos', isTest: true),
      NativeHttpBackend.io,
    );
    expect(
      resolveNativeHttpBackend(operatingSystem: 'android', isTest: true),
      NativeHttpBackend.io,
    );
    expect(isHeadlessFlutterTest, isTrue);
    expect(resolveNativeHttpBackend(), NativeHttpBackend.io);
  });

  test('createNativeHttpClient falls back to IOClient in headless tests and completes GET', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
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
    final response = await client.get(
      Uri.parse('http://127.0.0.1:${server.port}/ping'),
    );
    expect(response.statusCode, HttpStatus.ok);
    expect(response.body, 'ok');
    expect(response.headers['x-ua'], 'GenoTV-Test/1.0');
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
