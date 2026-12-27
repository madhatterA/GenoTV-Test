import 'package:contracts/contracts.dart';
import 'package:contracts/fakes/fake_repositories.dart';
import 'package:contracts/fakes/fake_stream_source.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart' show DownloadItem, DownloadKeep;
import 'package:video_player/downloads_view.dart';
import 'package:video_player/stream_cache_key.dart';

class _Bytes extends FakeStreamSource {
  @override
  Future<({int have, int? total})> cachedBytes(String sourceKey) async =>
      sourceKey.endsWith('empty') ? (have: 0, total: 100) : (have: 50, total: 100);
}

void main() {
  StreamLibraryEntry row(String key, String mediaId, int at) => StreamLibraryEntry(
    cacheKey: key,
    mediaId: mediaId,
    title: 'Show',
    season: 1,
    episode: 2,
    providerId: 'source-a',
    providerName: 'Source A',
    streamLabel: '720p',
    sourceKey: 'httpUrl|key:$key',
    updatedAt: DateTime.fromMillisecondsSinceEpoch(at, isUtc: true),
  );

  test('rows with bytes on disk are listed at their percentage, empty ones are not', () async {
    final library = FakeStreamLibraryRepository();
    await library.upsert(row('a', 'tmdb:tv:2:s1e2', 2));
    await library.upsert(row('empty', 'tmdb:movie:1', 1));
    final items = await loadDownloads(library: library, streamSource: _Bytes());
    expect(items, hasLength(1));
    expect(items.single.fraction, 0.5);
    expect(items.single.providerName, 'Source A');
    expect(downloadTitle(items.single).id, 'tmdb:tv:2');
  });

  group('delete', () {
    test('delete removes the bytes and the row; a playing stream is refused and kept', () async {
      final library = FakeStreamLibraryRepository();
      await library.upsert(row('a', 'tmdb:tv:2:s1e2', 2));
      await library.upsert(row('b', 'tmdb:tv:2:s1e3', 1));
      final source = FakeStreamSource()..playingKeys.add('httpUrl|key:b');
      final items = await loadDownloads(library: library, streamSource: _Bytes());
      final byKey = {for (final i in items) i.cacheKey: i};
      expect(
        await deleteDownload(item: byKey['b']!, library: library, streamSource: source, playingMessage: 'playing'),
        'playing',
      );
      expect((await library.all()).map((r) => r.cacheKey), containsAll(['a', 'b']));
      expect(
        await deleteDownload(item: byKey['a']!, library: library, streamSource: source, playingMessage: 'playing'),
        isNull,
      );
      expect(source.deleted, ['httpUrl|key:a']);
      expect((await library.all()).map((r) => r.cacheKey), ['b']);
    });

    test('delete all keeps only the playing stream', () async {
      final library = FakeStreamLibraryRepository();
      for (final k in ['a', 'b', 'c']) {
        await library.upsert(row(k, 'tmdb:tv:2:s1e2', 1));
      }
      final source = FakeStreamSource()..playingKeys.add('httpUrl|key:b');
      expect(
        await deleteAllDownloads(library: library, streamSource: source, playingMessage: 'playing'),
        'playing',
      );
      expect(source.deleted, ['httpUrl|key:a', 'httpUrl|key:c']);
      expect((await library.all()).map((r) => r.cacheKey), ['b']);
    });
  });

  group('kept downloads', () {
    test('a kept stream is listed with its progress and speed, even before its coverage file exists', () async {
      final library = FakeStreamLibraryRepository();
      await library.upsert(row('empty', 'tmdb:movie:1', 1));
      final source = _Keeping();
      final items = await loadDownloads(library: library, streamSource: source);
      expect(items.single.keep, DownloadKeep.downloading);
      expect(items.single.have, 40);
      expect(items.single.total, 100);
      expect(items.single.bytesPerSecond, 4096);
    });

    test('keep downloading starts on the open stream and stops on request (fake backend)', () async {
      final source = FakeStreamSource();
      final spec = SourceSpec(kind: SourceKind.httpUrl, uri: Uri.parse('http://x/a.mkv'), expectedBytes: 100);
      expect(await source.keepDownloading(spec), isTrue);
      expect(source.keeping.keys, [deriveSourceKey(spec)]);
      await source.stopKeeping(deriveSourceKey(spec));
      expect(source.keeping, isEmpty);
    });
  });

  group('external deletion reconciliation', () {
    test('removes entries whose files were deleted externally while preserving present ones', () async {
      final library = FakeStreamLibraryRepository();
      await library.upsert(row('empty', 'tmdb:movie:1', 1));
      await library.upsert(row('kept', 'tmdb:tv:2:s1e2', 2));
      final settings = MemorySettingsStore();
      final keptStore = KeptDownloadsStore(settings)..load();
      await keptStore.markCompleted('httpUrl|key:empty', 'empty');
      await keptStore.markCompleted('httpUrl|key:kept', 'kept');
      final source = _SelectiveBytes({'httpUrl|key:kept': (have: 100, total: 100)});

      final removed = await reconcileDownloads(
        library: library,
        streamSource: source,
        keptStore: keptStore,
      );
      expect(removed, 1);
      expect((await library.all()).map((r) => r.cacheKey), ['kept']);
      expect(keptStore.keys, {'httpUrl|key:kept'});
    });
  });

  group('download retention auto-delete', () {
    test('default retention is 7 days; deletes older completed downloads and keeps newer ones', () async {
      final values = SettingsValues(MemorySettingsStore(), logger: MemoryLogger());
      expect(downloadRetentionFor(values), DownloadRetention.days7);

      final now = DateTime.utc(2026, 12, 26, 12);
      final library = FakeStreamLibraryRepository();
      await library.upsert(row('old', 'tmdb:tv:2:s1e1', now.subtract(const Duration(days: 8)).millisecondsSinceEpoch));
      await library.upsert(row('fresh', 'tmdb:tv:2:s1e2', now.subtract(const Duration(days: 3)).millisecondsSinceEpoch));
      final settings = MemorySettingsStore();
      final keptStore = KeptDownloadsStore(settings)..load();
      await keptStore.markCompleted('httpUrl|key:old', 'old', at: now.subtract(const Duration(days: 8)));
      await keptStore.markCompleted('httpUrl|key:fresh', 'fresh', at: now.subtract(const Duration(days: 3)));
      final source = _SelectiveBytes({
        'httpUrl|key:old': (have: 100, total: 100),
        'httpUrl|key:fresh': (have: 100, total: 100),
      });

      final removed = await sweepExpiredDownloads(
        library: library,
        streamSource: source,
        keptStore: keptStore,
        retention: DownloadRetention.days7,
        now: now,
      );
      expect(removed, 1);
      expect(source.deleted, ['httpUrl|key:old']);
      expect((await library.all()).map((r) => r.cacheKey), ['fresh']);
      expect(keptStore.keys, {'httpUrl|key:fresh'});
    });

    test('indefinite retention skips auto-delete completely', () async {
      final now = DateTime.utc(2026, 12, 26, 12);
      final library = FakeStreamLibraryRepository();
      await library.upsert(row('ancient', 'tmdb:movie:1', now.subtract(const Duration(days: 365)).millisecondsSinceEpoch));
      final settings = MemorySettingsStore();
      final keptStore = KeptDownloadsStore(settings)..load();
      await keptStore.markCompleted('httpUrl|key:ancient', 'ancient', at: now.subtract(const Duration(days: 365)));
      final source = _SelectiveBytes({'httpUrl|key:ancient': (have: 100, total: 100)});

      final removed = await sweepExpiredDownloads(
        library: library,
        streamSource: source,
        keptStore: keptStore,
        retention: DownloadRetention.indefinite,
        now: now,
      );
      expect(removed, 0);
      expect(source.deleted, isEmpty);
      expect((await library.all()).map((r) => r.cacheKey), ['ancient']);
    });

    test('kept downloads store persists across reload', () async {
      final store = MemorySettingsStore();
      final first = KeptDownloadsStore(store)..load();
      final ts = DateTime.utc(2026, 12, 20, 8, 30);
      await first.markCompleted('httpUrl|key:a', 'a', at: ts);

      final second = KeptDownloadsStore(store)..load();
      expect(second.keys, {'httpUrl|key:a'});
      expect(second.completedAtOf('httpUrl|key:a'), ts);
    });
  });

  group('play a stored stream', () {
    final media = MediaItem(id: 'tmdb:tv:2:s1e2', title: 'Show', kind: MediaKind.episode, seasonNumber: 1, episodeNumber: 2);
    SourceSpec spec(String name) =>
        SourceSpec(kind: SourceKind.httpUrl, uri: Uri.parse('https://cdn/$name?sig=${name.hashCode}'), quality: name);

    DownloadItem item(String key) => DownloadItem(
      id: media.id,
      title: 'Show',
      kind: MediaKind.episode,
      season: 1,
      episode: 2,
      cacheKey: key,
      sourceKey: 'k',
      providerId: 'source-a',
      have: 1,
    );

    test('picks the stream whose cache key matches; none left is null', () async {
      final provider = _Provider([spec('480p'), spec('720p'), spec('1080p')]);
      final wanted = withStreamCacheKey(spec('720p'), 'source-a', media).cacheKey!;
      final found = await resolveDownloadStream(
        item: item(wanted),
        provider: provider,
        mediaOf: (_) async => media,
      );
      expect(found!.spec.quality, '720p');
      expect(found.spec.cacheKey, wanted);
      expect(found.media, same(media));
      expect(
        await resolveDownloadStream(
          item: item('source-a|tmdb:tv:2:s1e2|1x2|4k'),
          provider: provider,
          mediaOf: (_) async => media,
        ),
        isNull,
      );
    });
  });
}

class _Keeping extends FakeStreamSource {
  @override
  Future<({int have, int? total})> cachedBytes(String sourceKey) async => (have: 0, total: 100);

  @override
  Map<String, KeepStatus> get keeping => {
    'httpUrl|key:empty': const KeepStatus(
      have: 40,
      total: 100,
      paused: false,
      bytesPerSecond: 4096,
    ),
  };
}

class _SelectiveBytes extends FakeStreamSource {
  _SelectiveBytes(this._entries);
  final Map<String, ({int have, int? total})> _entries;

  @override
  Future<({int have, int? total})> cachedBytes(String sourceKey) async =>
      _entries[sourceKey] ?? (have: 0, total: 100);
}

class _Provider implements SourceProvider {
  _Provider(this.specs);
  final List<SourceSpec> specs;
  @override
  String get id => 'source-a';
  @override
  String get displayName => 'Source A';
  @override
  Future<MediaPage> browse(BrowseQuery query) async => MediaPage(items: [], total: 0, hasMore: false);
  @override
  Future<MediaPage> search(String query, {int limit = 50}) async => MediaPage(items: [], total: 0, hasMore: false);
  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async => specs;
  @override
  Future<void> dispose() async {}
}
