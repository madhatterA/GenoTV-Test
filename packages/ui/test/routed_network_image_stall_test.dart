import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

// 1x1 PNG.
final Uint8List _png = Uint8List.fromList(const <int>[
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
  0x00,
  0x00,
  0x00,
  0x0d,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x01,
  0x08,
  0x06,
  0x00,
  0x00,
  0x00,
  0x1f,
  0x15,
  0xc4,
  0x89,
  0x00,
  0x00,
  0x00,
  0x0d,
  0x49,
  0x44,
  0x41,
  0x54,
  0x78,
  0x9c,
  0x63,
  0xf8,
  0xcf,
  0xc0,
  0xf0,
  0x1f,
  0x00,
  0x05,
  0x00,
  0x01,
  0xff,
  0x89,
  0x99,
  0x3d,
  0x1d,
  0x00,
  0x00,
  0x00,
  0x00,
  0x49,
  0x45,
  0x4e,
  0x44,
  0xae,
  0x42,
  0x60,
  0x82,
]);

void main() {
  connectionCapTest();
  // The first response stalls mid-body forever; the image must retry and load.
  testWidgets('a stalled artwork response is retried, never hangs', (
    tester,
  ) async {
    HttpOverrides.global = null; // flutter_test stubs every request with 400
    await tester.runAsync(() async {
      final saved = RoutedNetworkImage.fetchTimeout;
      RoutedNetworkImage.fetchTimeout = const Duration(milliseconds: 300);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        RoutedNetworkImage.fetchTimeout = saved;
        await server.close(force: true);
      });
      var hits = 0;
      server.listen((request) async {
        hits++;
        request.response.contentLength = _png.length;
        if (hits == 1) {
          request.response.add(_png.sublist(0, 10));
          await request.response.flush(); // then never finishes
          return;
        }
        request.response.add(_png);
        await request.response.close();
      });
      final done = Completer<void>();
      final stream = RoutedNetworkImage('http://127.0.0.1:${server.port}/a.png')
          .resolve(ImageConfiguration.empty);
      stream.addListener(
        ImageStreamListener(
          (_, _) => done.isCompleted ? null : done.complete(),
          onError: (e, _) => done.completeError(e),
        ),
      );
      await done.future.timeout(const Duration(seconds: 10));
      expect(hits, 2);
    });
  });

  // Several pictures load at once and two of them stall: replacing the dead
  // pool must not close the fresh pool again and fail every other picture
  // ("Client is closed").
  testWidgets('concurrent artwork loads survive a stalled pool', (
    tester,
  ) async {
    HttpOverrides.global = null;
    await tester.runAsync(() async {
      final saved = RoutedNetworkImage.fetchTimeout;
      RoutedNetworkImage.fetchTimeout = const Duration(milliseconds: 300);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        RoutedNetworkImage.fetchTimeout = saved;
        await server.close(force: true);
      });
      var hits = 0;
      server.listen((request) async {
        hits++;
        request.response.contentLength = _png.length;
        if (hits <= 2) {
          request.response.add(_png.sublist(0, 10));
          await request.response.flush();
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
        request.response.add(_png);
        await request.response.close();
      });
      final loads = <Future<void>>[];
      for (var i = 0; i < 6; i++) {
        final done = Completer<void>();
        RoutedNetworkImage('http://127.0.0.1:${server.port}/c$i.png')
            .resolve(ImageConfiguration.empty)
            .addListener(
              ImageStreamListener(
                (_, _) => done.isCompleted ? null : done.complete(),
                onError: (e, _) => done.completeError(e),
              ),
            );
        loads.add(done.future);
      }
      await Future.wait(loads).timeout(const Duration(seconds: 15));
    });
  });
}

void connectionCapTest() {
  test('picture client opens at most 6 connections per host', () async {
    HttpOverrides.global = null; // the test binding blocks real sockets
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final held = <HttpRequest>[];
    server.listen(held.add);
    final client = RoutedNetworkImage.newClient();
    expect(client.maxConnectionsPerHost, 6);
    for (var i = 0; i < 12; i++) {
      unawaited(
        client
            .getUrl(Uri.parse('http://127.0.0.1:${server.port}/$i'))
            .then((r) => r.close())
            .then((_) {}, onError: (Object _) {}),
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(held.length, 6);
    client.close(force: true);
    await server.close(force: true);
  });
}
