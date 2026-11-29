import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:video_player/title_grid_source.dart';

void main() {
  test('a stored title TMDB answers 404 for is skipped, not thrown', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.statusCode = 404;
      await request.response.close();
    });
    final catalogue = TmdbCatalogue(
      client: TmdbClient(
        http: ProviderHttp(),
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      ),
    );
    addTearDown(catalogue.dispose);

    final titles = await loadTmdbTitles(catalogue, [
      'tmdb:movie:1',
      'tmdb:tv:2:s1e1',
    ]);

    expect(titles, isEmpty);
  });
}
