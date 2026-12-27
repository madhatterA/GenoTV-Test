import 'dart:convert';

import 'persian_plot.dart';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import 'content_source_failure.dart';
import 'provider_http.dart';
import 'stream_values.dart';

/// CCloud (code3-dev/CCloud): free aggregator, no login. JSON API at
/// `<root>/api/...` with a fixed public key in the path; the app falls back
/// to mirror hosts when the primary one fails. API notes:
/// `research/provider research/CCloud/CCLOUD_API.md`.
class CCloudProvider implements SourceProvider {
  static const _defaultApiKey = '4F5A9C3D9A86FA54EACEDDD635185';
  CCloudProvider({
    required this.http,
    required this.logger,
    String? apiKey,
    List<Uri>? roots,
    this.domain,
    DateTime Function()? clock,
  }) : _apiKey = apiKey?.trim().isNotEmpty == true
           ? apiKey!.trim()
           : _defaultApiKey,
       _clock = clock ?? DateTime.now,
       _roots =
           roots ??
           [
             Uri.parse('https://server-hi-speed-iran.info'),
             Uri.parse('https://hostinnegar.com'),
             Uri.parse('https://windowsdiba.info'),
           ];

  String _apiKey;

  void updateApiKey(String? apiKey) => _apiKey =
      apiKey?.trim().isNotEmpty == true ? apiKey!.trim() : _defaultApiKey;

  final ProviderHttp http;
  final AppLogger logger;
  final List<Uri> _roots;
  final DateTime Function() _clock;

  /// The user's domain for this use (Title API or Providers), read on every
  /// request; tried first, the built-in mirrors stay as fallback (phase 14).
  final Uri? Function()? domain;

  List<Uri> get roots => [?domain?.call(), ..._roots];

  @override
  String get id => 'ccloud';
  @override
  String get displayName => 'CCloud';

  /// Records of titles shown so far, by catalogue id (`ccloud:movie|tv:<id>`);
  /// the API has no single-title lookup. Posters/backdrops per id.
  final Map<String, Map<String, dynamic>> records = {};
  final Map<String, Uri> backdrops = {};
  static final _idPattern = RegExp(r'^ccloud:(movie|tv):(\d+)(?::s\d+e\d+)?$');

  /// Non-empty `season/by/serie/{id}` answers for [_seasonTtl], oldest
  /// evicted past [_seasonCap], and the loads in flight, by series id, so the
  /// episode picker and [resolve] share one request.
  static const _seasonTtl = Duration(seconds: 120);
  static const _seasonCap = 10;
  final Map<String, (DateTime, List<dynamic>)> _seasons = {};
  final Map<String, Future<List<dynamic>>> _seasonLoads = {};

  /// Newest first (`created`); "top_rated" = by IMDb; "year" = by year;
  /// "popular" = the server's "most popular" genre (18). Pages are read in
  /// order until the slice fits, a page is empty or it adds no new title.
  @override
  Future<MediaPage> browse(BrowseQuery query) async {
    final tv = query.kind == MediaKind.episode;
    final sort = query.sort ?? 'trending';
    final genre = sort == 'popular' ? 18 : 0;
    final order = switch (sort) {
      'top_rated' => 'imdb',
      'year' => 'year',
      _ => 'created',
    };
    final want = query.offset + query.limit + 1;
    final seen = <String>{};
    final all = <Map<String, dynamic>>[];
    for (var page = 0; all.length < want && page < 10; page++) {
      final fresh = _unique(
        _list(
          await _get([
            tv ? 'serie' : 'movie',
            'by',
            'filtres',
            '$genre',
            order,
            '$page',
          ], (body) => _rows(body, tv)),
        ),
        tv,
        seen,
      );
      if (fresh.isEmpty) break;
      all.addAll(fresh);
    }
    final slice = all.skip(query.offset).take(query.limit).toList();
    return MediaPage(
      items: [for (final p in slice) _item(p)],
      total: null,
      hasMore: all.length > query.offset + slice.length,
    );
  }

  @override
  Future<MediaPage> search(String query, {int limit = 50}) async {
    if (query.trim().isEmpty) {
      return MediaPage(items: [], total: 0, hasMore: false);
    }
    final rows = _unique(await _search(query.trim()), null, {});
    return MediaPage(
      items: [for (final p in rows.take(limit)) _item(p)],
      total: null,
      hasMore: false,
    );
  }

  /// [record] is a [_record] result.
  MediaItem _item(Map<String, dynamic> record) {
    final tv = record['type'] == 'serie';
    final id = 'ccloud:${tv ? 'tv' : 'movie'}:${record['id']}';
    records[id] = record;
    final back = _webUrl(record['cover']);
    if (back != null) backdrops[id] = back;
    final year = record['year'] as int;
    return MediaItem(
      id: id,
      title: record['title'] as String,
      kind: tv ? MediaKind.episode : MediaKind.movie,
      artwork: _webUrl(record['image']),
      year: year > 0 ? year : null,
    );
  }

  /// The record of a catalogue title shown earlier in this session.
  Map<String, dynamic> recordOf(String itemId) {
    final r = records[itemId.split(':').take(3).join(':')];
    if (r == null || !_idPattern.hasMatch(itemId)) {
      throw const ContentSourceFailure.notFound();
    }
    return r;
  }

  /// Season number -> episode numbers of a catalogue series.
  Future<Map<int, List<int>>> episodeNumbers(String itemId) async {
    final out = <int, Set<int>>{};
    for (final (s, e, _, _) in _sources(
      await _seasonsOf(recordOf(itemId)['id']),
    )) {
      (out[s] ??= {}).add(e);
    }
    return {
      for (final MapEntry(:key, :value) in out.entries)
        key: value.toList()..sort(),
    };
  }

  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async {
    final isEpisode = item.kind == MediaKind.episode;
    if (isEpisode &&
        (item.seasonNumber == null || item.episodeNumber == null)) {
      throw const ContentSourceFailure.notFound('Choose an episode first.');
    }
    try {
      // A catalogue title plays from its own record (no title matching).
      final own = _idPattern.firstMatch(item.id);
      final poster = own != null
          ? recordOf(item.id)
          : await _match(item) ?? (throw const ContentSourceFailure.notFound());
      final specs = orderStreams(
        isEpisode
            ? _episodeSources(item, await _seasonsOf(poster['id']))
            : _list(poster['sources']).expand((s) => _spec(_map(s), null)),
      );
      if (specs.isEmpty) throw const ContentSourceFailure.notFound();
      logger.info('Resolved $id ${item.id}: ${specs.length} streams');
      return specs;
    } on ContentSourceFailure catch (error) {
      logger.warn('Resolve $id ${item.id}: ${error.code}');
      rethrow;
    }
  }

  /// The server matches text literally and stores some titles without
  /// punctuation ("Spider Man Brand New Day"), others with it.
  Future<Map<String, dynamic>?> _match(MediaItem item) async {
    final plain = item.title
        .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
        .trim();
    final poster = _pick(item, await _search(item.title));
    if (poster != null || plain == item.title) return poster;
    return _pick(item, await _search(plain));
  }

  /// The clean Persian story of [item] from the poster matched by title and
  /// year; null when not found or no usable story text remains.
  Future<String?> persianPlot(MediaItem item) async {
    final poster = _pick(item, await _search(item.title));
    return storyAfter(poster?['description']?.toString(), 'درباره فیلم:');
  }

  Future<List<dynamic>> _search(String query) async =>
      _list(_map(await _get(['search', query], _posters))['posters']);

  /// The seasons of series [seriesId]: cached, or one shared request.
  Future<List<dynamic>> _seasonsOf(Object? seriesId) {
    final key = '$seriesId';
    final hit = _seasons.remove(key);
    if (hit != null && _clock().difference(hit.$1) < _seasonTtl) {
      _seasons[key] = hit;
      return Future.value(hit.$2);
    }
    return _seasonLoads[key] ??=
        _get(['season', 'by', 'serie', key], _seasonRows)
            .then((body) {
              final seasons = _list(body);
              if (seasons.isNotEmpty) {
                _seasons[key] = (_clock(), seasons);
                while (_seasons.length > _seasonCap) {
                  _seasons.remove(_seasons.keys.first);
                }
              }
              return seasons;
            })
            .whenComplete(() {
              _seasonLoads.remove(key);
            });
  }

  Uri _uri(Uri root, List<String> segments, String apiKey) => root.replace(
    pathSegments: [
      ...root.pathSegments.where((s) => s.isNotEmpty),
      'api',
      ...segments,
      apiKey,
      '',
    ],
  );

  /// The check, for each of the roots: a search (the call title matching
  /// makes) must answer the `posters` list.
  List<RouteCheck> routeChecks() => [
    for (final root in roots)
      ...hostChecks(
        _uri(root, ['search', 'matrix'], _apiKey),
        parses((b) => _map(jsonDecode(b))['posters'] is List),
      ),
  ];

  /// Tries each host in order. Any failure of a host (network, HTTP error,
  /// undecodable JSON, or an answer [valid] rejects) moves to the next; the
  /// last failure surfaces.
  Future<Object?> _get(
    List<String> segments,
    bool Function(Object? body) valid,
  ) async {
    ContentSourceFailure? last;
    for (final root in roots) {
      try {
        final body = await http.getJson(
          _uri(root, segments, _apiKey),
          redactLastPathSegment: true,
        );
        if (valid(body)) return body;
        last = const ContentSourceFailure.invalidResponse();
      } on ContentSourceFailure catch (error) {
        last = error;
      }
      logger.warn('CCloud ${root.host}: ${last.code}');
    }
    throw last!;
  }

  /// A title list: empty, or with at least one usable title.
  static bool _rows(Object? body, bool? tvHint) =>
      body is List &&
      (body.isEmpty || body.any((row) => _record(row, tvHint) != null));

  static bool _posters(Object? body) => _rows(_map(body)['posters'], null);

  static bool _seasonRows(Object? body) =>
      body is List && (body.isEmpty || body.any((s) => s is Map));

  /// [rows] as records, skipping unusable ones, announcement posts, and any
  /// (kind, id) in [seen]. Filtering announcements here (rather than in
  /// [_record]) keeps schema validation from failing over healthy mirrors
  /// when a response contains only notices.
  static List<Map<String, dynamic>> _unique(
    List<dynamic> rows,
    bool? tvHint,
    Set<String> seen,
  ) => [
    for (final row in rows)
      if (_record(row, tvHint) case final p?
          when !_isAnnouncement(
                p['title'] as String,
                p['year'] as int,
                p['sources'],
              ) &&
              seen.add('${p['type']}:${p['id']}'))
        p,
  ];

  // Upstream CCloud-GUI's `Media::visible()` blanket-drops every Persian-only
  // title to hide update banners, which also hides Iranian movies/series.
  // Match explicit app-notice phrases only, and keep Persian-only titles when
  // they do not look like notices.
  static final _latinLetter = RegExp(r'[A-Za-z]');
  static final _persianNotice = RegExp(
    r'(?:^|[^\u0600-\u06FF\uFB50-\uFDFF\uFE70-\uFEFF\u200CA-Za-z0-9])'
    r'(?:'
    r'ب(?:ه[\s\u200C]*)?روز[\s\u200C]*رسانی|'
    r'نسخه[\s\u200C]+جدید|'
    r'[آا]پدیت|'
    r'اطلاعیه|'
    r'(?:کانال[\s\u200C]+)?تلگرام|'
    r'توجه'
    r')'
    r'(?:$|[^\u0600-\u06FF\uFB50-\uFDFF\uFE70-\uFEFF\u200CA-Za-z0-9])',
  );
  static final _englishNotice = RegExp(
    r'\b(?:app\s+update|new\s+version|telegram\s+channel|update\s+available|install\s+new\s+version)\b',
    caseSensitive: false,
  );

  static bool _isAnnouncement(String title, int year, Object? sources) {
    final normalized = title
        .replaceAll('\u064a', '\u06cc') // Arabic ي -> Persian ی
        .replaceAll('\u0643', '\u06a9') // Arabic ك -> Persian ک
        .replaceAll('\u0640', ''); // tatweel
    final noLatin = !_latinLetter.hasMatch(normalized);
    final noMeta = year <= 0 && _list(sources).isEmpty;
    if (_persianNotice.hasMatch(normalized) && (noLatin || noMeta)) {
      return true;
    }
    return noMeta && _englishNotice.hasMatch(normalized);
  }

  /// A title row with its `id` (positive int), `title` (non-empty), `type`
  /// (`movie`/`serie`; an empty one taken from [tvHint], the list's kind)
  /// and `year` (0 = unknown) normalised; null when any is unusable.
  static Map<String, dynamic>? _record(Object? row, bool? tvHint) {
    final p = _map(row);
    final id = _int(p['id']);
    final title = _text(p['title']);
    final tv = switch (_text(p['type']).toLowerCase()) {
      'serie' || 'series' => true,
      'movie' => false,
      '' => tvHint,
      _ => null,
    };
    if (id == null || id <= 0 || title.isEmpty || tv == null) return null;
    return {
      ...p,
      'id': id,
      'title': title,
      'type': tv ? 'serie' : 'movie',
      'year': _int(p['year']) ?? 0,
    };
  }

  /// The API carries no IMDb id, so match on normalised title + type, and
  /// year when both sides have one.
  Map<String, dynamic>? _pick(MediaItem item, List<dynamic> posters) {
    final type = item.kind == MediaKind.movie ? 'movie' : 'serie';
    final wanted = _norm(item.title);
    final candidates = _unique(posters, null, {})
        .where(
          (p) => p['type'] == type && _norm(p['title'] as String) == wanted,
        )
        .toList();
    if (item.year == null) return candidates.firstOrNull;
    // Year 0 = the server does not know it.
    return candidates
            .where((p) => p['year'] == item.year || p['year'] == 0)
            .firstOrNull ??
        (candidates.length == 1 ? candidates.single : null);
  }

  /// Every episode source with its (season, episode, source, season title).
  /// Numbers come from the file's `SxxEyy`, else the season title (`فصل`)
  /// and episode title, else the 1-based position in the list.
  Iterable<(int, int, Map<String, dynamic>, String)> _sources(
    List<dynamic> seasons,
  ) sync* {
    final named = RegExp(r'S(\d+)E(\d+)', caseSensitive: false);
    var seasonIndex = 0;
    for (final season in seasons.map(_map)) {
      seasonIndex++;
      final seasonTitle = _text(season['title']);
      var episodeIndex = 0;
      for (final episode in _list(season['episodes']).map(_map)) {
        episodeIndex++;
        for (final source in _list(episode['sources']).map(_map)) {
          final uri = _webUrl(source['url']);
          if (uri == null) continue;
          final file = uri.pathSegments.lastOrNull;
          final match = named.firstMatch(file ?? '');
          yield (
            int.tryParse(match?[1] ?? '') ??
                _seasonNumber(seasonTitle) ??
                seasonIndex,
            int.tryParse(match?[2] ?? '') ??
                int.tryParse(_text(episode['title'])) ??
                episodeIndex,
            source,
            seasonTitle,
          );
        }
      }
    }
  }

  List<SourceSpec> _episodeSources(MediaItem item, List<dynamic> seasons) => [
    for (final (s, e, source, group) in _sources(seasons))
      if (s == item.seasonNumber && e == item.episodeNumber)
        ..._spec(source, group),
  ];

  Iterable<SourceSpec> _spec(Map<String, dynamic> source, String? group) sync* {
    final uri = _webUrl(source['url']);
    if (uri == null) return;
    final text = _text(source['quality']);
    final file = uri.pathSegments.lastOrNull;
    yield SourceSpec(
      kind: SourceKind.httpUrl,
      uri: uri,
      headers: const {'User-Agent': 'Mozilla/5.0'},
      quality: parseQuality(text) ?? parseQuality(group) ?? parseQuality(file),
      fileHint: file,
      label: [
        group,
        text,
      ].whereType<String>().where((x) => x.isNotEmpty).join(' · '),
    );
  }

  /// A CDN link as an http(s) URL with a host and no user info. File names
  /// can carry characters a URL path must encode (`[01]episode.mkv`), so
  /// they are encoded first, as CCloud-GUI's `web_url` does.
  static Uri? _webUrl(Object? raw) {
    var text = _text(raw);
    for (final (char, code) in const [
      ('[', '%5B'),
      (']', '%5D'),
      ('{', '%7B'),
      ('}', '%7D'),
      ('|', '%7C'),
      ('^', '%5E'),
      ('`', '%60'),
      (r'\', '%5C'),
      (' ', '%20'),
    ]) {
      text = text.replaceAll(char, code);
    }
    final uri = Uri.tryParse(text);
    return uri != null &&
            (uri.scheme == 'https' || uri.scheme == 'http') &&
            uri.host.isNotEmpty &&
            uri.userInfo.isEmpty
        ? uri
        : null;
  }

  // ponytail: Persian ordinals 1–10 only; filenames carry SxxEyy for
  // nearly every episode and the list position covers the rest.
  static const _ordinals = [
    'اول',
    'دوم',
    'سوم',
    'چهارم',
    'پنجم',
    'ششم',
    'هفتم',
    'هشتم',
    'نهم',
    'دهم',
  ];

  static int? _seasonNumber(String title) {
    final digits = RegExp(r'فصل\s*(\d+)').firstMatch(title)?[1];
    if (digits != null) return int.parse(digits);
    final word = RegExp(r'فصل\s*(\S+)').firstMatch(title)?[1];
    final index = _ordinals.indexOf(word ?? '');
    return index < 0 ? null : index + 1;
  }

  static String _norm(String title) =>
      title.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '');

  @override
  Future<void> dispose() async => http.close();
}

Map<String, dynamic> _map(Object? value) =>
    value is Map ? value.map((key, item) => MapEntry('$key', item)) : {};
List<dynamic> _list(Object? value) => value is List ? value : [];

/// The API sends numbers as strings at times and null for missing text.
String _text(Object? value) =>
    value is String ? value.trim() : (value is num ? '$value' : '');
int? _int(Object? value) => value is int
    ? value
    : (value is String ? int.tryParse(value.trim()) : null);
