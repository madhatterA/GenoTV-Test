import 'dart:convert';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

// Fixture of the SubSource API (subsource.net/api-docs, header X-API-Key).
void main() {
  late HttpServer server;
  late Directory dir;
  late SubtitleAccounts accounts;
  late SubtitleSearch search;
  final seen = <String>[];

  Map<String, Object?> sub(int id, String lang, String release, int d) => {
    'subtitleId': id,
    'language': lang,
    'releaseInfo': [release],
    'hearingImpaired': false,
    'downloads': d,
    'contributors': [
      {'id': 1, 'displayname': 'someone'},
    ],
  };

  setUp(() async {
    seen.clear();
    dir = await Directory.systemTemp.createTemp('subsource-');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      seen.add(request.uri.toString());
      final out = request.response;
      if (request.headers.value('X-API-Key') != 'good') {
        out.statusCode = 401;
        out.write('{"error":"Invalid API key"}');
      } else if (request.uri.path == '/ss/movies/search') {
        out.write(
          jsonEncode({
            'success': true,
            'data': [
              {'movieId': 26604, 'type': 'tvseries', 'season': 1},
            ],
          }),
        );
      } else if (request.uri.path == '/ss/subtitles') {
        out.write(
          jsonEncode({
            'success': true,
            'data': [
              sub(1, 'farsi_persian', 'Show.S01E01.720p.HDTV', 50),
              sub(2, 'english', 'Show.S01E01.1080p.WEB-DL', 90),
              sub(3, 'english', 'Show.S01E02.1080p.WEB-DL', 99),
              sub(4, 'english', 'Show.S01.Complete.BluRay', 10),
              sub(5, 'german', 'Show.S01E01.German', 5),
            ],
          }),
        );
      } else if (request.uri.path == '/ss/subtitles/1/download') {
        out.headers.contentType = ContentType.binary;
        out.add([0x50, 0x4b, 3, 4]);
      } else {
        out.statusCode = 404;
      }
      await out.close();
    });
    accounts = SubtitleAccounts(
      http: ProviderHttp(),
      logger: MemoryLogger(),
      dir: dir,
      subsourceRoot: Uri.parse('http://127.0.0.1:${server.port}/ss'),
    );
    search = SubtitleSearch(
      accounts: accounts,
      http: ProviderHttp(),
      logger: MemoryLogger(),
    );
  });
  tearDown(() async {
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  test('a bad key is rejected and not saved; a good one is saved', () async {
    await expectLater(
      accounts.saveKey(SubtitleAccounts.subsource, 'bad'),
      throwsA(isA<ContentSourceFailure>()),
    );
    expect(await accounts.signedIn(SubtitleAccounts.subsource), isFalse);
    await accounts.saveKey(SubtitleAccounts.subsource, 'good');
    expect(await accounts.signedIn(SubtitleAccounts.subsource), isTrue);
  });

  test('episode search maps languages, drops other episodes, downloads the zip',
      () async {
    await accounts.saveKey(SubtitleAccounts.subsource, 'good');
    seen.clear();
    final out = await search.search(
      const SubtitleQuery(
        imdbId: 'tt0903747',
        season: 1,
        episode: 1,
        fileName: 'Show.S01E01.720p.HDTV.mkv',
      ),
    );
    expect(seen.first, contains('searchType=imdb'));
    expect(seen.first, contains('imdb=tt0903747'));
    expect(seen.first, contains('season=1'));
    expect(seen[1], contains('movieId=26604'));
    expect(seen[1], contains('language=farsi_persian%2Cenglish'));
    final mine = out.results
        .where((r) => r.service == SubtitleAccounts.subsource)
        .toList();
    // E01 fa + E01 en + the season pack; E02 and German are gone.
    expect(
      mine.map((r) => '${r.language}:${r.ref}').toSet(),
      {'fa:1', 'en:2', 'en:4'},
    );
    final file = await search.download(mine.firstWhere((r) => r.ref == '1'));
    expect(file.bytes, [0x50, 0x4b, 3, 4]);
    expect(file.name, endsWith('.zip'));
  });
}
