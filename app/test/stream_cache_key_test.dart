import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/stream_cache_key.dart';

void main() {
  const episode = MediaItem(
    id: 'tmdb:1',
    title: 'Show',
    kind: MediaKind.episode,
    seasonNumber: 2,
    episodeNumber: 5,
  );

  SourceSpec signed(String sig) => SourceSpec(
    kind: SourceKind.httpUrl,
    uri: Uri.parse('https://cdn.example/a/b.mkv?sig=$sig'),
    quality: '720p',
  );

  test('a new signed URL for the same mirror and file gets the same key', () {
    final a = withStreamCacheKey(signed('1'), 'source-a', episode);
    final b = withStreamCacheKey(signed('2'), 'source-a', episode);
    expect(a.cacheKey, 'source-a|tmdb:1|2x5|720p|cdn.example/b.mkv');
    expect(a.cacheKey, b.cacheKey);
    expect(deriveSourceKey(a), deriveSourceKey(b));
  });

  test('distinct mirrors, filenames, or file sizes produce distinct cache keys', () {
    final mirror1 = withStreamCacheKey(
      SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('https://cdn1.example/a/show.mkv?sig=1'),
        quality: '720p',
        expectedBytes: 500 * 1024 * 1024,
      ),
      'source-a',
      episode,
    );
    final mirror2 = withStreamCacheKey(
      SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('https://cdn2.example/a/show.mkv?sig=2'),
        quality: '720p',
        expectedBytes: 500 * 1024 * 1024,
      ),
      'source-a',
      episode,
    );
    final otherEncode = withStreamCacheKey(
      SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('https://cdn1.example/a/show.x265.mkv?sig=3'),
        quality: '720p',
        expectedBytes: 350 * 1024 * 1024,
      ),
      'source-a',
      episode,
    );
    expect(mirror1.cacheKey, isNot(mirror2.cacheKey));
    expect(mirror1.cacheKey, isNot(otherEncode.cacheKey));
    expect(mirror2.cacheKey, isNot(otherEncode.cacheKey));
  });

  test('torrents keep their own key', () {
    final magnet = SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse('magnet:?xt=urn:btih:abc'));
    expect(withStreamCacheKey(magnet, 'yts', episode), same(magnet));
  });

  test('preserves serverVariants and providerSubtitles when assigning cacheKey', () {
    final variants = [
      ServerVariant(
        id: 'de',
        label: 'Germany Server',
        role: 'Primary',
        uri: Uri.parse('https://danny.robert-altman.com/dln/tok/1/2/show.mkv?lc='),
      ),
      ServerVariant(
        id: 'nl',
        label: 'Netherlands Server',
        role: 'Relay',
        uri: Uri.parse('https://danny.robert-altman.com/dln/tok/1/2/show.mkv?lc=nl'),
      ),
    ];
    final subs = [
      ProviderSubtitleSpec(
        id: '101',
        language: 'fa',
        label: 'Persian',
        uri: Uri.parse('https://danny.robert-altman.com/json/subtitle/101/show%20Persian.srt'),
        providerId: 'dlrooz',
      ),
    ];
    final original = SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('https://iedge4.content-amazon.com/dl/hash/show.mkv'),
      fileHint: 'Show.S01E01.1080p.mkv',
      expectedBytes: 1500000000,
      serverVariants: variants,
      providerSubtitles: subs,
    );
    final keyed = withStreamCacheKey(original, 'dlrooz', episode);
    expect(keyed.cacheKey, isNotNull);
    expect(keyed.serverVariants, equals(variants));
    expect(keyed.providerSubtitles, equals(subs));
  });
}
