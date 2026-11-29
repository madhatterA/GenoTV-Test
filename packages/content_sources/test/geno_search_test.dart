import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('title search uses GenoMeta search and its stable title IDs', () async {
    final client = TmdbClient(
      http: ProviderHttp(null, BackupRouter()),
      fetchJson: (uri) async {
        expect(uri.path, '/api/search');
        expect(uri.queryParameters, containsPair('q', 'inception 2010'));
        expect(uri.queryParameters, containsPair('mode', 'full'));
        return {
          'media': [
            {
              'tmdb_id': 27205,
              'media_type': 'movie',
              'title': 'Inception',
              'release_year': 2010,
            },
            {'tmdb_id': 1396, 'media_type': 'tv', 'title': 'Breaking Bad'},
            {
              'imdb_id': 'tt0000001',
              'media_type': 'movie',
              'title': 'No TMDB ID',
            },
          ],
        };
      },
    );

    final titles = await client.searchMulti('Inception 2010');
    expect(titles.map((title) => title.id), [27205, 1396]);
    expect(titles.first.year, 2010);
    expect(titles.last.isTv, isTrue);
  });
}
