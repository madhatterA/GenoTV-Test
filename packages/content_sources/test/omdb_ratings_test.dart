import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late HttpServer server;
  late Directory dir;
  late MemoryLogger logger;
  Map<String, Object?> body = {};
  Map<String, String> lastQuery = {};
  int statusCode = 200;
  int requests = 0;
  Completer<void>? gate;
  int failFirstN = 0;

  setUp(() async {
    statusCode = 200;
    requests = 0;
    gate = null;
    failFirstN = 0;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests++;
      lastQuery = request.uri.queryParameters;
      if (gate != null) {
        await gate!.future;
      }
      if (failFirstN > 0) {
        failFirstN--;
        request.response.statusCode = 503;
        await request.response.close();
        return;
      }
      request.response.statusCode = statusCode;
      request.response.write(jsonEncode(body));
      await request.response.close();
    });
    dir = await Directory.systemTemp.createTemp('omdb-test');
    logger = MemoryLogger();
  });

  tearDown(() async {
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  OmdbRatings client({DateTime Function()? now}) {
    return OmdbRatings(
      http: ProviderHttp(),
      logger: logger,
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}/'),
      now: now,
      scheduler: ResilientHttpScheduler.metadata(
        now: now,
        sleep: (_) async {},
      ),
    );
  }

  test('returns IMDb and Rotten Tomatoes by imdb id', () async {
    body = {
      'Response': 'True',
      'imdbRating': '8.8',
      'Ratings': [
        {'Source': 'Internet Movie Database', 'Value': '8.8/10'},
        {'Source': 'Rotten Tomatoes', 'Value': '87%'},
      ],
    };
    final r = await client().ratings('tt1375666');
    expect(r.imdb, '8.8');
    expect(r.rottenTomatoes, '87%');
    // Keyless: the backup proxy adds the key (BACKUP_PROXY.md).
    expect(lastQuery, {'i': 'tt1375666'});
  });

  test('only one score present shows only that one', () async {
    body = {
      'Response': 'True',
      'imdbRating': 'N/A',
      'Ratings': [
        {'Source': 'Rotten Tomatoes', 'Value': '91%'},
      ],
    };
    final r = await client().ratings('tt1');
    expect(r.imdb, isNull);
    expect(r.rottenTomatoes, '91%');
  });

  test('OMDb error response gives empty ratings and a warning', () async {
    body = {'Response': 'False', 'Error': 'Invalid API key!'};
    final r = await client().ratings('tt1');
    expect(r.isEmpty, isTrue);
    expect(
      logger.records.any(
        (e) =>
            e.level == LogLevel.warn && e.message.contains('Invalid API key'),
      ),
      isTrue,
    );
  });

  test(
    'Not found is cached negatively in memory for 24h, issues 0 retries, and logs at DEBUG',
    () async {
      var now = DateTime.utc(2026, 12, 16, 12);
      body = {'Response': 'False', 'Error': 'Not found'};
      final omdb = client(now: () => now);

      for (var i = 0; i < 10; i++) {
        final r = await omdb.ratings('tt21357150');
        expect(r.isEmpty, isTrue);
      }
      expect(requests, 1);
      expect(
        logger.records.where((e) => e.level == LogLevel.warn),
        isEmpty,
      );
      expect(
        logger.records.where(
          (e) =>
              e.level == LogLevel.debug && e.message.contains('tt21357150'),
        ),
        hasLength(1),
      );

      // Expires after 24h.
      now = now.add(const Duration(hours: 25));
      await omdb.ratings('tt21357150');
      expect(requests, 2);
    },
  );

  test(
    'HTTP 404 is cached negatively with 0 retries and logged at DEBUG',
    () async {
      statusCode = 404;
      final omdb = client();
      expect((await omdb.ratings('tt4040404')).isEmpty, isTrue);
      expect((await omdb.ratings('tt4040404')).isEmpty, isTrue);
      expect(requests, 1);
      expect(logger.records.where((e) => e.level == LogLevel.warn), isEmpty);
    },
  );

  test('duplicate concurrent in-flight IMDb queries coalesce into 1 HTTP call', () async {
    body = {'Response': 'False', 'Error': 'Not found'};
    gate = Completer<void>();
    final omdb = client();

    final pending = Future.wait([
      for (var i = 0; i < 6; i++) omdb.ratings('tt9999999'),
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(requests, 1);
    gate!.complete();
    final results = await pending;
    expect(results, hasLength(6));
    expect(results.every((r) => r.isEmpty), isTrue);
    expect(requests, 1);
  });

  test('transient 503 uses bounded retry and recovers on retry', () async {
    failFirstN = 1;
    body = {'Response': 'True', 'imdbRating': '7.9'};
    final omdb = client();
    final r = await omdb.ratings('tt5030503');
    expect(r.imdb, '7.9');
    expect(requests, 2);
  });
}
