import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';

MediaItem _m(String id, String title, int? year, {MediaKind? kind}) =>
    MediaItem(id: id, title: title, kind: kind ?? MediaKind.movie, year: year);

class _Inner implements SourceProvider {
  _Inner(this.found);
  final List<MediaItem> found;
  final resolved = <MediaItem>[];
  @override
  String get id => 'source-a';
  @override
  String get displayName => 'x';
  @override
  Future<MediaPage> browse(BrowseQuery query) async =>
      MediaPage(items: [], hasMore: false);
  @override
  Future<MediaPage> search(String query, {int limit = 50}) async =>
      MediaPage(items: found, hasMore: false);
  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async {
    resolved.add(item);
    if (!item.id.startsWith('source-a:'))
      throw const ContentSourceFailure.notFound();
    return [
      SourceSpec(kind: SourceKind.httpUrl, uri: Uri.parse('http://x/a.mkv')),
    ];
  }

  @override
  Future<void> dispose() async {}
}

void main() {
  test('matching: folds variants, never guesses', () {
    final item = _m('source-b:movie:1', 'The Lord of the Rings II', 2002);
    expect(
      matchTitle(item, [_m('c:1', 'Lord of the Rings 2', 2002)])?.method,
      'title+year',
    );
    expect(
      matchTitle(_m('a', 'کتاب ۲', 2020), [_m('b', 'كتاب 2', 2020)])?.method,
      'persian+year',
    );
    expect(
      matchTitle(_m('a', 'Dune', 2021), [_m('b', 'Dune', 2022)])?.method,
      'year+-1',
    );
    // wrong: other year, other kind, no year, two candidates
    expect(matchTitle(_m('a', 'Dune', 2021), [_m('b', 'Dune', 1984)]), isNull);
    expect(
      matchTitle(_m('a', 'Dune', 2021), [
        _m('b', 'Dune', 2021, kind: MediaKind.episode),
      ]),
      isNull,
    );
    expect(matchTitle(_m('a', 'Dune', null), [_m('b', 'Dune', 2021)]), isNull);
    expect(
      matchTitle(_m('a', 'Dune', 2021), [
        _m('b', 'Dune', 2021),
        _m('c', 'Dune.', 2021),
      ]),
      isNull,
    );
    expect(
      matchTitle(_m('a', 'Alien', 1979), [_m('b', 'Aliens', 1986)]),
      isNull,
    );
  });

  test(
    'catalogue provider: match plays, cache is written and reused',
    () async {
      final tmp = await Directory.systemTemp.createTemp('xm-');
      addTearDown(() => tmp.delete(recursive: true));
      final inner = _Inner([_m('source-a:movie:9', 'Heat', 1995)]);
      final p = CrossMatchProvider(
        inner: inner,
        cache: File('${tmp.path}/c.json'),
        catalogue: true,
        foreignPrefixes: const ['source-b:'],
      );
      final item = _m('source-b:movie:5', 'Heat', 1995);
      expect(await p.resolve(item), isNotEmpty);
      expect(inner.resolved.last.id, 'source-a:movie:9');
      expect(
        File('${tmp.path}/c.json').readAsStringSync(),
        contains('source-a:movie:9'),
      );
      // No match: falls through to the original call (which fails here).
      final none = CrossMatchProvider(
        inner: _Inner([]),
        cache: File('${tmp.path}/d.json'),
        catalogue: true,
        foreignPrefixes: const ['source-b:'],
      );
      await expectLater(
        none.resolve(item),
        throwsA(isA<ContentSourceFailure>()),
      );
    },
  );

  test('imdb provider gets the IMDb id filled in', () async {
    final tmp = await Directory.systemTemp.createTemp('xm-');
    addTearDown(() => tmp.delete(recursive: true));
    final inner = _Inner([]);
    final p = CrossMatchProvider(
      inner: _Named(inner, 'source-c'),
      cache: File('${tmp.path}/c.json'),
      imdbOf: (_) async => 'tt0113277',
      foreignPrefixes: const ['source-b:'],
    );
    await p
        .resolve(_m('source-b:movie:5', 'Heat', 1995))
        .catchError((_) => <SourceSpec>[]);
    expect(inner.resolved.single.imdbId, 'tt0113277');
  });
}

class _Named extends _Inner {
  _Named(this.base, this.name) : super([]);
  final _Inner base;
  final String name;
  @override
  String get id => name;
  @override
  Future<List<SourceSpec>> resolve(MediaItem item) => base.resolve(item);
}
