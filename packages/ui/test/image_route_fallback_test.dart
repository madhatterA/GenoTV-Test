import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/src/components/routed_network_image.dart';

void main() {
  test('failed image route is avoided on the next image', () async {
    final first = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final second = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var firstCalls = 0;
    var secondCalls = 0;
    first.listen((r) {
      firstCalls++;
      r.response.statusCode = 503;
      r.response.close();
    });
    second.listen((r) {
      secondCalls++;
      r.response.headers.contentType = ContentType('image', 'jpeg');
      r.response.add([1, 2, 3]);
      r.response.close();
    });
    final table = RouteTable()
      ..define(imgTarget, [
        'http://127.0.0.1:${first.port}',
        'http://127.0.0.1:${second.port}',
      ]);
    final client = HttpClient();
    RoutedNetworkImage.useRoutes(table);
    try {
      expect(await RoutedNetworkImage.fetchTmdb(client, '/t/p/w92/a.jpg'), [
        1,
        2,
        3,
      ]);
      expect(await RoutedNetworkImage.fetchTmdb(client, '/t/p/w92/b.jpg'), [
        1,
        2,
        3,
      ]);
      // P07 bounded retries perform 1 initial + 2 retries = 3 attempts on 503
      // before marking the route failed and falling back to second.
      expect(firstCalls, 3);
      expect(secondCalls, 2);
    } finally {
      client.close(force: true);
      RoutedNetworkImage.useRoutes(
        RouteTable()..define(imgTarget, imageRoutes),
      );
      await first.close(force: true);
      await second.close(force: true);
    }
  });
}
