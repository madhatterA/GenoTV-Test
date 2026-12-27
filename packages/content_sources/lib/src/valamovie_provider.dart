import 'dart:convert';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:html/dom.dart';
import 'package:html/parser.dart' as html;

import 'content_source_failure.dart';
import 'cross_match.dart';
import 'provider_http.dart';
import 'valamovie_account.dart';

/// IMDb-aware stream resolver and quick-search adapter for ValaMovie.
///
/// Uses pure Dart HTTP against ValaMovie's first-party `v27_qs` JSON search,
/// `v83-*` movie edition panels, `dlt-*` / `v27_episodes` series AJAX picker,
/// and `/watch/<imdbId>/` JSON fallback. Never requests `/person/*` (TMDB owns
/// people/credits/artwork, and those routes are Anubis-gated).
class ValaMovieProvider implements SourceProvider {
  ValaMovieProvider({required this.account, this.logger});

  final ValaMovieAccount account;
  final AppLogger? logger;

  _ValaEpisodeInventory? _episodeInventory;
  final Map<String, _ValaSearchHit> _recentSearch = {};

  @override
  String get id => 'valamovie';

  @override
  String get displayName => 'ValaMovie';

  /// Route check for the ValaMovie site host (public home page; no user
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
    final hits = await _searchTitles(trimmed);
    _recentSearch
      ..clear()
      ..addEntries(hits.map((hit) => MapEntry(hit.item.id, hit)));
    return MediaPage(
      items: hits.take(limit).map((hit) => hit.item).toList(),
      total: null,
      hasMore: false,
    );
  }

  Future<List<_ValaSearchHit>> _searchTitles(String query) async {
    final uri = account.origin.replace(
      path: '/wp-admin/admin-ajax.php',
      queryParameters: {'action': 'v27_qs', 'q': query},
    );
    final response = await account.getAuthenticated(uri);
    if (response.statusCode != 200 ||
        response.contentType != 'application/json') {
      throw const ContentSourceFailure.invalidResponse();
    }
    return _parseSearchHits(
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
        'The ValaMovie title kind does not match.',
      );
    }

    final imdb = _normalizeImdb(item.imdbId);
    final providerMatch = _providerId.firstMatch(item.id);
    final localId = providerMatch == null
        ? null
        : 'valamovie:${providerMatch[1]}:${providerMatch[2]}';
    final showKey = localId ?? imdb;
    final episodeKey = series
        ? (item.seasonNumber!, item.episodeNumber!)
        : null;

    final cached = _episodeInventory;
    if (series &&
        showKey != null &&
        episodeKey != null &&
        cached != null &&
        cached.show == (showKey, imdb, item.year, episodeKey.$1) &&
        cached.origin == account.origin &&
        cached.site == account.siteOrigin &&
        cached.session == account.sessionRevision &&
        cached.age.elapsed < const Duration(minutes: 1)) {
      final hit = cached.episodes[episodeKey];
      if (hit != null && hit.isNotEmpty) return hit;
    }

    final attempted = <Uri>{};
    var foundPage = false;

    Future<List<SourceSpec>?> inspectPage(
      Uri pageUri, {
      String? expectedImdb,
      required String stableId,
    }) async {
      if (attempted.length >= 4 || !attempted.add(pageUri)) return null;
      final reqOrigin = account.origin;
      final reqSite = account.siteOrigin;
      final reqSession = account.sessionRevision;

      final ProviderHttpResponse response;
      try {
        response = await account.getAuthenticated(pageUri);
      } on ContentSourceFailure catch (failure) {
        if (failure.code == 'provider.not_found') return null;
        rethrow;
      }
      if (reqOrigin != account.origin ||
          reqSite != account.siteOrigin ||
          reqSession != account.sessionRevision) {
        throw const ContentSourceFailure.authRequired(
          'The ValaMovie session changed. Try again.',
        );
      }
      if (response.statusCode != 200 || response.contentType != 'text/html') {
        throw const ContentSourceFailure.invalidResponse();
      }
      final body = utf8.decode(response.body, allowMalformed: true);
      final document = html.parse(body);

      if (!_verifyPageIdentity(document, pageUri, expectedImdb)) {
        return null;
      }
      foundPage = true;

      if (!series) {
        final specs = _parseMoviePage(
          document,
          origin: reqSite,
          stableId: stableId,
        );
        return specs.isEmpty ? null : _upgradeIfNeeded(specs, pageUri);
      }

      final season = item.seasonNumber!;
      final episode = item.episodeNumber!;
      final episodeMap = await _loadSeriesSeason(
        body: body,
        document: document,
        origin: reqSite,
        stableId: stableId,
        season: season,
      );
      if (showKey != null && episodeMap.isNotEmpty) {
        _episodeInventory = _ValaEpisodeInventory(
          show: (showKey, imdb, item.year, season),
          origin: reqOrigin,
          site: reqSite,
          session: reqSession,
          episodes: episodeMap,
        );
      }
      final specs = episodeMap[(season, episode)];
      if (specs == null || specs.isEmpty) return null;
      return _upgradeIfNeeded(specs, pageUri);
    }

    // Fast path 1: recent search hit by local provider ID.
    final recent = localId == null ? null : _recentSearch[localId];
    if (recent != null &&
        _canMatch(recent, item, imdb, localId) &&
        ValaMovieAccount.isSiteOrigin(account.siteOrigin, recent.page)) {
      final specs = await inspectPage(
        recent.page,
        expectedImdb: imdb ?? recent.item.imdbId,
        stableId: recent.item.id,
      );
      if (specs != null) return specs;
    }

    // Fast path 2: ValaMovie detail URLs are deterministic by IMDb ID.
    if (imdb != null) {
      final directPath = series ? '/series/$imdb/' : '/$imdb/';
      final directSpecs = await inspectPage(
        account.siteOrigin.resolve(directPath),
        expectedImdb: imdb,
        stableId: 'valamovie:${series ? 'series' : 'movie'}:$imdb',
      );
      if (directSpecs != null) return directSpecs;
    }

    // Fallback: `v27_qs` JSON search by title, IMDb ID, and normalized title.
    final title = item.title.trim();
    final normalizedTitle = normTitle(title);
    final queries = <String>{
      if (title.isNotEmpty) title,
      ?imdb,
      if (normalizedTitle.isNotEmpty && normalizedTitle != title.toLowerCase())
        normalizedTitle,
    };
    final unresolved = <Uri, _ValaSearchHit>{};
    for (final query in queries) {
      final hits = await _searchTitles(query);
      for (final hit in hits) {
        if (!_canMatch(hit, item, imdb, localId)) continue;
        if (hit.item.id == localId || (imdb != null && hit.item.imdbId == imdb)) {
          final specs = await inspectPage(
            hit.page,
            expectedImdb: imdb ?? hit.item.imdbId,
            stableId: hit.item.id,
          );
          if (specs != null) return specs;
        } else if (item.year != null &&
            item.year == hit.item.year &&
            normalizedTitle.isNotEmpty &&
            (normTitle(hit.item.title) == normalizedTitle ||
                normTitle(hit.localizedTitle) == normalizedTitle)) {
          unresolved[hit.page] = hit;
        }
      }
    }
    if (unresolved.length == 1) {
      final only = unresolved.values.single;
      final specs = await inspectPage(
        only.page,
        expectedImdb: imdb ?? only.item.imdbId,
        stableId: only.item.id,
      );
      if (specs != null) return specs;
    }

    throw ContentSourceFailure.notFound(
      foundPage
          ? 'No matching ValaMovie downloads were found.'
          : 'ValaMovie has no matching title.',
    );
  }

  /// Checks whether detail-page `?userid=` links work directly; if the first
  /// link lacks `expires`/`md5` and rejects a cookie-less `HEAD`, falls back
  /// to `/watch/<imdbId>/`'s embedded `sources[]` signed URLs.
  Future<List<SourceSpec>> _upgradeIfNeeded(
    List<SourceSpec> specs,
    Uri detailUri,
  ) async {
    final firstVideo = specs
        .where((s) => s.quality != null && s.uri.scheme == 'https')
        .firstOrNull;
    if (firstVideo == null) return specs;
    final hasSignature =
        firstVideo.uri.queryParameters.containsKey('md5') &&
        firstVideo.uri.queryParameters.containsKey('expires');
    if (hasSignature) return specs;

    final status = await account.probeMediaStatus(firstVideo.uri);
    if (status == 200 || status == 206) return specs;
    if (status != 401 && status != 403 && status != 410) return specs;

    final imdb = _imdbFromPath(detailUri.path);
    if (imdb == null) return specs;
    try {
      final watchUri = account.siteOrigin.resolve('/watch/$imdb/');
      final response = await account.getAuthenticated(watchUri);
      if (response.statusCode != 200 || response.contentType != 'text/html') {
        return specs;
      }
      final signed = parseWatchSources(
        utf8.decode(response.body, allowMalformed: true),
      );
      if (signed.isEmpty) return specs;
      final byPath = {for (final entry in signed) entry.uri.path: entry};
      return List<SourceSpec>.unmodifiable([
        for (final spec in specs)
          if (byPath[spec.uri.path] case final upgraded?)
            SourceSpec(
              kind: spec.kind,
              uri: upgraded.uri,
              headers: spec.headers,
              fileHint: spec.fileHint,
              expectedBytes: spec.expectedBytes,
              label: _mergeWatchLabel(spec.label, upgraded),
              quality: spec.quality ?? upgraded.quality,
              seasonNumber: spec.seasonNumber,
              episodeNumber: spec.episodeNumber,
              episodeTitle: spec.episodeTitle,
              cacheKey: spec.cacheKey,
            )
          else
            spec,
      ]);
    } on Object {
      return specs;
    }
  }

  static String? _mergeWatchLabel(String? base, ValaWatchSource watch) {
    final parts = <String>[
      if (base != null && base.trim().isNotEmpty) base.trim(),
      if (watch.codec != null &&
          (base == null ||
              !base.toLowerCase().contains(watch.codec!.toLowerCase())))
        watch.codec!,
      if (watch.release != null &&
          watch.release!.contains('HDR') &&
          (base == null || !base.toUpperCase().contains('HDR')))
        'HDR',
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  Future<Map<(int, int), List<SourceSpec>>> _loadSeriesSeason({
    required String body,
    required Document document,
    required Uri origin,
    required String stableId,
    required int season,
  }) async {
    final ajaxConfig = parseV27Config(body);
    final nonce = ajaxConfig?.nonce;
    final ajaxPath = ajaxConfig?.ajaxPath ?? '/wp-admin/admin-ajax.php';
    if (nonce == null || nonce.isEmpty) return const {};

    final requests = parseSeriesPickers(document, season: season);
    if (requests.isEmpty) return const {};

    final ajaxUri = origin.resolve(ajaxPath);
    final merged = <(int, int), List<SourceSpec>>{};
    final seen = <((int, int), String)>{};

    // Bounded concurrency (3 workers) so a season stays fast without bursting.
    const maxConcurrency = 3;
    for (var i = 0; i < requests.length; i += maxConcurrency) {
      final batch = requests.skip(i).take(maxConcurrency).toList();
      final results = await Future.wait(
        batch.map((req) async {
          try {
            final response = await account.postAuthenticatedForm(ajaxUri, {
              'action': 'v27_episodes',
              'nonce': nonce,
              'post_id': req.postId,
              'season': req.season.toString(),
              'box': req.box,
              'quality': req.qualityIndex,
              'group': '0',
              'route': req.route,
              'version': req.version,
            });
            if (response.statusCode != 200 ||
                response.contentType != 'application/json') {
              return <(int, int), List<SourceSpec>>{};
            }
            final decoded = jsonDecode(
              utf8.decode(response.body, allowMalformed: true),
            );
            final data = decoded is Map ? decoded['data'] : null;
            final gridHtml =
                decoded is Map && decoded['success'] == true && data is Map
                ? data['html']
                : null;
            if (gridHtml is! String || gridHtml.isEmpty) {
              return <(int, int), List<SourceSpec>>{};
            }
            return parseEpisodeGrid(
              gridHtml,
              origin: origin,
              stableId: stableId,
              season: req.season,
              editionKey: req.box,
              summaryLabel: req.summaryLabel,
            );
          } on ContentSourceFailure catch (failure) {
            if (failure.code == 'provider.auth_required') rethrow;
            return <(int, int), List<SourceSpec>>{};
          } on Object {
            return <(int, int), List<SourceSpec>>{};
          }
        }),
      );
      for (final map in results) {
        for (final entry in map.entries) {
          final list = merged.putIfAbsent(entry.key, () => []);
          for (final spec in entry.value) {
            final dedupKey = (entry.key, '${spec.uri.host}${spec.uri.path}');
            if (!seen.add(dedupKey)) continue;
            list.add(
              spec.withCacheKey(
                '${spec.cacheKey}:${list.length}',
              ),
            );
          }
        }
      }
    }
    return {
      for (final entry in merged.entries)
        entry.key: List<SourceSpec>.unmodifiable(entry.value),
    };
  }

  static bool _canMatch(
    _ValaSearchHit candidate,
    MediaItem item,
    String? imdb,
    String? localId,
  ) {
    final hit = candidate.item;
    return hit.kind == item.kind &&
        (imdb == null || hit.imdbId == null || hit.imdbId == imdb) &&
        (localId == null || hit.id == localId);
  }

  static bool _verifyPageIdentity(
    Document document,
    Uri pageUri,
    String? expectedImdb,
  ) {
    if (expectedImdb == null) return true;
    final fromPath = _imdbFromPath(pageUri.path);
    if (fromPath != null && fromPath != expectedImdb) return false;

    final pageIds = <String>{};
    for (final anchor in document.querySelectorAll('a[href]')) {
      final href = anchor.attributes['href'];
      if (href == null || !href.contains('imdb.com/title/')) continue;
      final uri = Uri.tryParse(href);
      if (uri == null || uri.pathSegments.length < 2) continue;
      final id = _normalizeImdb(uri.pathSegments[1]);
      if (id != null) pageIds.add(id);
    }
    if (pageIds.isNotEmpty) {
      return pageIds.contains(expectedImdb);
    }
    return fromPath == expectedImdb;
  }

  @override
  Future<void> dispose() async {}

  // ---------------------------------------------------------------------------
  // Pure parsers exposed for deterministic fixture tests
  // ---------------------------------------------------------------------------

  static List<MediaItem> parseSearchResults(String body, Uri origin) =>
      List<MediaItem>.unmodifiable(
        _parseSearchHits(body, origin).map((hit) => hit.item),
      );

  static List<_ValaSearchHit> _parseSearchHits(String body, Uri origin) {
    Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException catch (error) {
      throw ContentSourceFailure.invalidResponse(error);
    }
    if (decoded is! Map) throw const ContentSourceFailure.invalidResponse();
    final rawItems = decoded['items'];
    if (rawItems is! List) return const [];

    final hits = <_ValaSearchHit>[];
    final seen = <String>{};
    for (final row in rawItems) {
      if (row is! Map) continue;
      final rawUrl = row['u']?.toString().trim();
      final rawTitle = row['t']?.toString().trim() ?? '';
      if (rawUrl == null || rawUrl.isEmpty || rawTitle.isEmpty) continue;
      final parsedUrl = Uri.tryParse(rawUrl);
      if (parsedUrl == null) continue;
      final page = origin.resolveUri(parsedUrl);
      if (!ValaMovieAccount.isSiteOrigin(origin, page)) continue;

      final imdb = _normalizeImdb(row['r']?.toString());
      final rawKind = row['k']?.toString().trim();
      final isSeries = switch (rawKind) {
        'سریال' => true,
        'فیلم' => false,
        _ => page.pathSegments.contains('series'),
      };
      final kindSlug = isSeries ? 'series' : 'movie';
      final localKey = imdb ?? _slugFromPath(page.path);
      if (localKey == null || localKey.isEmpty) continue;
      final id = 'valamovie:$kindSlug:$localKey';
      if (!seen.add(id)) continue;

      final yearRaw = _normalizeDigits(row['y']?.toString() ?? '');
      final year = int.tryParse(
        RegExp(r'(19|20)\d{2}').firstMatch(yearRaw)?.group(0) ?? '',
      );
      final faTitle = row['f']?.toString().trim() ?? '';

      hits.add(
        _ValaSearchHit(
          MediaItem(
            id: id,
            title: rawTitle,
            kind: isSeries ? MediaKind.episode : MediaKind.movie,
            imdbId: imdb,
            year: year,
          ),
          page,
          faTitle,
        ),
      );
    }
    return hits;
  }

  /// Parses all movie `v83-*` edition panels (`dubbed`, `hardsub`, `softsub`,
  /// `original`, `dub_audio`) into [SourceSpec]s with exact byte sizes and
  /// separate edition labels.
  static List<SourceSpec> parseMovieDownloads(
    String body, {
    required Uri origin,
    required String id,
  }) => _parseMoviePage(html.parse(body), origin: origin, stableId: id);

  static List<SourceSpec> _parseMoviePage(
    Document document, {
    required Uri origin,
    required String stableId,
  }) {
    final specs = <SourceSpec>[];
    final seen = <String>{};

    for (final panel in document.querySelectorAll('section.v83-panel[id]')) {
      final panelId = panel.attributes['id'] ?? '';
      if (!panelId.startsWith('movie-files-')) continue;
      final editionKey = panelId.substring('movie-files-'.length);
      final editionTag = _editionTag(editionKey);
      if (editionTag == null) continue;
      final isAudioOnly = editionKey == 'dub_audio';

      final groups = panel.querySelectorAll('.v83-qualitygroup');
      if (groups.isNotEmpty) {
        for (final group in groups) {
          final groupRes = _normalizeDigits(group.attributes['data-res'] ?? '');
          final groupQuality = _qualityFromRes(groupRes);
          for (final row in group.querySelectorAll('.v83-row')) {
            final spec = _parseMovieRow(
              row,
              origin: origin,
              stableId: stableId,
              editionKey: editionKey,
              editionTag: editionTag,
              isAudioOnly: isAudioOnly,
              fallbackQuality: groupQuality,
              index: specs.length,
            );
            if (spec == null) continue;
            final dedup = '${spec.uri.host}${spec.uri.path}';
            if (seen.add(dedup)) specs.add(spec);
          }
        }
      } else {
        for (final row in panel.querySelectorAll('.v83-row')) {
          final spec = _parseMovieRow(
            row,
            origin: origin,
            stableId: stableId,
            editionKey: editionKey,
            editionTag: editionTag,
            isAudioOnly: isAudioOnly,
            fallbackQuality: null,
            index: specs.length,
          );
          if (spec == null) continue;
          final dedup = '${spec.uri.host}${spec.uri.path}';
          if (seen.add(dedup)) specs.add(spec);
        }
      }
    }
    return List<SourceSpec>.unmodifiable(specs);
  }

  static SourceSpec? _parseMovieRow(
    Element row, {
    required Uri origin,
    required String stableId,
    required String editionKey,
    required String editionTag,
    required bool isAudioOnly,
    required String? fallbackQuality,
    required int index,
  }) {
    final anchor = row.querySelector('a.v83-dl[href]');
    final href = anchor?.attributes['href']?.trim();
    if (href == null || href.isEmpty) return null;
    final parsed = Uri.tryParse(href);
    if (parsed == null) return null;
    final uri = origin.resolveUri(parsed);
    if (uri.scheme != 'https' || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
      return null;
    }
    final filename = uri.pathSegments.lastOrNull;
    if (filename == null || !_mediaFile.hasMatch(filename)) return null;

    final bytes = int.tryParse(
      _normalizeDigits(row.attributes['data-bytes'] ?? '').trim(),
    );
    final format = row.querySelector('.v83-format b')?.text.trim();
    final encoder =
        (row.querySelector('.v83-encoder bdi') ??
                row.querySelector('.v83-phoneenc bdi'))
            ?.text
            .trim();
    final quality = isAudioOnly
        ? null
        : fallbackQuality ?? _extractQuality('$filename ${row.text}');
    final codec = _extractCodec(filename);
    final hdr = _extractHdr(filename);

    final labelParts = <String>[
      if (isAudioOnly) 'Dub Audio',
      ?quality,
      if (format != null && format.isNotEmpty) format,
      ?hdr,
      ?codec,
      if (!isAudioOnly) editionTag,
      if (encoder != null && encoder.isNotEmpty) encoder,
    ];
    final label = labelParts.isEmpty ? editionTag : labelParts.join(' · ');

    return SourceSpec(
      kind: SourceKind.httpUrl,
      uri: uri,
      headers: const {},
      fileHint: filename,
      expectedBytes: bytes != null && bytes > 0 ? bytes : null,
      label: label,
      quality: quality,
      cacheKey:
          'direct:$stableId:0:0:$editionKey:${quality ?? 'audio'}:$index',
    );
  }

  /// Extracts `ajax` path and volatile `nonce` from `window.V27 = {...};`.
  static ValaV27Config? parseV27Config(String htmlBody) {
    final marker = htmlBody.indexOf('window.V27');
    if (marker == -1) return null;
    final eq = htmlBody.indexOf('=', marker);
    if (eq == -1) return null;
    final start = htmlBody.indexOf('{', eq);
    if (start == -1) return null;
    final jsonText = _extractBalancedJsonObject(htmlBody, start);
    if (jsonText == null) return null;
    try {
      final decoded = jsonDecode(jsonText);
      if (decoded is! Map) return null;
      final nonce = decoded['nonce']?.toString();
      final ajax = decoded['ajax']?.toString();
      if (nonce == null || nonce.isEmpty) return null;
      return ValaV27Config(
        nonce: nonce,
        ajaxPath: ajax != null && ajax.isNotEmpty
            ? ajax
            : '/wp-admin/admin-ajax.php',
      );
    } on FormatException {
      return null;
    }
  }

  /// Enumerates `v27_episodes` picker descriptors for one requested [season].
  static List<ValaSeriesPicker> parseSeriesPickers(
    Document document, {
    required int season,
  }) {
    final pickers = <ValaSeriesPicker>[];
    for (final panel in document.querySelectorAll('.dlt-body.dlt-quals')) {
      final seasonNum = int.tryParse(
        _normalizeDigits(panel.attributes['data-season'] ?? '').trim(),
      );
      if (seasonNum != season) continue;
      final postId =
          panel.attributes['data-v27-picker'] ??
          panel.attributes['data-v27-audio'];
      final version = panel.attributes['data-version'] ?? '';
      final box = panel.attributes['data-box'] ?? 'dub_audio';
      if (postId == null || postId.isEmpty || _editionTag(box) == null) {
        continue;
      }
      for (final qualityEl in panel.querySelectorAll('details.dlt-q')) {
        final route = qualityEl.attributes['data-route'];
        if (route == null || route.isEmpty) continue;
        final qualityIndex = qualityEl.attributes['data-quality'] ?? '0';
        final summaryText = (qualityEl.querySelector('summary')?.text ?? '')
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim();
        pickers.add(
          ValaSeriesPicker(
            postId: postId,
            season: seasonNum!,
            box: box,
            qualityIndex: qualityIndex,
            route: route,
            version: version,
            summaryLabel: summaryText,
          ),
        );
      }
    }
    return List<ValaSeriesPicker>.unmodifiable(pickers);
  }

  /// Parses the `.dlt-grid` HTML returned by `action=v27_episodes`.
  static Map<(int, int), List<SourceSpec>> parseEpisodeGrid(
    String gridHtml, {
    required Uri origin,
    required String stableId,
    required int season,
    required String editionKey,
    required String summaryLabel,
  }) {
    final editionTag = _editionTag(editionKey);
    if (editionTag == null) return const {};
    final isAudioOnly = editionKey == 'dub_audio';
    final document = html.parse(gridHtml);
    final result = <(int, int), List<SourceSpec>>{};

    for (final card in document.querySelectorAll('.dlt-ep')) {
      final anchor = card.querySelector('a.dlt-dl[href]');
      final href = anchor?.attributes['href']?.trim();
      if (href == null || href.isEmpty) continue;
      final parsed = Uri.tryParse(href);
      if (parsed == null) continue;
      final uri = origin.resolveUri(parsed);
      if (uri.scheme != 'https' || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
        continue;
      }
      final filename = uri.pathSegments.lastOrNull;
      if (filename == null || !_mediaFile.hasMatch(filename)) continue;

      final coords = _episodeCoords(card, anchor!, filename, season);
      if (coords == null) continue;

      final quality = isAudioOnly
          ? null
          : _extractQuality('$filename $summaryLabel');
      final codec = _extractCodec('$filename $summaryLabel');
      final source = _extractSource('$filename $summaryLabel');
      final bytes = _parsePersianSize(
        card.querySelector('.dlt-et small')?.text ?? '',
      );

      final labelParts = <String>[
        if (isAudioOnly) 'Dub Audio',
        ?quality,
        ?source,
        ?codec,
        if (!isAudioOnly) editionTag,
      ];
      final list = result.putIfAbsent(coords, () => []);
      list.add(
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: uri,
          headers: const {},
          fileHint: filename,
          expectedBytes: bytes,
          label: labelParts.isEmpty ? editionTag : labelParts.join(' · '),
          quality: quality,
          seasonNumber: coords.$1,
          episodeNumber: coords.$2,
          cacheKey:
              'direct:$stableId:s${coords.$1}e${coords.$2}:$editionKey:${quality ?? 'audio'}',
        ),
      );
    }
    return result;
  }

  /// Extracts signed stream objects from `/watch/<imdbId>/`'s embedded
  /// `"sources":[...]` JSON array without executing JavaScript.
  static List<ValaWatchSource> parseWatchSources(String watchHtml) {
    final keyIdx = watchHtml.indexOf('"sources":[');
    if (keyIdx == -1) return const [];
    final arrStart = watchHtml.indexOf('[', keyIdx);
    if (arrStart == -1) return const [];
    final jsonArray = _extractBalancedJsonArray(watchHtml, arrStart);
    if (jsonArray == null) return const [];
    try {
      final decoded = jsonDecode(jsonArray);
      if (decoded is! List) return const [];
      final out = <ValaWatchSource>[];
      for (final item in decoded) {
        if (item is! Map) continue;
        final rawUrl = item['url']?.toString();
        final uri = rawUrl == null ? null : Uri.tryParse(rawUrl);
        if (uri == null ||
            uri.scheme != 'https' ||
            uri.host.isEmpty ||
            uri.userInfo.isNotEmpty) {
          continue;
        }
        final height = item['height'] is int
            ? item['height'] as int
            : int.tryParse(item['height']?.toString() ?? '');
        out.add(
          ValaWatchSource(
            uri: uri,
            quality: height == null ? null : _qualityFromRes('$height'),
            codec: item['codec']?.toString(),
            release: item['release']?.toString(),
          ),
        );
      }
      return List<ValaWatchSource>.unmodifiable(out);
    } on FormatException {
      return const [];
    }
  }

  static (int, int)? _episodeCoords(
    Element card,
    Element anchor,
    String filename,
    int expectedSeason,
  ) {
    final fileMatch = _episodeTag.firstMatch(filename);
    final fileSeason = _parseInt(fileMatch?.group(1));
    final fileEpisode = _parseInt(fileMatch?.group(2));

    final reportEp = card.querySelector('[data-ep]')?.attributes['data-ep'];
    final dataEpMatch = reportEp == null
        ? null
        : _episodeTag.firstMatch(reportEp);
    final dataSeason = _parseInt(dataEpMatch?.group(1));
    final dataEpisode = _parseInt(dataEpMatch?.group(2));

    final epLinkNum = _parseInt(anchor.attributes['data-ep-link']);
    final labelText = _normalizeDigits(card.querySelector('.dlt-et b')?.text ?? '');
    final labelEp = _parseInt(_episodeLabel.firstMatch(labelText)?.group(1));

    final season = fileSeason ?? dataSeason ?? expectedSeason;
    final episode = fileEpisode ?? dataEpisode ?? epLinkNum ?? labelEp;
    if (episode == null || season != expectedSeason) return null;
    if (fileSeason != null && fileSeason != season) return null;
    if (dataSeason != null && dataSeason != season) return null;
    if (fileEpisode != null && dataEpisode != null && fileEpisode != dataEpisode) {
      return null;
    }
    return (season, episode);
  }

  static String? _editionTag(String key) => switch (key.toLowerCase()) {
    'dubbed' => 'Dubbed',
    'hardsub' => 'HardSub',
    'softsub' => 'SoftSub',
    'original' => 'Original',
    'dub_audio' => 'Audio',
    _ => null,
  };

  static String? _qualityFromRes(String res) => switch (res.trim()) {
    '4320' => '4320p',
    '2160' => '2160p',
    '1440' => '1440p',
    '1080' => '1080p',
    '720' => '720p',
    '576' => '576p',
    '480' => '480p',
    '360' => '360p',
    _ => null,
  };

  static String? _extractQuality(String text) => RegExp(
    r'(2160|1440|1080|720|576|480|360)p',
    caseSensitive: false,
  ).firstMatch(text)?.group(0)?.toLowerCase();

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

  static int? _parsePersianSize(String raw) {
    final normalized = _normalizeDigits(raw)
        .replaceAll('٫', '.')
        .replaceAll(',', '.')
        .trim();
    final match = RegExp(r'(\d+(?:\.\d+)?)').firstMatch(normalized);
    if (match == null) return null;
    final value = double.tryParse(match.group(1)!);
    if (value == null || value <= 0) return null;
    if (normalized.contains('گیگابایت') ||
        normalized.toLowerCase().contains('gb')) {
      return (value * 1024 * 1024 * 1024).round();
    }
    if (normalized.contains('مگابایت') ||
        normalized.toLowerCase().contains('mb')) {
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

  static String? _imdbFromPath(String path) =>
      _imdbInPath.firstMatch(path.toLowerCase())?.group(1);

  static String? _slugFromPath(String path) =>
      Uri(path: path).pathSegments.where((s) => s.isNotEmpty).lastOrNull;

  static int? _parseInt(String? value) =>
      value == null ? null : int.tryParse(value);

  static String? _extractBalancedJsonObject(String input, int start) =>
      _extractBalanced(input, start, '{', '}');

  static String? _extractBalancedJsonArray(String input, int start) =>
      _extractBalanced(input, start, '[', ']');

  static String? _extractBalanced(
    String input,
    int start,
    String open,
    String close,
  ) {
    if (start < 0 || start >= input.length || input[start] != open) return null;
    var depth = 0;
    var inString = false;
    var escaped = false;
    for (var i = start; i < input.length; i++) {
      final ch = input[i];
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (ch == r'\') {
          escaped = true;
        } else if (ch == '"') {
          inString = false;
        }
        continue;
      }
      if (ch == '"') {
        inString = true;
      } else if (ch == open) {
        depth++;
      } else if (ch == close) {
        depth--;
        if (depth == 0) return input.substring(start, i + 1);
      }
    }
    return null;
  }

  static final _providerId = RegExp(
    r'^valamovie:(movie|series):([A-Za-z0-9_-]+)$',
  );
  static final _imdbPattern = RegExp(r'^tt\d+$');
  static final _imdbInPath = RegExp(r'/(tt\d+)(?:/|$)');
  static final _episodeTag = RegExp(
    r's(\d{1,3})[ ._-]*e(\d{1,3})(?!\d)',
    caseSensitive: false,
  );
  static final _episodeLabel = RegExp(
    r'(?:episode|ep|قسمت)\s*0*(\d+)',
    caseSensitive: false,
  );
  static final _mediaFile = RegExp(
    r'\.(mkv|mp4|webm|m4v|mov|avi|ts|mka)$',
    caseSensitive: false,
  );
}

class ValaV27Config {
  const ValaV27Config({required this.nonce, required this.ajaxPath});
  final String nonce;
  final String ajaxPath;
}

class ValaSeriesPicker {
  const ValaSeriesPicker({
    required this.postId,
    required this.season,
    required this.box,
    required this.qualityIndex,
    required this.route,
    required this.version,
    required this.summaryLabel,
  });
  final String postId;
  final int season;
  final String box;
  final String qualityIndex;
  final String route;
  final String version;
  final String summaryLabel;
}

class ValaWatchSource {
  const ValaWatchSource({
    required this.uri,
    this.quality,
    this.codec,
    this.release,
  });
  final Uri uri;
  final String? quality;
  final String? codec;
  final String? release;
}

class _ValaSearchHit {
  const _ValaSearchHit(this.item, this.page, this.localizedTitle);
  final MediaItem item;
  final Uri page;
  final String localizedTitle;
}

class _ValaEpisodeInventory {
  _ValaEpisodeInventory({
    required this.show,
    required this.origin,
    required this.site,
    required this.session,
    required this.episodes,
  });

  final (String, String?, int?, int) show;
  final Uri origin;
  final Uri site;
  final int session;
  final Map<(int, int), List<SourceSpec>> episodes;
  final age = Stopwatch()..start();
}
