import 'dart:convert';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:html/dom.dart';
import 'package:html/parser.dart' as html;

import 'content_source_failure.dart';
import 'cross_match.dart';
import 'provider_http.dart';
import 'zarfilm_account.dart';

/// IMDb-aware stream resolver and quick-search adapter for ZarFilm.
///
/// Uses pure Dart HTTP against ZarFilm's owner-confirmed advanced IMDb search
/// (`/?advsearch=on&imdbID=<tt...>&search_posttype=<post|series>`), fallback
/// AJAX quick search (`POST /wp-admin/admin-ajax.php?action=searchajaxstr`),
/// and inline signed `dl*.dlfreez.com` download boxes for movies and series.
class ZarFilmProvider implements SourceProvider {
  ZarFilmProvider({required this.account, this.logger});

  final ZarFilmAccount account;
  final AppLogger? logger;

  _ZarEpisodeInventory? _episodeInventory;
  final Map<String, _ZarSearchHit> _recentSearch = {};

  @override
  String get id => 'zarfilm';

  @override
  String get displayName => 'ZarFilm';

  /// Route check for the ZarFilm site host (public home page; no user
  /// credentials sent).
  List<RouteCheck> routeChecks() => hostChecks(
    account.origin.resolve('/'),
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
    final hits = await _searchAjax(trimmed);
    _recentSearch
      ..clear()
      ..addEntries(hits.map((hit) => MapEntry(hit.item.id, hit)));
    return MediaPage(
      items: hits.take(limit).map((hit) => hit.item).toList(),
      total: null,
      hasMore: false,
    );
  }

  Future<List<_ZarSearchHit>> _searchAjax(String query) async {
    final uri = account.origin.replace(
      path: '/wp-admin/admin-ajax.php',
      queryParameters: const {'action': 'searchajaxstr'},
    );
    final response = await account.postAuthenticatedForm(uri, {'str': query});
    if (response.statusCode != 200) {
      throw const ContentSourceFailure.invalidResponse();
    }
    return _parseAjaxHits(
      utf8.decode(response.body, allowMalformed: true),
      account.origin,
    );
  }

  Future<List<_ZarSearchHit>> _searchByImdb(
    String imdbId, {
    required bool series,
  }) async {
    final uri = account.origin.replace(
      path: '/',
      queryParameters: {
        'advsearch': 'on',
        'imdbID': imdbId,
        'search_posttype': series ? 'series' : 'post',
      },
    );
    final response = await account.getAuthenticated(uri);
    if (response.statusCode != 200 || response.contentType != 'text/html') {
      throw const ContentSourceFailure.invalidResponse();
    }
    return _parseArchiveHits(
      utf8.decode(response.body, allowMalformed: true),
      account.origin,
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
        'The ZarFilm title kind does not match.',
      );
    }

    final imdb = _normalizeImdb(item.imdbId);
    final providerMatch = _providerId.firstMatch(item.id);
    final localId = providerMatch == null
        ? null
        : 'zarfilm:${providerMatch[1]}:${providerMatch[2]}';
    final showKey = localId ?? imdb;
    final episodeKey = series
        ? (item.seasonNumber!, item.episodeNumber!)
        : null;

    final cached = _episodeInventory;
    if (series &&
        showKey != null &&
        episodeKey != null &&
        cached != null &&
        cached.show == (showKey, imdb, item.year) &&
        cached.origin == account.origin &&
        cached.session == account.sessionRevision &&
        cached.age.elapsed < const Duration(minutes: 2)) {
      final hit = cached.episodes[episodeKey];
      if (hit != null && hit.isNotEmpty) return hit;
    }

    final attempted = <Uri>{};
    var foundPage = false;

    Future<List<SourceSpec>?> inspectPage(_ZarSearchHit hit) async {
      if (attempted.length >= 4 || !attempted.add(hit.page)) return null;
      final reqOrigin = account.origin;
      final reqSession = account.sessionRevision;

      final ProviderHttpResponse response;
      try {
        response = await account.getAuthenticated(hit.page);
      } on ContentSourceFailure catch (failure) {
        if (failure.code == 'provider.not_found') return null;
        rethrow;
      }
      if (reqOrigin != account.origin ||
          reqSession != account.sessionRevision) {
        throw const ContentSourceFailure.authRequired(
          'The ZarFilm session changed. Try again.',
        );
      }
      if (response.statusCode != 200 || response.contentType != 'text/html') {
        throw const ContentSourceFailure.invalidResponse();
      }
      final body = utf8.decode(response.body, allowMalformed: true);
      final document = html.parse(body);

      if (!_verifyPageImdb(document, imdb)) {
        return null;
      }
      foundPage = true;

      if (!series) {
        final specs = _parseMovieDocument(
          document,
          origin: reqOrigin,
          stableId: hit.item.id,
        );
        return specs.isEmpty ? null : specs;
      }

      final allEpisodes = _parseSeriesDocument(
        document,
        origin: reqOrigin,
        stableId: hit.item.id,
      );
      if (showKey != null && allEpisodes.isNotEmpty) {
        _episodeInventory = _ZarEpisodeInventory(
          show: (showKey, imdb, item.year),
          origin: reqOrigin,
          session: reqSession,
          episodes: allEpisodes,
        );
      }
      final specs = allEpisodes[episodeKey!];
      return specs == null || specs.isEmpty ? null : specs;
    }

    // Fast path 1: recent search result matched by local provider ID.
    final recent = localId == null ? null : _recentSearch[localId];
    if (recent != null &&
        _canMatch(recent, item, localId) &&
        ZarFilmAccount.isSiteOrigin(account.origin, recent.page)) {
      final specs = await inspectPage(recent);
      if (specs != null) return specs;
    }

    // Fast path 2: owner-confirmed advanced IMDb search.
    if (imdb != null) {
      final imdbHits = await _searchByImdb(imdb, series: series);
      for (final hit in imdbHits) {
        if (!_canMatch(hit, item, localId)) continue;
        final specs = await inspectPage(hit);
        if (specs != null) return specs;
      }
    }

    // Fallback: AJAX quick search (`searchajaxstr`) + title/year matching.
    final title = item.title.trim();
    final normalizedTitle = normTitle(title);
    final queries = <String>{
      if (title.isNotEmpty) title,
      if (normalizedTitle.isNotEmpty && normalizedTitle != title.toLowerCase())
        normalizedTitle,
    };
    final scored = <_ZarSearchHit>[];
    final seenPages = <Uri>{};
    for (final query in queries) {
      final hits = await _searchAjax(query);
      for (final hit in hits) {
        if (!_canMatch(hit, item, localId) || !seenPages.add(hit.page)) {
          continue;
        }
        final normHit = normTitle(hit.item.title);
        final exactTitle =
            normalizedTitle.isNotEmpty && normHit == normalizedTitle;
        final yearMatches =
            item.year == null || hit.item.year == null || item.year == hit.item.year;
        if (exactTitle && yearMatches) {
          scored.insert(0, hit);
        } else if (yearMatches || imdb != null) {
          scored.add(hit);
        }
      }
    }
    for (final candidate in scored) {
      final specs = await inspectPage(candidate);
      if (specs != null) return specs;
    }

    throw ContentSourceFailure.notFound(
      foundPage
          ? 'No matching ZarFilm downloads were found.'
          : 'ZarFilm has no matching title.',
    );
  }

  static bool _canMatch(
    _ZarSearchHit candidate,
    MediaItem item,
    String? localId,
  ) {
    final hit = candidate.item;
    return hit.kind == item.kind && (localId == null || hit.id == localId);
  }

  static bool _verifyPageImdb(Document document, String? expectedImdb) {
    if (expectedImdb == null) return true;
    final pageIds = <String>{};
    for (final anchor in document.querySelectorAll('a[href]')) {
      final href = anchor.attributes['href'];
      if (href == null || !href.contains('imdb.com/title/')) continue;
      final uri = Uri.tryParse(href);
      if (uri == null || uri.pathSegments.length < 2) continue;
      final id = _normalizeImdb(uri.pathSegments[1]);
      if (id != null) pageIds.add(id);
    }
    if (pageIds.isEmpty) return false;
    return pageIds.contains(expectedImdb);
  }

  @override
  Future<void> dispose() async {}

  // ---------------------------------------------------------------------------
  // Pure parsers exposed for deterministic fixture tests
  // ---------------------------------------------------------------------------

  static List<MediaItem> parseSearchResults(String body, Uri origin) =>
      List<MediaItem>.unmodifiable(
        _parseAjaxHits(body, origin).map((hit) => hit.item),
      );

  static List<MediaItem> parseArchiveResults(String htmlBody, Uri origin) =>
      List<MediaItem>.unmodifiable(
        _parseArchiveHits(htmlBody, origin).map((hit) => hit.item),
      );

  static List<_ZarSearchHit> _parseAjaxHits(String body, Uri origin) {
    String snippet = body;
    final trimmed = body.trim();
    if (trimmed.startsWith('"')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is String) snippet = decoded;
      } on FormatException catch (error) {
        throw ContentSourceFailure.invalidResponse(error);
      }
    }
    final document = html.parse(snippet);
    final hits = <_ZarSearchHit>[];
    final seen = <String>{};
    for (final anchor in document.querySelectorAll('a.zf-quick-result[href]')) {
      final rawHref = anchor.attributes['href']?.trim();
      final title = anchor.querySelector('strong')?.text.trim() ?? '';
      if (rawHref == null || rawHref.isEmpty || title.isEmpty) continue;
      final parsed = Uri.tryParse(rawHref);
      if (parsed == null) continue;
      final page = origin.resolveUri(parsed);
      if (!ZarFilmAccount.isSiteOrigin(origin, page)) continue;

      final metaText = _normalizeDigits(
        anchor.querySelector('small')?.text ?? '',
      );
      final isSeries =
          metaText.contains('سریال') || page.pathSegments.contains('series');
      final kindSlug = isSeries ? 'series' : 'movie';
      final slug = _slugFromPath(page.path);
      if (slug == null || slug.isEmpty) continue;
      final id = 'zarfilm:$kindSlug:$slug';
      if (!seen.add(id)) continue;

      final year = int.tryParse(
        RegExp(r'(19|20)\d{2}').firstMatch(metaText)?.group(0) ?? '',
      );
      hits.add(
        _ZarSearchHit(
          MediaItem(
            id: id,
            title: title,
            kind: isSeries ? MediaKind.episode : MediaKind.movie,
            year: year,
          ),
          page,
        ),
      );
    }
    return hits;
  }

  static List<_ZarSearchHit> _parseArchiveHits(String htmlBody, Uri origin) {
    final document = html.parse(htmlBody);
    final hits = <_ZarSearchHit>[];
    final seen = <String>{};
    for (final card in document.querySelectorAll('.zf-card-item')) {
      final link = card.querySelector('a.zf-card-link[href]');
      final rawHref = link?.attributes['href']?.trim();
      if (rawHref == null || rawHref.isEmpty) continue;
      final parsed = Uri.tryParse(rawHref);
      if (parsed == null) continue;
      final page = origin.resolveUri(parsed);
      if (!ZarFilmAccount.isSiteOrigin(origin, page)) continue;

      final article = card.querySelector('article');
      final dataType = card.attributes['data-type']?.toLowerCase();
      final isSeries =
          dataType == 'series' ||
          (article?.classes.contains('zf-card-series') ?? false) ||
          page.pathSegments.contains('series');
      final kindSlug = isSeries ? 'series' : 'movie';
      final slug = _slugFromPath(page.path);
      if (slug == null || slug.isEmpty) continue;
      final id = 'zarfilm:$kindSlug:$slug';
      if (!seen.add(id)) continue;

      final rawTitle =
          card.querySelector('h2, h3, .title, .zf-card-title')?.text.trim() ??
          (link?.attributes['aria-label'] ?? '')
              .replaceFirst(RegExp(r'^جزئیات و تماشای\s*'), '')
              .trim();
      final title = rawTitle.isEmpty ? slug.replaceAll('-', ' ') : rawTitle;
      final cardText = _normalizeDigits(card.text);
      final year = int.tryParse(
        RegExp(r'(19|20)\d{2}').firstMatch(cardText)?.group(0) ?? '',
      );
      hits.add(
        _ZarSearchHit(
          MediaItem(
            id: id,
            title: title,
            kind: isSeries ? MediaKind.episode : MediaKind.movie,
            year: year,
          ),
          page,
        ),
      );
    }
    return hits;
  }

  /// Parses all movie `.inner_dl_box_n_single` sections (`subtitle_row` /
  /// `double_row`) including separate `.sound_link` `.mka` dubbed audio files.
  static List<SourceSpec> parseMovieDownloads(
    String htmlBody, {
    required Uri origin,
    required String id,
  }) => _parseMovieDocument(html.parse(htmlBody), origin: origin, stableId: id);

  static List<SourceSpec> _parseMovieDocument(
    Document document, {
    required Uri origin,
    required String stableId,
  }) {
    final specs = <SourceSpec>[];
    final seen = <String>{};

    for (final box in document.querySelectorAll('.inner_dl_box_n_single')) {
      final header = box.querySelector('.label_dl_row');
      final headerText = header?.text.trim() ?? '';
      final isDubbedBox =
          (header?.classes.contains('double_row') ?? false) ||
          headerText.contains('دوبله');

      for (final row in box.querySelectorAll('.item_row_dl')) {
        final qName = row.querySelector('.quality_name')?.text.trim() ?? '';
        final encoder = row
            .querySelector('.enco_meta')
            ?.text
            .replaceFirst(RegExp(r'انکود\s*'), '')
            .trim();
        final sizeText = row.querySelector('.size_meta')?.text ?? '';
        final subMeta = row.querySelector('.sub_meta')?.text ?? '';
        final bytes = _parseSize(sizeText);

        for (final anchor in row.querySelectorAll('a.dllink[href]')) {
          final href = anchor.attributes['href']?.trim();
          if (href == null || href.isEmpty) continue;
          final parsed = Uri.tryParse(href);
          if (parsed == null) continue;
          final uri = origin.resolveUri(parsed);
          if (uri.scheme != 'https' ||
              uri.host.isEmpty ||
              uri.userInfo.isNotEmpty) {
            continue;
          }
          final filename = uri.pathSegments.lastOrNull;
          if (filename == null || !_mediaFile.hasMatch(filename)) continue;

          final dedup = '${uri.host}${uri.path}';
          if (!seen.add(dedup)) continue;

          final isAudioOnly =
              anchor.classes.contains('sound_link') ||
              filename.toLowerCase().endsWith('.mka');
          final isDubbed =
              isDubbedBox ||
              anchor.classes.contains('double_link') ||
              _dubbedToken.hasMatch(filename);
          final isHardSub = _hardSubToken.hasMatch('$subMeta $filename');
          final isSoftSub =
              !isHardSub && _softSubToken.hasMatch('$subMeta $filename');
          final quality = isAudioOnly
              ? null
              : _extractQuality('$qName $filename');
          final codec = isAudioOnly ? null : _extractCodec('$qName $filename');
          final hdr = isAudioOnly ? null : _extractHdr('$qName $filename');
          final source = isAudioOnly
              ? null
              : _extractSource('$qName $filename');
          final cleanEncoder =
              encoder != null &&
                  encoder.isNotEmpty &&
                  encoder.toLowerCase() != 'unknown'
              ? encoder
              : null;

          final editionKey = isAudioOnly
              ? 'dub_audio'
              : isDubbed
              ? 'dubbed'
              : isHardSub
              ? 'hardsub'
              : isSoftSub
              ? 'softsub'
              : 'original';

          final labelParts = <String>[
            if (isAudioOnly) 'Dub Audio',
            ?quality,
            ?source,
            ?hdr,
            ?codec,
            if (!isAudioOnly && isDubbed) 'Dubbed',
            if (!isAudioOnly && isHardSub) 'HardSub',
            if (!isAudioOnly && isSoftSub) 'SoftSub',
            if (!isAudioOnly && !isDubbed && !isHardSub && !isSoftSub)
              'Original',
            ?cleanEncoder,
          ];

          specs.add(
            SourceSpec(
              kind: SourceKind.httpUrl,
              uri: uri,
              headers: const {},
              fileHint: filename,
              expectedBytes: isAudioOnly ? null : bytes,
              label: labelParts.join(' · '),
              quality: quality,
              cacheKey:
                  'direct:$stableId:0:0:$editionKey:${quality ?? 'audio'}:${specs.length}',
            ),
          );
        }
      }
    }
    return List<SourceSpec>.unmodifiable(specs);
  }

  /// Parses all inline `.row_season_n_dl` series seasons and episodes.
  static Map<(int, int), List<SourceSpec>> parseSeriesDownloads(
    String htmlBody, {
    required Uri origin,
    required String id,
  }) => _parseSeriesDocument(
    html.parse(htmlBody),
    origin: origin,
    stableId: id,
  );

  static Map<(int, int), List<SourceSpec>> _parseSeriesDocument(
    Document document, {
    required Uri origin,
    required String stableId,
  }) {
    final result = <(int, int), List<SourceSpec>>{};
    final seen = <((int, int), String)>{};

    for (final seasonBox in document.querySelectorAll('.row_season_n_dl')) {
      final headingText = _normalizeDigits(
        seasonBox.querySelector('.season_name')?.text ?? '',
      );
      final seasonFromHeading = _parseInt(
        _seasonLabel.firstMatch(headingText)?.group(1),
      );

      for (final qRow in seasonBox.querySelectorAll('.item_quality_n_row')) {
        final labelEl = qRow.querySelector('.label_row_q_n');
        final labelText = labelEl?.text.trim() ?? '';
        final isDubbed =
            (labelEl?.classes.contains('dubled_ba') ?? false) ||
            labelText.contains('دوبله');
        final metaQuality =
            qRow.querySelector('.quality_item_meta .value_meta_qu')?.text ??
            qRow.querySelector('.quality_title_item')?.text ??
            '';
        final subType =
            qRow.querySelector('.sub_type_item_meta')?.text.trim() ?? '';
        final sizeText =
            qRow.querySelectorAll('.value_meta_qu').map((e) => e.text).join(' ');
        final bytes = _parseSize(sizeText);

        for (final anchor in qRow.querySelectorAll(
          '.inner_parts_holder .item_part a.dllinkhref[href]',
        )) {
          final href = anchor.attributes['href']?.trim();
          if (href == null || href.isEmpty) continue;
          final parsed = Uri.tryParse(href);
          if (parsed == null) continue;
          final uri = origin.resolveUri(parsed);
          if (uri.scheme != 'https' ||
              uri.host.isEmpty ||
              uri.userInfo.isNotEmpty) {
            continue;
          }
          final filename = uri.pathSegments.lastOrNull;
          if (filename == null || !_mediaFile.hasMatch(filename)) continue;

          final coords = _episodeCoords(
            filename: filename,
            linkText: anchor.text,
            seasonFromHeading: seasonFromHeading,
          );
          if (coords == null) continue;

          final dedup = (coords, '${uri.host}${uri.path}');
          if (!seen.add(dedup)) continue;

          final isHardSub = _hardSubToken.hasMatch('$subType $filename');
          final isSoftSub =
              !isHardSub && _softSubToken.hasMatch('$subType $filename');
          final quality = _extractQuality('$metaQuality $filename');
          final codec = _extractCodec('$metaQuality $filename');
          final hdr = _extractHdr('$metaQuality $filename');
          final source = _extractSource('$metaQuality $filename');
          final rowDubbed = isDubbed || _dubbedToken.hasMatch(filename);
          final editionKey = rowDubbed
              ? 'dubbed'
              : isHardSub
              ? 'hardsub'
              : isSoftSub
              ? 'softsub'
              : 'original';

          final labelParts = <String>[
            ?quality,
            ?source,
            ?hdr,
            ?codec,
            if (rowDubbed) 'Dubbed',
            if (isHardSub) 'HardSub',
            if (isSoftSub) 'SoftSub',
            if (!rowDubbed && !isHardSub && !isSoftSub) 'Original',
          ];

          final list = result.putIfAbsent(coords, () => []);
          list.add(
            SourceSpec(
              kind: SourceKind.httpUrl,
              uri: uri,
              headers: const {},
              fileHint: filename,
              expectedBytes: bytes,
              label: labelParts.join(' · '),
              quality: quality,
              seasonNumber: coords.$1,
              episodeNumber: coords.$2,
              cacheKey:
                  'direct:$stableId:s${coords.$1}e${coords.$2}:$editionKey:${quality ?? 'video'}:${list.length}',
            ),
          );
        }
      }
    }
    return {
      for (final entry in result.entries)
        entry.key: List<SourceSpec>.unmodifiable(entry.value),
    };
  }

  static (int, int)? _episodeCoords({
    required String filename,
    required String linkText,
    required int? seasonFromHeading,
  }) {
    final fileMatch = _episodeTag.firstMatch(filename);
    final fileSeason = _parseInt(fileMatch?.group(1));
    final fileEpisode = _parseInt(fileMatch?.group(2));
    final labelText = _normalizeDigits(linkText);
    final labelEpisode = _parseInt(_episodeLabel.firstMatch(labelText)?.group(1));

    final season = fileSeason ?? seasonFromHeading;
    final episode = fileEpisode ?? labelEpisode;
    if (season == null || episode == null) return null;
    if (seasonFromHeading != null &&
        fileSeason != null &&
        seasonFromHeading != fileSeason) {
      return null;
    }
    if (fileEpisode != null &&
        labelEpisode != null &&
        fileEpisode != labelEpisode) {
      return null;
    }
    return (season, episode);
  }

  static String? _extractQuality(String text) {
    final match = RegExp(
      r'(4320|2160|1440|1080|720|576|480|360)p',
      caseSensitive: false,
    ).firstMatch(text);
    if (match != null) return match.group(0)!.toLowerCase();
    if (RegExp(r'\b(4k|uhd)\b', caseSensitive: false).hasMatch(text)) {
      return '2160p';
    }
    return null;
  }

  static String? _extractCodec(String text) {
    if (RegExp(r'\b(hevc|x265|h\.?265)\b', caseSensitive: false).hasMatch(text)) {
      return 'H.265';
    }
    if (RegExp(r'\b(avc|x264|h\.?264)\b', caseSensitive: false).hasMatch(text)) {
      return 'H.264';
    }
    return null;
  }

  static String? _extractHdr(String text) {
    if (RegExp(r'hdr10(?:\+|plus)', caseSensitive: false).hasMatch(text)) {
      return 'HDR10+';
    }
    if (RegExp(r'\bhdr(?:10)?\b', caseSensitive: false).hasMatch(text)) {
      return 'HDR';
    }
    return null;
  }

  static String? _extractSource(String text) {
    if (RegExp(r'blu[\s._-]?ray', caseSensitive: false).hasMatch(text)) {
      return 'BluRay';
    }
    if (RegExp(r'web[\s._-]?dl', caseSensitive: false).hasMatch(text)) {
      return 'WEB-DL';
    }
    if (RegExp(r'web[\s._-]?rip', caseSensitive: false).hasMatch(text)) {
      return 'WEBRip';
    }
    return null;
  }

  static int? _parseSize(String raw) {
    final normalized = _normalizeDigits(raw)
        .replaceAll('٫', '.')
        .replaceAll(',', '')
        .trim();
    final match = RegExp(
      r'(\d+(?:\.\d+)?)\s*(gb|mb|tb|گیگابایت|مگابایت)',
      caseSensitive: false,
    ).firstMatch(normalized);
    if (match == null) return null;
    final value = double.tryParse(match.group(1)!);
    if (value == null || value <= 0) return null;
    final unit = match.group(2)!.toLowerCase();
    if (unit == 'tb') return (value * 1024 * 1024 * 1024 * 1024).round();
    if (unit == 'gb' || unit == 'گیگابایت') {
      return (value * 1024 * 1024 * 1024).round();
    }
    if (unit == 'mb' || unit == 'مگابایت') {
      return (value * 1024 * 1024).round();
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

  static String? _normalizeImdb(String? value) {
    final normalized = value?.trim().toLowerCase();
    return normalized != null && _imdbPattern.hasMatch(normalized)
        ? normalized
        : null;
  }

  static String? _slugFromPath(String path) =>
      Uri(path: path).pathSegments.where((s) => s.isNotEmpty).lastOrNull;

  static int? _parseInt(String? value) =>
      value == null ? null : int.tryParse(value);

  static final _providerId = RegExp(
    r'^zarfilm:(movie|series):([A-Za-z0-9_-]+)$',
  );
  static final _imdbPattern = RegExp(r'^tt\d+$');
  static final _seasonLabel = RegExp(
    r'(?:season|فصل)\s*0*(\d+)',
    caseSensitive: false,
  );
  static final _episodeTag = RegExp(
    r's(\d{1,3})[ ._-]*e(\d{1,3})(?!\d)',
    caseSensitive: false,
  );
  static final _episodeLabel = RegExp(
    r'(?:episode|ep|قسمت)\s*0*(\d+)',
    caseSensitive: false,
  );
  static final _dubbedToken = RegExp(
    r'(?:^|[^a-z])(?:2?dubbed|dubbing|duble|farsi\.?dub)(?=[^a-z]|$)',
    caseSensitive: false,
  );
  static final _hardSubToken = RegExp(
    r'hard[ ._-]*sub|هارد[‌ ]?ساب',
    caseSensitive: false,
  );
  static final _softSubToken = RegExp(
    r'soft[ ._-]*sub|\bsoft\b|سافت[‌ ]?ساب|زیرنویس[‌ ]?چسبیده',
    caseSensitive: false,
  );
  static final _mediaFile = RegExp(
    r'\.(mkv|mp4|webm|m4v|mov|avi|ts|mka)$',
    caseSensitive: false,
  );
}

class _ZarSearchHit {
  const _ZarSearchHit(this.item, this.page);
  final MediaItem item;
  final Uri page;
}

class _ZarEpisodeInventory {
  _ZarEpisodeInventory({
    required this.show,
    required this.origin,
    required this.session,
    required this.episodes,
  });

  final (String, String?, int?) show;
  final Uri origin;
  final int session;
  final Map<(int, int), List<SourceSpec>> episodes;
  final age = Stopwatch()..start();
}
