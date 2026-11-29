import 'dart:convert';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('large JSON responses preserve nested data for GET and POST', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final http = ProviderHttp();
    addTearDown(http.close);
    final expected = {
      'items': List.generate(2000, (i) => {'id': i, 'title': 'Movie $i'}),
      'next': null,
    };
    final body = jsonEncode(expected);
    expect(body.length, greaterThan(50 * 1024));
    server.listen((request) async {
      await request.drain<void>();
      request.response.write(body);
      await request.response.close();
    });
    final uri = Uri.parse('http://127.0.0.1:${server.port}/list');
    expect(await http.getJson(uri), expected);
    expect(await http.postForm(uri, {'query': 'movie'}), expected);
    expect(await http.postJson(uri, {'query': 'movie'}), expected);
  });
}
