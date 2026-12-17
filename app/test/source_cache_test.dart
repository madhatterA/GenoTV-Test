import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/source_cache.dart';

final class _Provider implements SourceProvider {
  int calls = 0;
  @override
  String get id => 'source-a';
  @override
  String get displayName => 'Source A';
  @override
  Future<MediaPage> browse(BrowseQuery query) async =>
      MediaPage(items: [], hasMore: false);
  @override
  Future<MediaPage> search(String query, {int limit = 50}) async =>
      MediaPage(items: [], hasMore: false);
  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async {
    calls++;
    return <SourceSpec>[
      SourceSpec(
        kind: SourceKind.hlsUrl,
        uri: Uri.parse('https://a/master.m3u8'),
        headers: const {'Referer': 'https://a/'},
        quality: '1080p',
        label: 'Site: Movy\nMovy 1080p',
        fileHint: 'Movy 1080p',
      ),
    ];
  }

  @override
  Future<void> dispose() async {}
}

void main() {
  const movie = MediaItem(id: 'tmdb:1', title: 'M', kind: MediaKind.movie);

  test(
    'saved list is reused, forget reloads, 7-day-old list expires',
    () async {
      final dir = Directory.systemTemp.createTempSync('source_cache_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final cache = SourceCache(dir, MemoryLogger());
      final inner = _Provider();
      final provider = CachedSourceProvider(inner, cache);

      final first = await provider.resolve(movie);
      final second = await provider.resolve(movie);
      expect(inner.calls, 1);
      expect(second.single.uri, first.single.uri);
      expect(second.single.headers, {'Referer': 'https://a/'});
      expect(second.single.label, 'Site: Movy\nMovy 1080p');
      expect(second.single.kind, SourceKind.hlsUrl);

      await cache.forget('source-a', movie);
      await provider.resolve(movie);
      expect(inner.calls, 2);

      final file = dir.listSync().whereType<File>().single;
      file.setLastModifiedSync(
        DateTime.now().subtract(const Duration(days: 8)),
      );
      await provider.resolve(movie);
      expect(inner.calls, 3);
    },
  );

  group('C5 lifetime and size', () {
    late Directory dir;
    late SourceCache cache;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('source_cache_c5_');
      addTearDown(() => dir.deleteSync(recursive: true));
      cache = SourceCache(dir, MemoryLogger());
    });
    SourceSpec spec(SourceKind kind) =>
        SourceSpec(kind: kind, uri: Uri.parse('magnet:?xt=urn:btih:abc'));
    void age(String id, Duration by) => File(
      dir
          .listSync()
          .whereType<File>()
          .firstWhere((f) => f.path.contains(id))
          .path,
    ).setLastModifiedSync(DateTime.now().subtract(by));

    test('a torrent-only list survives 3 days, a list with a direct link is gone after 25 h', () async {
      const a = MediaItem(id: 'torrents', title: 'T', kind: MediaKind.movie);
      const b = MediaItem(id: 'direct', title: 'D', kind: MediaKind.movie);
      await cache.write('p', a, [spec(SourceKind.torrentMagnet)]);
      await cache.write('p', b, [
        spec(SourceKind.torrentMagnet),
        spec(SourceKind.httpUrl),
      ]);
      age('torrents', const Duration(days: 3));
      age('direct', const Duration(hours: 25));
      expect(await cache.read('p', a), isNotNull);
      expect(await cache.read('p', b), isNull);
      expect(dir.listSync().whereType<File>(), hasLength(1)); // direct deleted

      await cache.write('p', b, [spec(SourceKind.hlsUrl)]);
      age('direct', const Duration(hours: 23));
      expect(await cache.read('p', b), isNotNull);
    });

    test('prune uses the same rule and the 5 MB limit removes the oldest', () async {
      const direct = MediaItem(id: 'direct', title: 'D', kind: MediaKind.movie);
      await cache.write('p', direct, [spec(SourceKind.httpUrl)]);
      age('direct', const Duration(hours: 30));
      // Three torrent lists of about 2 MB each (a long label), different ages.
      final big = 'x' * (2 * 1024 * 1024);
      for (final (i, days) in [(1, 3), (2, 2), (3, 1)]) {
        await cache.write(
          'p',
          MediaItem(id: 'big$i', title: 'B', kind: MediaKind.movie),
          [
            SourceSpec(
              kind: SourceKind.torrentMagnet,
              uri: Uri.parse('magnet:?xt=urn:btih:abc'),
              label: big,
            ),
          ],
        );
        age('big$i', Duration(days: days));
      }
      await cache.prune();
      final names = dir
          .listSync()
          .whereType<File>()
          .map((f) => f.path)
          .toList();
      expect(names.any((n) => n.contains('direct')), isFalse);
      expect(names.any((n) => n.contains('big1')), isFalse); // oldest dropped
      expect(names, hasLength(2));
    });
  });

  test('bytes counts saved lists; clear deletes them and reports the size', () async {
    final dir = Directory.systemTemp.createTempSync('source-cache-clear');
    addTearDown(() => dir.deleteSync(recursive: true));
    final cache = SourceCache(dir, MemoryLogger());
    expect(await cache.bytes(), 0);
    await CachedSourceProvider(_Provider(), cache).resolve(movie);
    final size = await cache.bytes();
    expect(size, greaterThan(0));
    expect(await cache.clear(), size);
    expect(await cache.bytes(), 0);
  });

  test(
    'empty resolve results are never cached and previously poisoned empty files are treated as a miss',
    () async {
      final dir = Directory.systemTemp.createTempSync('source_cache_empty_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final cache = SourceCache(dir, MemoryLogger());
      final inner = _ToggleProvider();
      final provider = CachedSourceProvider(inner, cache);

      // First call returns empty list -> must NOT write to disk.
      inner.returnEmpty = true;
      expect(await provider.resolve(movie), isEmpty);
      expect(dir.listSync().whereType<File>(), isEmpty);

      // Second call re-invokes inner provider instead of hitting cache.
      inner.returnEmpty = false;
      final recovered = await provider.resolve(movie);
      expect(inner.calls, 2);
      expect(recovered, hasLength(1));

      // Simulate a previously poisoned empty list written to disk on an older build.
      await cache.write(inner.id, movie, const []);
      expect(await cache.read(inner.id, movie), isNull);
      expect(dir.listSync().whereType<File>(), isEmpty);

      // CachedSourceProvider also treats a pre-existing poisoned empty file as a miss.
      await cache.write(inner.id, movie, const []);
      final refreshed = await provider.resolve(movie);
      expect(inner.calls, 3);
      expect(refreshed, hasLength(1));
    },
  );
}

final class _ToggleProvider implements SourceProvider {
  int calls = 0;
  bool returnEmpty = false;

  @override
  String get id => 'torrents';
  @override
  String get displayName => 'Torrents';
  @override
  Future<MediaPage> browse(BrowseQuery query) async =>
      MediaPage(items: [], hasMore: false);
  @override
  Future<MediaPage> search(String query, {int limit = 50}) async =>
      MediaPage(items: [], hasMore: false);
  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async {
    calls++;
    if (returnEmpty) return const [];
    return <SourceSpec>[
      SourceSpec(
        kind: SourceKind.torrentMagnet,
        uri: Uri.parse('magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'),
        label: 'Movie 1080p',
      ),
    ];
  }

  @override
  Future<void> dispose() async {}
}
