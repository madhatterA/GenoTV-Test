import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'MovieJavan includes enabled download mirrors and deduplicates URLs',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'moviejavan-variants',
      );
      addTearDown(() => directory.delete(recursive: true));
      final session = File('${directory.path}/session.json');
      await session.writeAsString('{"user_id":"fixture-user"}');
      final provider = _MovieJavan(sessionFile: session);
      addTearDown(provider.dispose);
      final specs = await provider.resolve(
        const MediaItem(
          id: 'moviejavan:movie:123',
          title: 'Movie',
          kind: MediaKind.movie,
        ),
      );
      expect(
        specs.map((spec) => spec.uri.host),
        unorderedEquals(['stream.example', 'download.example']),
      );
    },
  );
}

class _MovieJavan extends MovieJavanProvider {
  _MovieJavan({required File sessionFile})
    : super(
        http: ProviderHttp(),
        logger: MemoryLogger(),
        sessionFile: sessionFile,
      );

  @override
  Future<Map<String, dynamic>> detailOf(String itemId) async => {
    'enable_download': '1',
    'videos': [
      {'file_url': 'https://stream.example/movie.mkv', 'label': '1080p'},
    ],
    'download_links': [
      {
        'download_url': 'https://stream.example/movie.mkv',
        'resolution': '1080p',
      },
      {
        'download_url': 'https://download.example/movie.mkv',
        'resolution': '720p',
      },
    ],
  };
}
