import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

class _GatedHttp extends ProviderHttp {
  final gates = <Completer<void>>[];
  final calls = <Uri>[];
  int active = 0;
  int maxActive = 0;
  Object? failNext;

  @override
  Future<Object?> getJson(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
  }) async {
    calls.add(uri);
    active++;
    if (active > maxActive) maxActive = active;
    final gate = Completer<void>();
    gates.add(gate);
    try {
      await gate.future;
      if (failNext case final error?) {
        failNext = null;
        throw error;
      }
      return {'id': 1, 'title': 'T'};
    } finally {
      active--;
    }
  }
}

void main() {
  test(
    'same URL once, cached within TTL, errors not cached, at most 4 at once',
    () async {
      final http = _GatedHttp();
      addTearDown(http.close);
      var now = DateTime.utc(2026, 10, 14);
      final client = TmdbClient(http: http, clock: () => now);

      // Two callers, one request.
      final a = client.movie(1);
      final b = client.movie(1);
      await Future<void>.delayed(Duration.zero);
      expect(http.calls, hasLength(1));
      http.gates.last.complete();
      await Future.wait([a, b]);

      // Opening the title again: no request. After the 10 min TTL: one.
      await client.movie(1);
      expect(http.calls, hasLength(1));
      now = now.add(const Duration(minutes: 11));
      final c = client.movie(1);
      await Future<void>.delayed(Duration.zero);
      http.gates.last.complete();
      await c;
      expect(http.calls, hasLength(2));

      // A failure is not remembered.
      http.failNext = const ContentSourceFailure.invalidResponse();
      final failing = client.movie(2);
      await Future<void>.delayed(Duration.zero);
      http.gates.last.complete();
      await expectLater(failing, throwsA(isA<ContentSourceFailure>()));
      final retry = client.movie(2);
      await Future<void>.delayed(Duration.zero);
      http.gates.last.complete();
      await retry;
      expect(http.calls, hasLength(4));

      // Ten different titles: never more than 4 in flight (metadata bulkhead).
      final before = http.calls.length;
      final all = Future.wait([for (var i = 10; i < 20; i++) client.movie(i)]);
      for (var done = before; done < before + 10; done++) {
        await Future<void>.delayed(Duration.zero);
        http.gates[done].complete();
      }
      await all;
      expect(http.maxActive, 4);
    },
  );

  test(
    'discover cache keys separate kind, genres, sort, locale, and page',
    () async {
      final calls = <Uri>[];
      var currentLocale = 'en-US';
      final client = TmdbClient(
        http: ProviderHttp(),
        locale: () => currentLocale,
        fetchJson: (uri) async {
          calls.add(uri);
          final kind = uri.path.contains('/tv') ? 'tv' : 'movie';
          final genre = uri.queryParameters['with_genres'] ?? '';
          final sortBy = uri.queryParameters['sort_by'] ?? '';
          final page = uri.queryParameters['page'] ?? '1';
          final lang = uri.queryParameters['language'] ?? '';
          return {
            'page': int.parse(page),
            'total_pages': 3,
            'results': [
              {
                'id': calls.length,
                if (kind == 'tv') 'name': '$kind-$genre-$sortBy-$lang-p$page'
                else 'title': '$kind-$genre-$sortBy-$lang-p$page',
              },
            ],
          };
        },
      );

      final base = await client.titlePage(
        isTv: false,
        genreIds: [28],
        sort: 'popularity',
        page: 1,
      );
      // Same 5 dimensions hit cache without another fetch.
      final repeat = await client.titlePage(
        isTv: false,
        genreIds: [28],
        sort: 'popularity',
        page: 1,
      );
      expect(repeat.items.single.title, base.items.single.title);
      expect(calls, hasLength(1));

      // Change sort -> distinct cache key.
      final rated = await client.titlePage(
        isTv: false,
        genreIds: [28],
        sort: 'rating',
        page: 1,
      );
      // Change kind -> distinct cache key.
      final tv = await client.titlePage(
        isTv: true,
        genreIds: [28],
        sort: 'popularity',
        page: 1,
      );
      // Change genres -> distinct cache key.
      final drama = await client.titlePage(
        isTv: false,
        genreIds: [18],
        sort: 'popularity',
        page: 1,
      );
      // Change page -> distinct cache key.
      final page2 = await client.titlePage(
        isTv: false,
        genreIds: [28],
        sort: 'popularity',
        page: 2,
      );
      // Change locale -> distinct cache key.
      currentLocale = 'fa-IR';
      final farsi = await client.titlePage(
        isTv: false,
        genreIds: [28],
        sort: 'popularity',
        page: 1,
      );

      expect(calls, hasLength(6));
      expect(
        {
          base.items.single.title,
          rated.items.single.title,
          tv.items.single.title,
          drama.items.single.title,
          page2.items.single.title,
          farsi.items.single.title,
        },
        hasLength(6),
      );
    },
  );

  test(
    'S45: TmdbClient stores _etag inside disk JSON payload, sends If-None-Match on refresh, and revalidates in place on 304',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('tmdb-etag-');
      addTearDown(() => tempDir.delete(recursive: true));
      final disk = JsonDiskCache(tempDir, MemoryLogger(), maxBytes: 1 << 20);
      final seenIfNoneMatch = <String?>[];
      final seenStatuses = <int>[];

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final inm = req.headers.value(HttpHeaders.ifNoneMatchHeader);
        seenIfNoneMatch.add(inm);
        if (inm == 'W/"movie-603-v1"') {
          seenStatuses.add(HttpStatus.notModified);
          req.response
            ..statusCode = HttpStatus.notModified
            ..headers.set(HttpHeaders.etagHeader, 'W/"movie-603-v1"');
          await req.response.close();
          return;
        }
        seenStatuses.add(HttpStatus.ok);
        final payload = gzip.encode(
          utf8.encode(
            jsonEncode({
              'id': 603,
              'title': 'The Matrix',
              'release_date': '1999-03-31',
              'external_ids': {'imdb_id': 'tt0133093'},
            }),
          ),
        );
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..headers.set(HttpHeaders.contentEncodingHeader, 'gzip')
          ..headers.set(HttpHeaders.etagHeader, 'W/"movie-603-v1"')
          ..add(payload);
        await req.response.close();
      });

      var now = DateTime.now();
      final http = ProviderHttp();
      addTearDown(http.close);
      final client = TmdbClient(
        http: http,
        baseUrl: Uri.parse('http://127.0.0.1:${server.port}$cataloguePath'),
        disk: disk,
        clock: () => now,
      );
      addTearDown(client.close);

      // 1. Cold fetch stores body + `_etag` in JsonDiskCache without modifying JsonDiskCache.
      final first = await client.movie(603);
      expect(first.title, 'The Matrix');
      expect(first.imdbId, 'tt0133093');
      expect(seenIfNoneMatch, [null]);
      expect(seenStatuses, [200]);

      // Verify `_etag` was saved inside the cached JSON payload on disk.
      final cached = await disk.read(
        '/movie/603?append_to_response=external_ids,credits,keywords&language=en-US',
      );
      expect(cached, isNotNull);
      expect((cached!.json as Map)['_etag'], 'W/"movie-603-v1"');

      // 2. Advance past the 12h fresh TTL (still within 30d keep) so SWR triggers
      // a background conditional refresh with `If-None-Match: W/"movie-603-v1"`.
      now = now.add(const Duration(hours: 13));
      final second = await client.movie(603);
      expect(second.title, 'The Matrix');
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(seenIfNoneMatch, [null, 'W/"movie-603-v1"']);
      expect(seenStatuses, [200, 304]);

      // Cached payload still preserves `_etag` after 304 refresh.
      final refreshed = await disk.read(
        '/movie/603?append_to_response=external_ids,credits,keywords&language=en-US',
      );
      expect(refreshed, isNotNull);
      expect((refreshed!.json as Map)['_etag'], 'W/"movie-603-v1"');
      expect((refreshed.json as Map)['title'], 'The Matrix');
    },
  );
}
