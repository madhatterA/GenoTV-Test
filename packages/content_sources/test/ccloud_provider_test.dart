import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

final _primary = Uri.parse('https://a.example');
final _mirror = Uri.parse('https://b.example');

/// Answers each API call from [answer]; a thrown failure is a host failure.
class _Http extends ProviderHttp {
  _Http(this.answer);

  final Object? Function(Uri uri) answer;
  final calls = <Uri>[];

  @override
  Future<Object?> getJson(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
  }) async {
    calls.add(uri);
    await Future<void>.delayed(Duration.zero);
    return answer(uri);
  }

  Iterable<Uri> path(String part) =>
      calls.where((uri) => uri.path.contains(part));
}

CCloudProvider _provider(
  _Http http, {
  DateTime Function()? clock,
  Uri? Function()? domain,
}) => CCloudProvider(
  http: http,
  logger: MemoryLogger(),
  apiKey: 'k',
  roots: [_primary, _mirror],
  domain: domain,
  clock: clock,
);

/// The page number of a `{movie|serie}/by/filtres/...` call.
int _page(Uri uri) => int.parse(uri.pathSegments[6]);

Map<String, Object?> _row(
  Object? id,
  Object? title, [
  Object? type = 'movie',
]) => {'id': id, 'title': title, 'type': type};

void main() {
  group('kind', () {
    test('serie, series and an empty type on the series list are tv', () async {
      final http = _Http(
        (uri) => _page(uri) > 0
            ? []
            : [
                _row(1, 'A', 'serie'),
                _row(2, 'B', 'Series'),
                _row(3, 'C', null),
                _row(4, 'D', ''),
              ],
      );
      final page = await _provider(http)
          .browse(const BrowseQuery(kind: MediaKind.episode));
      expect(page.items.map((i) => i.id), [
        'ccloud:tv:1',
        'ccloud:tv:2',
        'ccloud:tv:3',
        'ccloud:tv:4',
      ]);
      expect(page.items.every((i) => i.kind == MediaKind.episode), isTrue);
      expect(http.calls.first.path, '/api/serie/by/filtres/0/created/0/k/');
    });

    test('an empty type on the movie list is a movie', () async {
      final http = _Http((uri) => _page(uri) > 0 ? [] : [_row(5, 'E', null)]);
      final page = await _provider(http)
          .browse(const BrowseQuery(kind: MediaKind.movie));
      expect(page.items.single.id, 'ccloud:movie:5');
      expect(page.items.single.kind, MediaKind.movie);
    });

    test('search keeps series, drops typeless and unknown types', () async {
      final http = _Http(
        (_) => {
          'posters': [
            _row(1, 'Show', 'series'),
            _row(2, 'Typeless', ''),
            _row(3, 'Odd', 'episode'),
            _row(4, 'Film'),
          ],
        },
      );
      final page = await _provider(http).search('x');
      expect(page.items.map((i) => i.id), ['ccloud:tv:1', 'ccloud:movie:4']);
    });

    test('foreign series resolve matches "series" type in search', () async {
      final http = _Http((uri) {
        if (uri.path.contains('/search/')) {
          return {
            'posters': [
              {..._row(42, 'Dark', 'Series'), 'year': 2017},
            ],
          };
        }
        return [
          {
            'title': 'فصل اول',
            'episodes': [
              {
                'title': '1',
                'sources': [
                  {'url': 'https://cdn.example.org/Dark.S01E01.1080p.mkv'},
                ],
              },
            ],
          },
        ];
      });
      final specs = await _provider(http).resolve(
        const MediaItem(
          id: 'tmdb:tv:70523:s1e1',
          title: 'Dark',
          kind: MediaKind.episode,
          year: 2017,
          seasonNumber: 1,
          episodeNumber: 1,
        ),
      );
      expect(specs, hasLength(1));
      expect(specs.single.fileHint, 'Dark.S01E01.1080p.mkv');
    });
  });

  test('drops invalid ids and empty titles, keeps Persian titles', () async {
    final http = _Http(
      (uri) => _page(uri) > 0
          ? []
          : [
              _row(null, 'No id'),
              _row(0, 'Zero'),
              _row(-1, 'Negative'),
              _row('abc', 'Text id'),
              _row('12', ' String id '),
              _row(13, null),
              _row(14, '   '),
              _row(15, 'Odd type', 'trailer'),
              _row(16, 'بازگشت'),
              _row(17, 2049),
              'not a map',
            ],
    );
    final page = await _provider(http).browse(const BrowseQuery());
    expect(page.items.map((i) => i.id), [
      'ccloud:movie:12',
      'ccloud:movie:16',
      'ccloud:movie:17',
    ]);
    expect(page.items.map((i) => i.title), ['String id', 'بازگشت', '2049']);
    expect(page.items.any((i) => i.title == 'null'), isFalse);
  });

  test(
    'de-duplicates across pages and stops on a page with nothing new',
    () async {
      final pages = [
        [_row(1, 'A'), _row(2, 'B')],
        [_row(2, 'B'), _row(3, 'C')],
        [_row(1, 'A'), _row(3, 'C')],
        [_row(4, 'D')],
      ];
      final http = _Http((uri) => pages[_page(uri)]);
      final page = await _provider(http).browse(const BrowseQuery(limit: 10));
      expect(page.items.map((i) => i.id), [
        'ccloud:movie:1',
        'ccloud:movie:2',
        'ccloud:movie:3',
      ]);
      expect(page.hasMore, isFalse);
      expect(http.calls.map(_page), [0, 1, 2]);
    },
  );

  test('sorts map onto the API order and genre', () async {
    final http = _Http((_) => []);
    final provider = _provider(http);
    for (final sort in ['year', 'top_rated', 'popular', 'trending']) {
      await provider.browse(BrowseQuery(sort: sort));
    }
    expect(http.calls.map((u) => u.pathSegments.sublist(4, 6).join('/')), [
      '0/year',
      '0/imdb',
      '18/created',
      '0/created',
    ]);
  });

  group('mirror failover', () {
    final failures = <String, Object? Function()>{
      'HTTP 5xx': () => throw const ContentSourceFailure.unavailable(503),
      'HTTP 404': () => throw const ContentSourceFailure.notFound(),
      'HTTP 403': () => throw const ContentSourceFailure.authRequired('x', 403),
      'malformed JSON': () =>
          throw const ContentSourceFailure.invalidResponse(),
      'network': () => throw const ContentSourceFailure.network(),
      'non-list answer': () => {'error': 'maintenance'},
      'unparsable list': () => [
        {'foo': 'bar'},
        _row(0, ''),
      ],
    };
    for (final MapEntry(key: name, value: fail) in failures.entries) {
      test('moves to the mirror on $name', () async {
        final http = _Http(
          (uri) => uri.host == _primary.host
              ? fail()
              : (_page(uri) > 0 ? [] : [_row(7, 'Mirror')]),
        );
        final page = await _provider(http).browse(const BrowseQuery());
        expect(page.items.single.id, 'ccloud:movie:7');
        expect(http.calls.take(2).map((u) => u.host), [
          _primary.host,
          _mirror.host,
        ]);
      });
    }

    test('a genuine empty list does not fail over', () async {
      final http = _Http((_) => []);
      final page = await _provider(http).browse(const BrowseQuery());
      expect(page.items, isEmpty);
      expect(http.calls.map((u) => u.host), [_primary.host]);
    });

    test('a search without posters fails over', () async {
      final http = _Http(
        (uri) => uri.host == _primary.host
            ? {'ok': true}
            : {
                'posters': [_row(8, 'Found')],
              },
      );
      final page = await _provider(http).search('found');
      expect(page.items.single.id, 'ccloud:movie:8');
    });

    test('user domain is tried first and built-in mirrors stay as fallback', () async {
      final custom = Uri.parse('https://custom.example');
      final http = _Http((uri) {
        if (uri.host == custom.host) {
          throw const ContentSourceFailure.unavailable(502);
        }
        if (uri.host == _primary.host) {
          throw const ContentSourceFailure.network();
        }
        return _page(uri) > 0 ? [] : [_row(11, 'Fallback')];
      });
      final page = await _provider(
        http,
        domain: () => custom,
      ).browse(const BrowseQuery());
      expect(page.items.single.id, 'ccloud:movie:11');
      expect(http.calls.take(3).map((u) => u.host), [
        custom.host,
        _primary.host,
        _mirror.host,
      ]);
    });

    test('the last failure surfaces when every host fails', () async {
      final http = _Http(
        (_) => throw const ContentSourceFailure.unavailable(502),
      );
      await expectLater(
        _provider(http).browse(const BrowseQuery()),
        throwsA(
          isA<ContentSourceFailure>().having(
            (f) => f.code,
            'code',
            'provider.unavailable',
          ),
        ),
      );
      expect(http.calls, hasLength(2));
    });
  });

  test('source URLs are percent-encoded and user info is rejected', () async {
    final http = _Http(
      (uri) => _page(uri) > 0
          ? []
          : [
              {
                ..._row(5, 'Film'),
                'sources': [
                  {
                    'url': r'http://cdn.example.org/[01]episode {1}|^`\.mkv',
                    'quality': '1080p',
                  },
                  {'url': 'http://user:pass@cdn.example.org/a.mp4'},
                  {'url': 'http://user@cdn.example.org/c.mp4'},
                  {'url': 'ftp://cdn.example.org/b.mp4'},
                  {'url': null},
                ],
              },
            ],
    );
    final provider = _provider(http);
    final item = (await provider.browse(const BrowseQuery())).items.single;
    final specs = await provider.resolve(item);
    expect(specs, hasLength(1));
    expect(
      specs.single.uri.toString(),
      'http://cdn.example.org/%5B01%5Depisode%20%7B1%7D%7C%5E%60%5C.mkv',
    );
    expect(specs.single.fileHint, r'[01]episode {1}|^`\.mkv');
    expect(specs.single.quality, '1080p');
  });

  group('seasons', () {
    final seasons = [
      {
        'title': 'فصل یازدهم',
        'episodes': [
          {
            'title': 'قسمت اول',
            'sources': [
              {'url': 'https://cdn.example.org/show/ep-a.mkv'},
            ],
          },
          {
            'title': null,
            'sources': [
              {'url': 'https://cdn.example.org/show/ep-b.mkv'},
              {
                'url': 'https://cdn.example.org/show/ep-b-720.mkv',
                'quality': '720p',
              },
            ],
          },
        ],
      },
      {
        'title': 'فصل دوم',
        'episodes': [
          {
            'title': '4',
            'sources': [
              {'url': 'https://cdn.example.org/show/four.mkv'},
            ],
          },
        ],
      },
      {
        'title': null,
        'episodes': [
          {
            'title': 'x',
            'sources': [
              {'url': 'https://cdn.example.org/show/Show.S03E09.mkv'},
            ],
          },
        ],
      },
    ];

    Object? answer(Uri uri) {
      if (uri.path.contains('/season/by/serie/')) {
        return uri.pathSegments[4] == '99' ? <Object?>[] : seasons;
      }
      return _page(uri) > 0
          ? []
          : [
              for (final id in [9, 99, ...List.generate(11, (i) => 100 + i)])
                _row(id, 'Show $id', 'serie'),
            ];
    }

    Future<CCloudProvider> listed(
      _Http http, {
      DateTime Function()? clock,
    }) async {
      final provider = _provider(http, clock: clock);
      await provider.browse(
        const BrowseQuery(kind: MediaKind.episode, limit: 20),
      );
      return provider;
    }

    MediaItem episode(int s, int e) => MediaItem(
      id: 'ccloud:tv:9:s${s}e$e',
      title: 'Show 9',
      kind: MediaKind.episode,
      seasonNumber: s,
      episodeNumber: e,
    );

    test('numbers fall back to the position when names carry none', () async {
      final provider = await listed(_Http(answer));
      expect(await provider.episodeNumbers('ccloud:tv:9'), {
        1: [1, 2],
        2: [4],
        3: [9],
      });
      final specs = await provider.resolve(episode(1, 2));
      expect(specs, hasLength(2));
      expect(
        (await provider.resolve(episode(3, 9))).single.fileHint,
        'Show.S03E09.mkv',
      );
    });

    test('one request serves concurrent and repeated season reads', () async {
      var now = DateTime(2026);
      final http = _Http(answer);
      final provider = await listed(http, clock: () => now);
      await Future.wait([
        provider.episodeNumbers('ccloud:tv:9'),
        provider.resolve(episode(2, 4)),
        provider.episodeNumbers('ccloud:tv:9'),
      ]);
      await provider.resolve(episode(1, 1));
      expect(http.path('/season/by/serie/9/'), hasLength(1));

      now = now.add(const Duration(seconds: 121));
      await provider.episodeNumbers('ccloud:tv:9');
      expect(http.path('/season/by/serie/9/'), hasLength(2));
    });

    test('empty seasons are not cached', () async {
      final http = _Http(answer);
      final provider = await listed(http);
      expect(await provider.episodeNumbers('ccloud:tv:99'), isEmpty);
      await provider.episodeNumbers('ccloud:tv:99');
      expect(http.path('/season/by/serie/99/'), hasLength(2));
    });

    test('the cache keeps the 10 most recent series', () async {
      final http = _Http(answer);
      final provider = await listed(http);
      for (var id = 100; id <= 110; id++) {
        await provider.episodeNumbers('ccloud:tv:$id');
      }
      await provider.episodeNumbers('ccloud:tv:110');
      expect(http.path('/season/by/serie/110/'), hasLength(1));
      await provider.episodeNumbers('ccloud:tv:100');
      expect(http.path('/season/by/serie/100/'), hasLength(2));
    });
  });

  test('search encodes the query as one path segment', () async {
    final http = _Http((_) => {'posters': []});
    await _provider(http).search('a/b c');
    expect(
      http.calls.single.toString(),
      'https://a.example/api/search/a%2Fb%20c/k/',
    );
  });

  group('announcement filter', () {
    test('drops app-notice posts while keeping genuine Persian titles', () async {
      final http = _Http(
        (uri) => _page(uri) > 0
            ? []
            : [
                _row(1, 'به روزرسانی نسخه جدید'),
                _row(2, 'به‌روزرسانی(نصب کنار نسخه قبلی)'),
                _row(3, 'بروزرسانی برنامه'),
                _row(4, 'اطلاعیه مهم'),
                _row(5, 'کانال تلگرام'),
                _row(6, 'آپدیت v3'),
                _row(7, 'توجه مهم'),
                _row(8, 'New Version Available'),
                _row(9, 'فروشنده'),
                _row(10, 'جدایی نادر از سیمین'),
                _row(11, 'بی‌توجه'),
                _row(12, 'متوجه'),
                _row(13, 'Dune Part Three ( نسخه پرده ای )'),
                {
                  ..._row(14, 'New Version'),
                  'year': 2024,
                  'sources': [
                    {'url': 'https://cdn.example.org/New.Version.2024.mkv'},
                  ],
                },
              ],
      );
      final page = await _provider(http).browse(const BrowseQuery(limit: 20));
      expect(page.items.map((i) => i.title), [
        'فروشنده',
        'جدایی نادر از سیمین',
        'بی‌توجه',
        'متوجه',
        'Dune Part Three ( نسخه پرده ای )',
        'New Version',
      ]);
    });

    test('announcement-only search returns empty without mirror failover', () async {
      final http = _Http(
        (_) => {
          'posters': [_row(1, 'به روزرسانی(نصب کنار نسخه قبلی)')],
        },
      );
      final page = await _provider(http).search('update');
      expect(page.items, isEmpty);
      expect(http.calls.map((u) => u.host), [_primary.host]);
    });
  });
}
