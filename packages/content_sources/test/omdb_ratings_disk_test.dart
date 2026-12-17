import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

class _Http extends ProviderHttp {
  int calls = 0;
  Map<String, Object?> answer = {
    'Response': 'True',
    'imdbRating': '8.8',
    'Ratings': [
      {'Source': 'Rotten Tomatoes', 'Value': '79%'},
    ],
  };

  @override
  Future<Object?> getJson(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
  }) async {
    calls++;
    return answer;
  }
}

void main() {
  late Directory dir;
  late _Http http;
  late MemoryLogger log;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('omdb_disk_');
    http = _Http();
    addTearDown(() {
      http.close();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    log = MemoryLogger();
  });

  OmdbRatings make() => OmdbRatings(
    http: http,
    logger: log,
    disk: JsonDiskCache(dir, log, maxBytes: 1 << 20),
    scheduler: ResilientHttpScheduler.metadata(sleep: (_) async {}),
  );
  File file() => dir.listSync().whereType<File>().singleWhere(
    (f) => f.path.endsWith('.gz'),
  );

  test('second lookup (new instance) makes no call', () async {
    expect((await make().ratings('tt0137523')).imdb, '8.8');
    final again = await make().ratings('tt0137523');
    expect(again.imdb, '8.8');
    expect(again.rottenTomatoes, '79%');
    expect(http.calls, 1);
  });

  test('empty result is kept 1 day, asked again after', () async {
    http.answer = {'Response': 'True', 'imdbRating': 'N/A'};
    expect((await make().ratings('tt1')).isEmpty, isTrue);
    expect((await make().ratings('tt1')).isEmpty, isTrue);
    expect(http.calls, 1);
    file().setLastModifiedSync(
      DateTime.now().subtract(const Duration(hours: 25)),
    );
    await make().ratings('tt1');
    expect(http.calls, 2);
  });

  test('a score is fresh for 7 days; auth refusal is not saved', () async {
    await make().ratings('tt2');
    file().setLastModifiedSync(
      DateTime.now().subtract(const Duration(days: 6)),
    );
    await make().ratings('tt2');
    expect(http.calls, 1);
    file().setLastModifiedSync(
      DateTime.now().subtract(const Duration(days: 8)),
    );
    await make().ratings('tt2');
    expect(http.calls, 2);
    http.answer = {'Response': 'False', 'Error': 'Invalid API key!'};
    await make().ratings('tt3');
    await make().ratings('tt3');
    expect(http.calls, 4);
  });

  test(
    'Not found is persisted on disk for 24h across restarts (strictly 1 HTTP call, 0 retries)',
    () async {
      http.answer = {'Response': 'False', 'Error': 'Not found'};
      final first = make();
      expect((await first.ratings('tt21357150')).isEmpty, isTrue);
      // Back-to-back lookup on same instance hits memory negative cache.
      expect((await first.ratings('tt21357150')).isEmpty, isTrue);
      // Fresh instance simulating app restart hits disk negative cache.
      final restarted = make();
      expect((await restarted.ratings('tt21357150')).isEmpty, isTrue);
      expect(http.calls, 1);
      expect(log.records.where((r) => r.level == LogLevel.warn), isEmpty);

      // Expires after 24h and re-queries cleanly.
      file().setLastModifiedSync(
        DateTime.now().subtract(const Duration(hours: 25)),
      );
      await make().ratings('tt21357150');
      expect(http.calls, 2);
    },
  );
}
