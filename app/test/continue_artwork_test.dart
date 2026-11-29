import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/title_grid_source.dart';

class _Catalogue extends TmdbCatalogue {
  _Catalogue({this.backdrop}) : super(client: TmdbClient(http: ProviderHttp()));

  final Uri? backdrop;

  @override
  Future<TmdbDetails> details(MediaItem item) async => TmdbDetails(
    item: item,
    backdrop: backdrop,
    poster: Uri.parse('https://image.tmdb.org/t/p/w342/poster.jpg'),
  );
}

void main() {
  test('continue rows use the w780 backdrop', () async {
    final catalogue = _Catalogue(
      backdrop: Uri.parse('https://image.tmdb.org/t/p/w1280/back.jpg'),
    );
    addTearDown(catalogue.dispose);
    final items = await loadTmdbTitles(catalogue, ['tmdb:movie:1'], wide: true);
    expect(items.single.artwork.toString(), 'https://image.tmdb.org/t/p/w780/back.jpg');
  });

  test('no backdrop falls back to the poster; lists keep the poster', () async {
    final catalogue = _Catalogue();
    addTearDown(catalogue.dispose);
    final wide = await loadTmdbTitles(catalogue, ['tmdb:movie:1'], wide: true);
    expect(wide.single.artwork.toString(), contains('poster.jpg'));
    final withBackdrop = _Catalogue(backdrop: Uri.parse('https://image.tmdb.org/t/p/w1280/b.jpg'));
    addTearDown(withBackdrop.dispose);
    final list = await loadTmdbTitles(withBackdrop, ['tmdb:movie:1']);
    expect(list.single.artwork.toString(), contains('poster.jpg'));
  });
}
