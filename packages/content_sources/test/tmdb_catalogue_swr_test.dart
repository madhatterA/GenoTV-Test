import 'dart:async';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';

class _ControlledHttp extends ProviderHttp {
  final calls = <String>[];
  final gates = <int, Completer<Object?>>{};
  Object? Function(Uri uri, int callIndex)? handler;

  @override
  Future<Object?> getJson(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
  }) async {
    calls.add(uri.path);
    final idx = calls.length;
    final gate = gates[idx];
    if (gate != null) return gate.future;
    if (handler != null) return handler!(uri, idx);
    final id = int.parse(uri.pathSegments.last);
    return <String, dynamic>{
      'kind': 'movie',
      'tmdb_id': id,
      'title': 'Movie $id (#$idx)',
      'overview': 'Overview $idx',
      'credits': <String, dynamic>{
        'cast': <Map<String, dynamic>>[
          <String, dynamic>{
            'tmdb_person_id': 287,
            'name': 'Brad Pitt',
            'character': 'Tyler Durden',
            'profile_path': '/brad.jpg',
          },
          <String, dynamic>{
            'name': 'No Photo Actor',
            'character': 'Extra',
            'profile_path': '',
          },
        ],
      },
    };
  }
}

void main() {
  test('SWR cache serves fresh entries, exposes stale via peekDetails, and revalidates', () async {
    var now = DateTime.utc(2026, 12, 26, 12, 0);
    final http = _ControlledHttp();
    final catalogue = TmdbCatalogue(
      client: TmdbClient(http: http, clock: () => now),
      detailsTtl: const Duration(minutes: 5),
      clock: () => now,
    );
    const item = MediaItem(
      id: 'tmdb:movie:550',
      title: 'Fight Club',
      kind: MediaKind.movie,
      tmdbId: 550,
    );

    final first = await catalogue.details(item);
    expect(first.overview, 'Overview 1');
    expect(catalogue.isDetailsFresh(item.id), isTrue);
    expect(catalogue.peekDetails(item.id)?.overview, 'Overview 1');
    // Cast image path parses cleanly onto img.genotv.net w185 profile URL.
    expect(
      catalogue.imageUrl(first.people.first.profilePath, TmdbImageSize.profile),
      Uri.parse('https://img.genotv.net/t/p/w185/brad.jpg'),
    );
    expect(
      catalogue.imageUrl(first.people[1].profilePath, TmdbImageSize.profile),
      isNull,
    );

    // Within TTL: served from SWR cache with zero extra HTTP calls.
    final second = await catalogue.details(item);
    expect(second.overview, 'Overview 1');
    expect(http.calls, hasLength(1));

    // Past TTL: peekDetails still returns stale entry immediately; isDetailsFresh is false.
    now = now.add(const Duration(minutes: 15));
    expect(catalogue.isDetailsFresh(item.id), isFalse);
    expect(catalogue.peekDetails(item.id)?.overview, 'Overview 1');

    // Silent background revalidation updates SWR cache.
    final refreshed = await catalogue.revalidateDetails(item);
    expect(refreshed?.overview, 'Overview 2');
    expect(catalogue.isDetailsFresh(item.id), isTrue);
    expect(catalogue.peekDetails(item.id)?.overview, 'Overview 2');
    expect(http.calls, hasLength(2));
  });

  test('details falls back to stale SWR entry on transient network error', () async {
    var now = DateTime.utc(2026, 12, 26, 12, 0);
    final http = _ControlledHttp();
    final catalogue = TmdbCatalogue(
      client: TmdbClient(http: http, clock: () => now),
      detailsTtl: const Duration(minutes: 5),
      clock: () => now,
    );
    const item = MediaItem(
      id: 'tmdb:movie:603',
      title: 'The Matrix',
      kind: MediaKind.movie,
      tmdbId: 603,
    );

    final first = await catalogue.details(item);
    expect(first.overview, 'Overview 1');

    now = now.add(const Duration(minutes: 15));
    http.handler = (_, _) => throw const ContentSourceFailure.network();
    final fallback = await catalogue.details(item);
    expect(fallback.overview, 'Overview 1');
  });

  test('prefetchDetails deduplicates, caps concurrency at 2, and swallows errors', () async {
    final http = _ControlledHttp();
    http.gates[1] = Completer<Object?>();
    http.gates[2] = Completer<Object?>();
    final catalogue = TmdbCatalogue(client: TmdbClient(http: http));

    MediaItem movie(int id) => MediaItem(
      id: 'tmdb:movie:$id',
      title: 'Movie $id',
      kind: MediaKind.movie,
      tmdbId: id,
    );

    catalogue.prefetchDetails(movie(1));
    catalogue.prefetchDetails(movie(1)); // duplicate ignored
    catalogue.prefetchDetails(movie(2));
    catalogue.prefetchDetails(movie(3)); // over concurrency cap (2)
    await Future<void>.delayed(Duration.zero);

    expect(http.calls, ['/api/title/movie/1', '/api/title/movie/2']);

    // One completes with error (must remain silent), freeing a slot.
    http.gates[1]!.completeError(const ContentSourceFailure.network());
    http.gates[2]!.complete(<String, dynamic>{
      'kind': 'movie',
      'tmdb_id': 2,
      'title': 'Movie 2',
      'overview': 'Done',
    });
    await Future<void>.delayed(Duration.zero);

    // Slot freed: movie 3 can now prefetch.
    catalogue.prefetchDetails(movie(3));
    await Future<void>.delayed(Duration.zero);
    expect(http.calls, [
      '/api/title/movie/1',
      '/api/title/movie/2',
      '/api/title/movie/3',
    ]);
  });
}
