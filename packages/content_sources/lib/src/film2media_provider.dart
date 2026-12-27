import 'dart:convert';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:html/dom.dart';
import 'package:html/parser.dart' as html;

import 'content_source_failure.dart';
import 'cross_match.dart';
import 'film2media_account.dart';
import 'provider_http.dart';

/// IMDb-aware title search and stream extraction for an authenticated account.
/// Search is capped by the provider's observed ten-result suggestion response;
/// no paging contract is inferred from that endpoint.
class Film2MediaProvider implements SourceProvider {
  Film2MediaProvider({required this.account, this.logger});

  final Film2MediaAccount account;
  final AppLogger? logger;
  _Film2MediaInventory? _episodeInventory;
  final Map<String, _Film2MediaTitle> _recentSearch = {};

  @override
  String get id => 'film2media';

  @override
  String get displayName => 'Film2Media';

  /// Route check for the Film2Media site host (public home page; no user
  /// credentials sent).
  List<RouteCheck> routeChecks() => hostChecks(
    account.siteOrigin.resolve('/'),
    (r) => r.text.trim().isNotEmpty,
  );

  @override
  Future<MediaPage> browse(BrowseQuery query) async =>
      MediaPage(items: const [], total: null, hasMore: false);

  @override
  Future<MediaPage> search(String query, {int limit = 50}) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty || limit <= 0) {
      return MediaPage(items: const [], total: 0, hasMore: false);
    }
    final results = await _searchTitles(trimmed);
    _recentSearch
      ..clear()
      ..addEntries(results.map((result) => MapEntry(result.item.id, result)));
    final items = results.take(limit).map((result) => result.item).toList();
    return MediaPage(items: items, total: null, hasMore: false);
  }

  Future<List<_Film2MediaTitle>> _searchTitles(String query) async {
    final response = await account.postAuthenticatedForm(
      account.origin.resolve('/quick-search'),
      {'q': query, 'sort': 'modified_at:desc'},
    );
    if (response.statusCode != 200 ||
        response.contentType != 'application/json') {
      throw const ContentSourceFailure.invalidResponse();
    }
    return _parseResults(
      utf8.decode(response.body, allowMalformed: true),
      account.siteOrigin,
    );
  }

  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async {
    final clock = Stopwatch()..start();
    try {
      final specs = await _resolve(item);
      logger?.info(
        'Resolved $id ${item.id}: ${specs.length} streams in ${clock.elapsedMilliseconds} ms',
        data: <String, Object?>{
          'provider': id,
          'mediaId': item.id,
          'streams': specs.length,
          'durationMs': clock.elapsedMilliseconds,
          'outcome': specs.isEmpty ? 'not_found' : 'ok',
        },
      );
      return specs;
    } on ContentSourceFailure catch (error) {
      logger?.warn(
        'Resolve $id ${item.id}: ${error.code} in ${clock.elapsedMilliseconds} ms',
      );
      rethrow;
    }
  }

  Future<List<SourceSpec>> _resolve(MediaItem item) async {
    final series = item.kind == MediaKind.episode;
    if (series && (item.seasonNumber == null || item.episodeNumber == null)) {
      throw const ContentSourceFailure.notFound(
        'Choose a season and episode first.',
      );
    }
    if (!series && item.kind != MediaKind.movie) {
      throw const ContentSourceFailure.notFound(
        'The Film2Media title kind does not match.',
      );
    }
    final providerId = _providerId.firstMatch(item.id);
    final localId = providerId == null
        ? null
        : 'film2media:${providerId[1]}:${providerId[2]}';
    final imdb = _normalizeImdb(item.imdbId);
    final episodeKey = series
        ? (item.seasonNumber, item.episodeNumber)
        : (null, null);
    final showId = localId ?? imdb;
    final cached = _episodeInventory;
    if (series &&
        showId != null &&
        cached != null &&
        cached.show == (showId, imdb, item.year) &&
        cached.origin == account.origin &&
        cached.site == account.siteOrigin &&
        cached.session == account.sessionRevision &&
        cached.age.elapsed < const Duration(minutes: 1)) {
      final sources = cached.downloads[episodeKey];
      if (sources != null) return sources;
    }
    final attempted = <Uri>{};
    final unresolved = <Uri, _Film2MediaTitle>{};
    var foundTitle = false;

    Future<List<SourceSpec>?> inspect(_Film2MediaTitle candidate) async {
      if (attempted.length >= 4 || !attempted.add(candidate.page)) return null;
      final origin = account.origin;
      final site = account.siteOrigin;
      final session = account.sessionRevision;
      final document = await _verifiedPage(candidate, item, imdb);
      if (origin != account.origin ||
          site != account.siteOrigin ||
          session != account.sessionRevision) {
        throw const ContentSourceFailure.authRequired(
          'The Film2Media session changed. Try again.',
        );
      }
      if (document == null) return null;
      foundTitle = true;
      final downloads = _parseDownloads(
        document,
        origin: site,
        id: candidate.item.id,
        series: series,
      );
      final specs = downloads[episodeKey];
      if (series && showId != null && specs != null) {
        _episodeInventory = _Film2MediaInventory(
          show: (showId, imdb, item.year),
          origin: origin,
          site: site,
          session: session,
          downloads: downloads,
        );
      }
      return specs;
    }

    final recent = _recentSearch[localId];
    if (recent != null &&
        _canMatch(recent, item, imdb, localId) &&
        Film2MediaAccount.isSiteOrigin(account.siteOrigin, recent.page)) {
      final specs = await inspect(recent);
      if (specs != null) return specs;
    }

    final title = item.title.trim();
    final normalizedTitle = normTitle(title);
    final queries = {
      if (title.isNotEmpty) title,
      ?imdb,
      if (normalizedTitle.isNotEmpty && normalizedTitle != title.toLowerCase())
        normalizedTitle,
    };
    for (final query in queries) {
      final results = await _searchTitles(query);
      for (final candidate in results) {
        if (!_canMatch(candidate, item, imdb, localId)) continue;
        final hit = candidate.item;
        if (hit.id == localId || (imdb != null && hit.imdbId == imdb)) {
          final specs = await inspect(candidate);
          if (specs != null) return specs;
        } else if (item.year != null &&
            item.year == hit.year &&
            normalizedTitle.isNotEmpty &&
            (normTitle(hit.title) == normalizedTitle ||
                normTitle(candidate.localizedTitle) == normalizedTitle)) {
          unresolved[candidate.page] = candidate;
        }
      }
    }

    if (unresolved.length == 1) {
      final specs = await inspect(unresolved.values.single);
      if (specs != null) return specs;
    }
    throw ContentSourceFailure.notFound(
      foundTitle
          ? 'No matching Film2Media downloads were found.'
          : attempted.isEmpty && unresolved.isEmpty
          ? 'Film2Media has no matching title.'
          : 'Film2Media could not verify the selected IMDb title.',
    );
  }

  static bool _canMatch(
    _Film2MediaTitle candidate,
    MediaItem item,
    String? imdb,
    String? localId,
  ) {
    final hit = candidate.item;
    return hit.kind == item.kind &&
        (imdb == null || hit.imdbId == null || hit.imdbId == imdb) &&
        (localId == null || hit.id == localId);
  }

  Future<Document?> _verifiedPage(
    _Film2MediaTitle candidate,
    MediaItem item,
    String? imdb,
  ) async {
    final ProviderHttpResponse response;
    try {
      response = await account.getAuthenticated(candidate.page);
    } on ContentSourceFailure catch (failure) {
      if (failure.code == 'provider.not_found') return null;
      rethrow;
    }
    if (response.statusCode != 200 || response.contentType != 'text/html') {
      throw const ContentSourceFailure.invalidResponse();
    }
    final document = html.parse(
      utf8.decode(response.body, allowMalformed: true),
    );
    final pageIds = _pageImdbIds(document);
    final row = candidate.item;
    final expected = imdb ?? row.imdbId;
    if (pageIds.isNotEmpty) {
      // A caller without IMDb can use one identity independently confirmed
      // by the provider's detail page for the already matched title and year.
      return pageIds.length == 1 &&
              (expected == null || pageIds.single == expected)
          ? document
          : null;
    }
    final path = Uri.tryParse(
      document
              .querySelector('meta[property="og:url"]')
              ?.attributes['content'] ??
          '',
    );
    final canonical = path == null ? null : account.siteOrigin.resolveUri(path);
    if (expected != null &&
        row.imdbId == expected &&
        (item.year == null || row.year == null || item.year == row.year) &&
        canonical != null &&
        Film2MediaAccount.isKnownProviderOrigin(canonical) &&
        canonical.path == candidate.page.path) {
      return document;
    }
    return null;
  }

  @override
  Future<void> dispose() async {}

  /// Pure parser exposed for fixture tests. Actor/term records are discarded.
  static List<MediaItem> parseSearchResults(String body, Uri origin) =>
      List<MediaItem>.unmodifiable(
        _parseResults(body, origin).map((entry) => entry.item),
      );

  static final _providerId = RegExp(
    r'^film2media:(movie|series):([A-Za-z0-9_-]+)(?::s(\d+)e(\d+))?$',
  );
  static final _imdbPattern = RegExp(r'^tt\d+$');

  static List<_Film2MediaTitle> _parseResults(String body, Uri origin) {
    Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException catch (error) {
      throw ContentSourceFailure.invalidResponse(error);
    }
    if (decoded is! List) throw const ContentSourceFailure.invalidResponse();
    final titles = <_Film2MediaTitle>[];
    final seen = <String>{};
    for (final row in decoded) {
      if (row is! Map) continue;
      final type = row['type']?.toString();
      final kind = switch (type) {
        'post' => 'movie',
        'series' => 'series',
        _ => null,
      };
      final rawId = (row['post_id'] ?? row['id'])?.toString().trim();
      final rawTitle = row['title']?.toString() ?? '';
      final url = row['url']?.toString();
      if (kind == null ||
          rawId == null ||
          rawId.isEmpty ||
          rawTitle.isEmpty ||
          url == null ||
          url.isEmpty) {
        continue;
      }
      final id = 'film2media:$kind:$rawId';
      final path = Uri.tryParse(url);
      if (path == null) continue;
      final page = origin.resolveUri(path);
      if (!Film2MediaAccount.isSiteOrigin(origin, page) || !seen.add(id)) {
        continue;
      }
      final title = (html.parseFragment(rawTitle).text ?? '').trim();
      if (title.isEmpty) continue;
      final imdb = _normalizeImdb(row['imdb_id']?.toString());
      final year = int.tryParse(row['year']?.toString() ?? '');
      titles.add(
        _Film2MediaTitle(
          MediaItem(
            id: id,
            title: title,
            kind: kind == 'movie' ? MediaKind.movie : MediaKind.episode,
            imdbId: imdb,
            year: year,
          ),
          page,
          html.parseFragment(row['title_fa']?.toString() ?? '').text ?? '',
        ),
      );
    }
    return titles;
  }

  static String? _normalizeImdb(String? value) {
    final normalized = value?.trim().toLowerCase();
    return normalized != null && _imdbPattern.hasMatch(normalized)
        ? normalized
        : null;
  }

  static Set<String> _pageImdbIds(Document document) {
    final ids = <String>{};
    for (final anchor in document.querySelectorAll('a[href]')) {
      final uri = Uri.tryParse(anchor.attributes['href'] ?? '');
      if (uri == null ||
          (uri.host != 'www.imdb.com' && uri.host != 'imdb.com') ||
          uri.pathSegments.length < 2 ||
          uri.pathSegments.first != 'title') {
        continue;
      }
      final imdb = _normalizeImdb(uri.pathSegments[1]);
      if (imdb != null) ids.add(imdb);
    }
    return ids;
  }

  /// Pure detail-page parser used to validate fixture-backed download rows.
  static List<SourceSpec> parseDownloadOptions(
    String body, {
    required Uri origin,
    required String id,
    required bool series,
    required int? season,
    required int? episode,
  }) =>
      _parseDownloads(
        html.parse(body),
        origin: origin,
        id: id,
        series: series,
      )[(season, episode)] ??
      const [];

  static _DownloadInventory _parseDownloads(
    Document document, {
    required Uri origin,
    required String id,
    required bool series,
  }) {
    if (series) {
      final fdl = _parseFdlSeriesDownloads(document, origin: origin, id: id);
      if (fdl.isNotEmpty) return fdl;
    }
    final fdlMovieAnchors = series
        ? const <Element>[]
        : document.querySelectorAll('.fdl .fdl-row a.fdl-btn.fdl-main[href]');
    final legacyAnchors = series
        ? document.querySelectorAll('.series-downloaditems a.btn-default[href]')
        : document.querySelectorAll('.download-list a.btn-download[href]');
    final anchors = <Element>[...fdlMovieAnchors, ...legacyAnchors];
    final downloads = <(int?, int?), List<SourceSpec>>{};
    final seen = <((int?, int?), Uri)>{};
    for (final anchor in anchors) {
      final href = anchor.attributes['href']?.trim();
      if (href == null || href.isEmpty) continue;
      final path = Uri.tryParse(href);
      if (path == null) continue;
      final uri = origin.resolveUri(path);
      if (uri.scheme != 'https' ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty) {
        continue;
      }
      final filename = uri.pathSegments.lastOrNull;
      // The movie rows also have web player, subtitle, and copy controls with
      // this same CSS class. The real download link identifies the media file.
      if (filename == null ||
          !_mediaFile.hasMatch(filename) ||
          uri.queryParameters.containsKey('playit')) {
        continue;
      }
      final context = _downloadContextFor(anchor, series: series);
      final key = series ? _episodeFor(anchor, filename) : (null, null);
      if (key == null || !seen.add((key, uri))) continue;
      final (season, episode) = key;
      final specs = downloads.putIfAbsent(key, () => []);
      final quality = RegExp(
        r'(2160|1440|1080|720|480|360)p',
        caseSensitive: false,
      ).firstMatch(context)?.group(0)?.toLowerCase();
      final audioOnly = filename.toLowerCase().endsWith('.mka');
      final label = context.isEmpty ? (quality ?? 'Download') : context;
      final stableKey = <String>[
        'direct',
        id,
        season?.toString() ?? '0',
        episode?.toString() ?? '0',
        quality ?? 'audio',
        '${specs.length}',
      ].join(':');
      specs.add(
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: uri,
          headers: const {},
          label: audioOnly ? 'Audio · $label' : label,
          quality: audioOnly ? null : quality,
          fileHint: filename,
          seasonNumber: series ? season : null,
          episodeNumber: series ? episode : null,
          cacheKey: stableKey,
        ),
      );
    }
    return {
      for (final entry in downloads.entries)
        entry.key: List<SourceSpec>.unmodifiable(entry.value),
    };
  }

  static String _downloadContextFor(Element anchor, {required bool series}) {
    if (!series && anchor.classes.contains('fdl-btn')) {
      final row = _closestClass(anchor, 'fdl-row');
      final qualitySection = _closestClass(anchor, 'fdl-q');
      final list = _closestClass(anchor, 'fdl-list');
      final tabLabel = switch (list?.attributes['id']) {
        'fdl-p-dub' => 'دوبله فارسی',
        'fdl-p-sub' => 'زیرنویس چسبیده',
        _ => null,
      };
      final parts = <String>[
        ?qualitySection?.querySelector('.fdl-qname')?.text,
        ?row?.querySelector('.fdl-spec')?.text,
        ?row?.querySelector('.fdl-sub')?.text,
        ?tabLabel,
      ];
      final joined = parts
          .join(' ')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (joined.isNotEmpty) return joined;
    }
    return [
      anchor.text,
      anchor.parent?.text,
      anchor.parent?.parent?.text,
    ].whereType<String>().join(' ').replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static Element? _closestClass(Element element, String className) {
    Element? current = element;
    while (current != null) {
      if (current.classes.contains(className)) return current;
      current = current.parent;
    }
    return null;
  }

  static _DownloadInventory _parseFdlSeriesDownloads(
    Document document, {
    required Uri origin,
    required String id,
  }) {
    final container = document.querySelector('.fdl');
    final script = container?.querySelector('script[type="application/json"]');
    if (container == null || script == null) return const {};
    Object? decoded;
    try {
      decoded = jsonDecode(script.text);
    } on FormatException {
      return const {};
    }
    if (decoded is! Map) return const {};
    final rawBase = decoded['base'];
    final rawSeasons = decoded['seasons'];
    if (rawBase is! Map || rawSeasons is! List) return const {};

    final bases = <String, Uri>{};
    for (final entry in rawBase.entries) {
      final rawUrl = entry.value?.toString().trim();
      if (rawUrl == null || rawUrl.isEmpty) continue;
      final parsed = Uri.tryParse(rawUrl);
      if (parsed == null ||
          parsed.scheme != 'https' ||
          parsed.host.isEmpty ||
          parsed.userInfo.isNotEmpty) {
        continue;
      }
      bases[entry.key.toString()] = parsed;
    }
    if (bases.isEmpty) return const {};

    final seasonButtons = <int, int>{};
    for (final button in container.querySelectorAll('button.fdl-season')) {
      final index = int.tryParse(button.attributes['data-season'] ?? '');
      final number = _seasonFromHeading(button.text);
      if (index != null && number != null) {
        seasonButtons[index] = number;
      }
    }

    final downloads = <(int?, int?), List<SourceSpec>>{};
    final seen = <((int?, int?), Uri)>{};

    for (var seasonIndex = 0; seasonIndex < rawSeasons.length; seasonIndex++) {
      final seasonMap = rawSeasons[seasonIndex];
      if (seasonMap is! Map) continue;
      final types = seasonMap['types'];
      if (types is! Map) continue;
      final defaultSeason = seasonButtons[seasonIndex] ?? (seasonIndex + 1);
      for (final typeEntry in types.entries) {
        final typeKey = typeEntry.key.toString();
        final typeLabel = switch (typeKey) {
          'dub' => 'دوبله فارسی',
          'sub' => 'زیرنویس چسبیده',
          _ => typeKey,
        };
        final buckets = typeEntry.value;
        if (buckets is! List) continue;
        for (final bucket in buckets) {
          if (bucket is! Map) continue;
          final rawQ = bucket['q']?.toString().trim() ?? '';
          final rawSpec = bucket['spec']?.toString().trim() ?? '';
          final eps = bucket['eps'];
          if (eps is! List) continue;
          for (final ep in eps) {
            if (ep is! List || ep.length < 7) continue;
            final baseKey = ep[5]?.toString();
            final rawRelPath = ep[6]?.toString().trim();
            final baseUri = baseKey == null ? null : bases[baseKey];
            if (baseUri == null || rawRelPath == null || rawRelPath.isEmpty) {
              continue;
            }
            final normalizedBase = baseUri.path.endsWith('/')
                ? baseUri
                : baseUri.replace(path: '${baseUri.path}/');
            final rel = rawRelPath.startsWith('/')
                ? rawRelPath.substring(1)
                : rawRelPath;
            if (rel.contains('..')) continue;
            final effective = normalizedBase.resolve(rel);
            if (effective.scheme != 'https' ||
                effective.host != normalizedBase.host ||
                effective.userInfo.isNotEmpty ||
                effective.queryParameters.containsKey('playit')) {
              continue;
            }
            final filename = effective.pathSegments.lastOrNull;
            if (filename == null || !_mediaFile.hasMatch(filename)) continue;
            final fileTag = _episodeTag.firstMatch(filename);
            final seasonNumber =
                _number(fileTag?.group(1)) ?? defaultSeason;
            final epFromTuple = ep[0] is num ? (ep[0] as num).toInt() : null;
            final episodeNumber =
                _number(fileTag?.group(2)) ?? epFromTuple;
            if (episodeNumber == null) continue;
            final key = (seasonNumber, episodeNumber);
            if (!seen.add((key, effective))) continue;

            final sizeMb = ep[3] is num ? (ep[3] as num).toDouble() : null;
            final expectedBytes =
                sizeMb != null && sizeMb > 0 ? (sizeMb * 1024 * 1024).round() : null;
            final quality = RegExp(
              r'(2160|1440|1080|720|480|360)p',
              caseSensitive: false,
            ).firstMatch('$rawQ $filename')?.group(0)?.toLowerCase();
            final audioOnly = filename.toLowerCase().endsWith('.mka') ||
                rawQ == 'صوت';
            final labelParts = <String>[
              if (rawQ.isNotEmpty) rawQ,
              if (rawSpec.isNotEmpty) rawSpec,
              if (typeLabel.isNotEmpty) typeLabel,
            ];
            final baseLabel =
                labelParts.isEmpty ? (quality ?? 'Download') : labelParts.join(' · ');
            final specs = downloads.putIfAbsent(key, () => []);
            final stableKey = <String>[
              'direct',
              id,
              '$seasonNumber',
              '$episodeNumber',
              quality ?? 'audio',
              '${specs.length}',
            ].join(':');
            specs.add(
              SourceSpec(
                kind: SourceKind.httpUrl,
                uri: effective,
                headers: const {},
                label: audioOnly && !baseLabel.startsWith('Audio')
                    ? 'Audio · $baseLabel'
                    : baseLabel,
                quality: audioOnly ? null : quality,
                expectedBytes: expectedBytes,
                fileHint: filename,
                seasonNumber: seasonNumber,
                episodeNumber: episodeNumber,
                cacheKey: stableKey,
              ),
            );
          }
        }
      }
    }
    return {
      for (final entry in downloads.entries)
        entry.key: List<SourceSpec>.unmodifiable(entry.value),
    };
  }

  static (int, int)? _episodeFor(Element anchor, String filename) {
    var seasonContainer = anchor.parent;
    while (seasonContainer != null &&
        !seasonContainer.classes.contains('download-season')) {
      seasonContainer = seasonContainer.parent;
    }
    final heading = seasonContainer?.querySelector('[data-bs-target]');
    final seasonFromHeading = _seasonFromHeading(
      heading?.nodes.firstOrNull?.text ?? heading?.text ?? '',
    );
    final fileTag = _episodeTag.firstMatch(filename);
    final parent = anchor.parent;
    final rowText = _normalizeDigits(
      parent == null || parent.classes.contains('series-downloaditems')
          ? anchor.text
          : parent.text,
    );
    final rowTag = _episodeTag.firstMatch(rowText);
    final episodeFromLabel = _number(
      _episodeLabel.firstMatch(rowText)?.group(1),
    );
    final season =
        _number(fileTag?.group(1)) ??
        _number(rowTag?.group(1)) ??
        seasonFromHeading;
    final episode =
        _number(fileTag?.group(2)) ??
        _number(rowTag?.group(2)) ??
        episodeFromLabel;
    if (season == null ||
        episode == null ||
        (seasonFromHeading != null && seasonFromHeading != season) ||
        (episodeFromLabel != null && episodeFromLabel != episode) ||
        (rowTag != null &&
            (_number(rowTag.group(1)) != season ||
                _number(rowTag.group(2)) != episode))) {
      return null;
    }
    return (season, episode);
  }

  static final _episodeTag = RegExp(
    r's(\d{1,3})[ ._-]*e(\d{1,3})(?!\d)',
    caseSensitive: false,
  );
  static final _episodeLabel = RegExp(
    r'(?:episode|ep|قسمت)\s*0*(\d+)',
    caseSensitive: false,
  );
  static final _seasonLabel = RegExp(
    r'(?:season|فصل)\s*0*(\d+)',
    caseSensitive: false,
  );
  static const _seasonOrdinals = [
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

  static int? _number(String? value) =>
      value == null ? null : int.tryParse(value);

  static int? _seasonFromHeading(String heading) {
    final text = _normalizeDigits(heading);
    final number = _number(_seasonLabel.firstMatch(text)?.group(1));
    if (number != null) return number;
    for (final (index, word) in _seasonOrdinals.indexed) {
      if (text.trimLeft().startsWith('فصل $word')) return index + 1;
    }
    return null;
  }

  static String _normalizeDigits(String text) {
    const digits = '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩';
    return text.replaceAllMapped(
      RegExp('[$digits]'),
      (match) => '${digits.indexOf(match[0]!) % 10}',
    );
  }

  static final _mediaFile = RegExp(
    r'\.(mkv|mp4|webm|m4v|mov|avi|ts|mka)$',
    caseSensitive: false,
  );
}

class _Film2MediaTitle {
  const _Film2MediaTitle(this.item, this.page, this.localizedTitle);
  final MediaItem item;
  final Uri page;
  final String localizedTitle;
}

typedef _DownloadInventory = Map<(int?, int?), List<SourceSpec>>;

class _Film2MediaInventory {
  _Film2MediaInventory({
    required this.show,
    required this.origin,
    required this.site,
    required this.session,
    required this.downloads,
  });

  final (String, String?, int?) show;
  final Uri origin;
  final Uri site;
  final int session;
  final _DownloadInventory downloads;
  final age = Stopwatch()..start();
}
