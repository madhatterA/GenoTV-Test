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

  test('a new signed URL gets the same key', () {
    final a = withStreamCacheKey(signed('1'), 'source-a', episode);
    final b = withStreamCacheKey(signed('2'), 'source-a', episode);
    expect(a.cacheKey, 'source-a|tmdb:1|2x5|720p');
    expect(deriveSourceKey(a), deriveSourceKey(b));
  });

  test('torrents keep their own key', () {
    final magnet = SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse('magnet:?xt=urn:btih:abc'));
    expect(withStreamCacheKey(magnet, 'yts', episode), same(magnet));
  });
}
