import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('live SubSource: key check, search movie/episode/title, download zip', () async {
    // The key comes from the gitignored .env and is never printed.
    final line = File('../../.env')
        .readAsLinesSync()
        .firstWhere((l) => l.startsWith('SUBSOURCE_API_KEY='));
    final key = line
        .substring(line.indexOf('=') + 1)
        .replaceAll(RegExp('^[\'"]|[\'"]\$'), '');
    final dir = await Directory.systemTemp.createTemp('subsource-live-');
    final http = ProviderHttp();
    final accounts = SubtitleAccounts(
      http: http,
      logger: MemoryLogger(),
      dir: dir,
    );
    try {
      await expectLater(
        accounts.saveKey(SubtitleAccounts.subsource, 'not-a-real-key'),
        throwsA(isA<ContentSourceFailure>()),
      );
      // ignore: avoid_print
      print('LIVE bad key rejected');
      await accounts.saveKey(SubtitleAccounts.subsource, key);
      final search = SubtitleSearch(
        accounts: accounts,
        http: http,
        logger: MemoryLogger(),
      );
      SubtitleResult? first;
      for (final (name, q) in [
        ('movie imdb', const SubtitleQuery(imdbId: 'tt0133093')),
        (
          'episode',
          const SubtitleQuery(imdbId: 'tt0903747', season: 1, episode: 1),
        ),
        ('title only', const SubtitleQuery(title: 'Heat', year: 1995)),
      ]) {
        final out = await search.search(q);
        final by = <String, int>{};
        for (final r in out.results) {
          by[r.language] = (by[r.language] ?? 0) + 1;
        }
        // ignore: avoid_print
        print(
          'LIVE $name: ${out.results.length} results $by failures=${out.failures.keys.toList()}',
        );
        expect(out.failures, isEmpty);
        expect(out.results, isNotEmpty);
        first ??= out.results.firstWhere((r) => r.language == 'en');
      }
      final file = await search.download(first!);
      // ignore: avoid_print
      print(
        'LIVE download ${file.name} ${file.bytes.length} bytes, zip=${file.bytes[0] == 0x50 && file.bytes[1] == 0x4b}',
      );
      expect(file.bytes.sublist(0, 2), [0x50, 0x4b]);
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
