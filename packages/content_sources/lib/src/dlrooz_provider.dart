import 'dart:convert';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:html/dom.dart';
import 'package:html/parser.dart' as html;

import 'content_source_failure.dart';
import 'cross_match.dart';
import 'dlrooz_account.dart';
import 'provider_http.dart';

/// IMDb-verified stream & synced-subtitle resolver for DLRooz (Robert Altman)
/// (`danny.robert-altman.com` / `robert-altman.com`).
///
/// Emits **one [SourceSpec] per quality/edition file** with 3 selectable mirror
/// servers (`Germany Server`, `Netherlands Server`, `US Server`) stored in
/// [SourceSpec.serverVariants] and login-gated synced `.srt` tracks from
/// inline `var STREAM` stored in [SourceSpec.providerSubtitles]. All `/subscene/`
/// and `/dlsub/` mirror links are intentionally ignored.
class DlRoozProvider implements SourceProvider {
  DlRoozProvider({required this.account, this.logger});

  final DlRoozAccount account;
  final AppLogger? logger;

  _DlEpisodeInventory? _episodeInventory;
  final Map<String, DlRoozSearchHit> _recentSearch = {};

  @override
  String get id => DlRoozAccount.providerId;

  @override
  String get displayName => 'DLRooz';

  /// Public route check against the configured site host (no credentials sent).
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
    final uri = account.origin.replace(
      path: '/search/',
      queryParameters: {
        'ajax': DateTime.now().millisecondsSinceEpoch.toString(),
        's': trimmed,
      },
    );
    final response = await account.getAuthenticated(uri);
    if (response.statusCode != 200 || response.contentType != 'text/html') {
      throw const ContentSourceFailure.invalidResponse();
    }
    final hits = parseSearchHtml(
      utf8.decode(response.body, allowMalformed: true),
      account.origin,
    );
    _recentSearch
      ..clear()
      ..addEntries(hits.map((h) => MapEntry(h.item.id, h)));
    return MediaPage(
      items: hits.take(limit).map((h) => h.item).toList(),
      total: null,
      hasMore: false,
    );
  }

  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async {
    final clock = Stopwatch()..start();
    try {
      final specs = await _resolve(item);
      logger?.info(
        'Resolved $id ${item.id}: ${specs.length} qualities in ${clock.elapsedMilliseconds} ms',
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
        'The DLRooz title kind does not match.',
      );
    }

    final imdb = _normalizeImdb(item.imdbId);
    final providerMatch = _providerIdPattern.firstMatch(item.id);
    final localId = providerMatch == null
        ? null
        : 'dlrooz:${providerMatch[1]}:${providerMatch[2]}';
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

    Future<List<SourceSpec>?> inspectPage(DlRoozSearchHit hit) async {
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
          'The DLRooz session changed. Try again.',
        );
      }
      if (response.statusCode != 200 || response.contentType != 'text/html') {
        throw const ContentSourceFailure.invalidResponse();
      }
      final body = utf8.decode(response.body, allowMalformed: true);
      final parsed = parseDetailHtml(
        body,
        origin: reqOrigin,
        expectedImdbId: imdb,
        series: series,
        seasonNumber: item.seasonNumber,
        episodeNumber: item.episodeNumber,
      );
      if (parsed == null) return null;
      foundPage = true;

      if (series && showKey != null && parsed.allEpisodes.isNotEmpty) {
        _episodeInventory = _DlEpisodeInventory(
          show: (showKey, imdb, item.year),
          origin: reqOrigin,
          session: reqSession,
          episodes: parsed.allEpisodes,
        );
      }
      return parsed.specs.isEmpty ? null : parsed.specs;
    }

    // Fast path 1: recent search result matched by local provider ID.
    final recent = localId == null ? null : _recentSearch[localId];
    if (recent != null &&
        _canMatch(recent, item, localId) &&
        DlRoozAccount.isSiteOrigin(account.origin, recent.page)) {
      final specs = await inspectPage(recent);
      if (specs != null) return specs;
    }

    // Search by normalized title & year fallback.
    final title = item.title.trim();
    final normalizedTitle = normTitle(title);
    final queries = <String>{
      if (title.isNotEmpty) title,
      if (normalizedTitle.isNotEmpty && normalizedTitle != title.toLowerCase())
        normalizedTitle,
    };
    final scored = <DlRoozSearchHit>[];
    final seenPages = <Uri>{};
    for (final query in queries) {
      final page = await search(query, limit: 30);
      for (final found in page.items) {
        final hit = _recentSearch[found.id];
        if (hit == null ||
            !_canMatch(hit, item, localId) ||
            !seenPages.add(hit.page)) {
          continue;
        }
        final normHit = normTitle(hit.item.title);
        final exactTitle =
            normalizedTitle.isNotEmpty && normHit == normalizedTitle;
        final yearMatches =
            item.year == null ||
            hit.item.year == null ||
            item.year == hit.item.year;
        if (exactTitle && yearMatches) {
          scored.insert(0, hit);
        } else if (yearMatches || imdb != null) {
          scored.add(hit);
        }
      }
    }

    for (final hit in scored) {
      final specs = await inspectPage(hit);
      if (specs != null) return specs;
    }

    throw ContentSourceFailure.notFound(
      foundPage
          ? 'No matching DLRooz files were found.'
          : 'DLRooz has no matching title.',
    );
  }

  /// Parses `/search/` HTML cards strictly within the `فیلم و سریال` section,
  /// ignoring cast/crew results under `عوامل و هنرمندان`.
  static List<DlRoozSearchHit> parseSearchHtml(String body, Uri origin) {
    final document = html.parse(body);
    final hits = <DlRoozSearchHit>[];
    final seenIds = <String>{};

    // Restrict to the movies & series container when the heading is present.
    Element searchRoot = document.body ?? document.documentElement!;
    for (final h2 in document.querySelectorAll('h2')) {
      final text = h2.text.trim();
      if (text.contains('فیلم و سریال')) {
        final next = h2.parent?.nextElementSibling;
        if (next != null) {
          searchRoot = next;
          break;
        }
      }
    }

    // Prefer bold title anchors (exact card titles); fall back to any post anchor with text.
    final candidates = [
      ...searchRoot.querySelectorAll('b a[href^="/post/"]'),
      ...searchRoot.querySelectorAll('a[href^="/post/"]'),
    ];
    for (final anchor in candidates) {
      final href = anchor.attributes['href']?.trim();
      if (href == null || href.isEmpty) continue;
      final match = _postPathPattern.firstMatch(href);
      if (match == null) continue;
      final kindSlug = match[1]!; // 'film' or 'series'
      final postId = match[2]!;
      final id = 'dlrooz:$kindSlug:$postId';
      if (seenIds.contains(id)) continue;

      var rawTitle = anchor.text.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (rawTitle.isEmpty) continue;

      final page = origin.resolve(href).removeFragment();
      if (!DlRoozAccount.isSiteOrigin(origin, page)) continue;
      seenIds.add(id);

      int? year;
      final yearMatch = _trailingYearPattern.firstMatch(rawTitle);
      if (yearMatch != null) {
        year = int.tryParse(yearMatch[1]!);
        rawTitle = rawTitle.substring(0, yearMatch.start).trim();
      }
      if (rawTitle.isEmpty) continue;

      final kind = kindSlug == 'series' ? MediaKind.episode : MediaKind.movie;
      hits.add(
        DlRoozSearchHit(
          item: MediaItem(
            id: id,
            title: rawTitle,
            kind: kind,
            year: year,
          ),
          page: page,
        ),
      );
    }
    return hits;
  }

  /// Parses a movie or series detail page into [SourceSpec] entries with
  /// 3 [ServerVariant]s (Germany / Netherlands / US) and inline synced `.srt`
  /// [ProviderSubtitleSpec] tracks. Returns `null` when [expectedImdbId] is
  /// provided and does not match the page's IMDb link.
  static DlRoozDetailResult? parseDetailHtml(
    String body, {
    required Uri origin,
    String? expectedImdbId,
    required bool series,
    int? seasonNumber,
    int? episodeNumber,
  }) {
    final document = html.parse(body);
    final pageImdb = _extractPageImdb(body, document);
    if (expectedImdbId != null &&
        (pageImdb == null || pageImdb != expectedImdbId)) {
      return null;
    }

    final streamData = parseStreamJson(body);
    final subParentName = _extractSubParentName(body);

    if (!series) {
      final specs = _parseMovieBoxes(
        document,
        origin: origin,
        streamData: streamData,
        subParentName: subParentName,
      );
      return DlRoozDetailResult(specs: specs, imdbId: pageImdb);
    }

    final allEpisodes = _parseSeriesBoxes(
      document,
      origin: origin,
      streamData: streamData,
      subParentName: subParentName,
    );
    final targetSpecs =
        (seasonNumber != null && episodeNumber != null)
        ? (allEpisodes[(seasonNumber, episodeNumber)] ?? const <SourceSpec>[])
        : const <SourceSpec>[];
    return DlRoozDetailResult(
      specs: targetSpecs,
      imdbId: pageImdb,
      allEpisodes: allEpisodes,
    );
  }

  /// Safely extracts the inline `var STREAM = {...};` JSON object using
  /// brace-balancing (handles both movie `List` and series `Map` schemas).
  static Map<String, dynamic>? parseStreamJson(String body) {
    final marker = RegExp(r'var\s+STREAM\s*=\s*').firstMatch(body);
    if (marker == null) return null;
    final start = body.indexOf('{', marker.end);
    if (start < 0) return null;
    var depth = 0;
    var inString = false;
    var escaped = false;
    for (var i = start; i < body.length; i++) {
      final ch = body[i];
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
      } else if (ch == '{') {
        depth++;
      } else if (ch == '}') {
        depth--;
        if (depth == 0) {
          try {
            final decoded = jsonDecode(body.substring(start, i + 1));
            return decoded is Map<String, dynamic> ? decoded : null;
          } on Object {
            return null;
          }
        }
      }
    }
    return null;
  }

  static String? _extractSubParentName(String body) =>
      RegExp(r'SubParentName\s*=\s*"([^"]+)"').firstMatch(body)?.group(1);

  static String? _extractPageImdb(String body, Document document) {
    for (final a in document.querySelectorAll('a[href*="imdb.com/title/"]')) {
      final href = a.attributes['href'] ?? '';
      final m = _imdbPattern.firstMatch(href);
      if (m != null) return m[0]!.toLowerCase();
    }
    final fallback = RegExp(
      r'imdb\.com/title/(tt\d{7,8})',
      caseSensitive: false,
    ).firstMatch(body);
    return fallback?.group(1)?.toLowerCase();
  }

  static List<SourceSpec> _parseMovieBoxes(
    Document document, {
    required Uri origin,
    required Map<String, dynamic>? streamData,
    required String? subParentName,
  }) {
    final specs = <SourceSpec>[];
    for (final button in document.querySelectorAll('button.dlbox-color')) {
      final toggle = button.nextElementSibling;
      if (toggle == null || !toggle.classes.contains('boxtoggle')) continue;

      final linkEl = toggle
          .querySelectorAll('a[onclick*="listLcLNK"]')
          .firstOrNull;
      final baseDln = _extractDlnBase(linkEl?.attributes['onclick'] ?? '', origin);
      if (baseDln == null) continue;

      final meta = _extractDlnIds(baseDln, isSeries: false);
      if (meta == null) continue;

      final info = _parseBoxHeader(button, meta.fileName);
      final subtitles = _extractBoxSubtitles(
        toggle,
        origin: origin,
        streamData: streamData,
        subParentName: subParentName,
        isSeries: false,
        season: 0,
        episode: 0,
      );

      specs.add(
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: _serverUri(baseDln, ''),
          fileHint: meta.fileName,
          expectedBytes: info.bytes,
          quality: info.isAudioOnly ? null : info.quality,
          label: info.label,
          cacheKey: 'dlrooz:${meta.postId}:${meta.groupId}',
          serverVariants: _buildServerVariants(baseDln),
          providerSubtitles: subtitles,
        ),
      );
    }
    return specs;
  }

  static Map<(int, int), List<SourceSpec>> _parseSeriesBoxes(
    Document document, {
    required Uri origin,
    required Map<String, dynamic>? streamData,
    required String? subParentName,
  }) {
    final byEpisode = <(int, int), List<SourceSpec>>{};
    final seasonDivs = document.querySelectorAll('div.cseason[id^="cseason_"]');

    for (final seasonDiv in seasonDivs) {
      final idAttr = seasonDiv.id;
      final season = int.tryParse(idAttr.substring('cseason_'.length));
      if (season == null || season <= 0) continue;

      for (final button in seasonDiv.querySelectorAll('button.dlbox-color')) {
        final toggle = button.nextElementSibling;
        if (toggle == null || !toggle.classes.contains('boxtoggle')) continue;

        final links = toggle.querySelectorAll('a[onclick*="listLcLNK"]');
        if (links.isEmpty) continue;

        final subCall = _extractStreamSubtitlesCall(toggle);

        for (final link in links) {
          final baseDln = _extractDlnBase(
            link.attributes['onclick'] ?? '',
            origin,
          );
          if (baseDln == null) continue;
          final meta = _extractDlnIds(baseDln, isSeries: true);
          if (meta == null || meta.episode == null) continue;

          final ep = meta.episode!;
          final info = _parseBoxHeader(button, meta.fileName);
          final subtitles = subCall == null
              ? const <ProviderSubtitleSpec>[]
              : _subtitlesFromStream(
                  origin: origin,
                  streamData: streamData,
                  subParentName: subParentName,
                  streamCat: subCall.category,
                  season: season,
                  episode: ep,
                  isSeries: true,
                );

          final spec = SourceSpec(
            kind: SourceKind.httpUrl,
            uri: _serverUri(baseDln, ''),
            fileHint: meta.fileName,
            expectedBytes: info.bytes,
            quality: info.isAudioOnly ? null : info.quality,
            label: info.label,
            seasonNumber: season,
            episodeNumber: ep,
            cacheKey: 'dlrooz:${meta.postId}:${meta.groupId}:$ep',
            serverVariants: _buildServerVariants(baseDln),
            providerSubtitles: subtitles,
          );
          byEpisode.putIfAbsent((season, ep), () => <SourceSpec>[]).add(spec);
        }
      }
    }
    return byEpisode;
  }

  /// Extracts synced direct `.srt` subtitle specs for a single movie box.
  /// Subscene (`/subscene/`, `/dlsub/`) links are ignored by design.
  static List<ProviderSubtitleSpec> _extractBoxSubtitles(
    Element toggle, {
    required Uri origin,
    required Map<String, dynamic>? streamData,
    required String? subParentName,
    required bool isSeries,
    required int season,
    required int episode,
  }) {
    final call = _extractStreamSubtitlesCall(toggle);
    if (call == null) return const [];
    return _subtitlesFromStream(
      origin: origin,
      streamData: streamData,
      subParentName: subParentName,
      streamCat: call.category,
      season: call.season,
      episode: episode,
      isSeries: isSeries,
    );
  }

  static _StreamSubCall? _extractStreamSubtitlesCall(Element toggle) {
    for (final el in toggle.querySelectorAll('[onclick*="streamSubtitles"]')) {
      final onclick = el.attributes['onclick'] ?? '';
      final match = RegExp(
        r"""streamSubtitles\(\s*["']([^"']+)["']\s*,\s*(\d+)""",
      ).firstMatch(onclick);
      if (match != null) {
        final season = int.tryParse(match[2]!) ?? 0;
        return _StreamSubCall(category: match[1]!, season: season);
      }
    }
    return null;
  }

  static List<ProviderSubtitleSpec> _subtitlesFromStream({
    required Uri origin,
    required Map<String, dynamic>? streamData,
    required String? subParentName,
    required String streamCat,
    required int season,
    required int episode,
    required bool isSeries,
  }) {
    if (streamData == null ||
        subParentName == null ||
        subParentName.trim().isEmpty) {
      return const [];
    }
    final catNode = streamData[streamCat];
    if (catNode == null) return const [];

    Object? partNode;
    if (catNode is List) {
      // Movie schema: STREAM["main"][0][0]
      final seasonNode =
          (season >= 0 && season < catNode.length) ? catNode[season] : null;
      if (seasonNode is List &&
          episode >= 0 &&
          episode < seasonNode.length) {
        partNode = seasonNode[episode];
      } else if (seasonNode is Map) {
        partNode = seasonNode['$episode'];
      }
    } else if (catNode is Map) {
      // Series schema: STREAM["main"]["1"]["1"]
      final seasonNode = catNode['$season'];
      if (seasonNode is Map) {
        partNode = seasonNode['$episode'];
      } else if (seasonNode is List &&
          episode >= 0 &&
          episode < seasonNode.length) {
        partNode = seasonNode[episode];
      }
    }
    if (partNode is! Map) return const [];
    final subs = partNode['subtitles'];
    if (subs is! List || subs.isEmpty) return const [];

    final partSegment = (isSeries && episode > 0)
        ? '%20${season > 0 ? 'S${season.toString().padLeft(2, '0')}' : ''}E${episode.toString().padLeft(2, '0')}'
        : '';

    final results = <ProviderSubtitleSpec>[];
    final seenIds = <String>{};
    for (final raw in subs) {
      if (raw is! Map) continue;
      final subId = raw['id']?.toString().trim() ?? '';
      final langCode = raw['lang']?.toString().trim().toLowerCase() ?? '';
      if (subId.isEmpty || langCode.isEmpty || !seenIds.add(subId)) continue;

      final ai = raw['gpt']?.toString() == '1';
      final urlLang = _subtitleUrlLanguage(langCode);
      final displayLang = _subtitleDisplayLanguage(langCode);
      final encodedLang = Uri.encodeComponent(urlLang);
      final uri = origin.resolve(
        '/json/subtitle/$subId/$subParentName$partSegment%20$encodedLang.srt',
      );
      if (!DlRoozAccount.isSiteOrigin(origin, uri)) continue;

      results.add(
        ProviderSubtitleSpec(
          id: subId,
          language: langCode,
          label: ai ? '$displayLang (AI)' : displayLang,
          uri: uri,
          providerId: DlRoozAccount.providerId,
          aiGenerated: ai,
        ),
      );
    }
    return results;
  }

  /// Mirrors site JS: `en -> English`, `fa -> Persian`, preserving fallback
  /// capitalization for any additional language codes.
  static String _subtitleUrlLanguage(String code) => switch (code) {
    'fa' => 'Persian',
    'en' => 'English',
    'ar' => 'Arabic',
    'fr' => 'French',
    'de' => 'German',
    'es' => 'Spanish',
    'tr' => 'Turkish',
    'it' => 'Italian',
    'ru' => 'Russian',
    _ => code,
  };

  static String _subtitleDisplayLanguage(String code) => switch (code) {
    'fa' => 'Persian',
    'en' => 'English',
    'ar' => 'Arabic',
    'fr' => 'French',
    'de' => 'German',
    'es' => 'Spanish',
    'tr' => 'Turkish',
    'it' => 'Italian',
    'ru' => 'Russian',
    _ => code.toUpperCase(),
  };

  static List<ServerVariant> _buildServerVariants(Uri baseDln) => [
    ServerVariant(
      id: 'de',
      label: 'Germany Server',
      role: 'Primary',
      uri: _serverUri(baseDln, ''),
    ),
    ServerVariant(
      id: 'nl',
      label: 'Netherlands Server',
      role: 'Relay',
      uri: _serverUri(baseDln, 'nl'),
    ),
    ServerVariant(
      id: 'us',
      label: 'US Server',
      role: 'Relay',
      uri: _serverUri(baseDln, 'u'),
    ),
  ];

  static Uri _serverUri(Uri baseDln, String lcValue) =>
      baseDln.replace(query: 'lc=$lcValue');

  static Uri? _extractDlnBase(String onclick, Uri origin) {
    final match = RegExp(r"""lnk\s*=\s*['"]([^'"]+)['"]""").firstMatch(onclick);
    final raw = match?[1]?.trim();
    if (raw == null || raw.isEmpty) return null;
    final resolved = origin.resolve(raw).removeFragment();
    if (!DlRoozAccount.isSiteOrigin(origin, resolved)) return null;
    if (!resolved.path.startsWith('/dln/')) return null;
    // Strip any existing query before adding ?lc=...
    return resolved.replace(query: null);
  }

  static _DlnIds? _extractDlnIds(Uri uri, {required bool isSeries}) {
    final segs = uri.pathSegments;
    // Movie:  ['dln', '<token>', '<postId>', '<fileId>', '<fileName>']
    // Series: ['dln', '<token>', '<postId>', '<groupId>', '<ep>', '<fileName>']
    if (isSeries) {
      if (segs.length < 6 || segs[0] != 'dln') return null;
      final ep = int.tryParse(segs[4]);
      if (ep == null) return null;
      return _DlnIds(
        postId: segs[2],
        groupId: segs[3],
        episode: ep,
        fileName: Uri.decodeComponent(segs.sublist(5).join('/')),
      );
    }
    if (segs.length < 5 || segs[0] != 'dln') return null;
    return _DlnIds(
      postId: segs[2],
      groupId: segs[3],
      fileName: Uri.decodeComponent(segs.sublist(4).join('/')),
    );
  }

  static _BoxInfo _parseBoxHeader(Element button, String fileName) {
    final text = button.text.replaceAll(RegExp(r'\s+'), ' ').trim();
    final lowerName = fileName.toLowerCase();
    final isAudioOnly =
        text.contains('صوت دوبله') ||
        lowerName.endsWith('.mka') ||
        lowerName.endsWith('.mp3');

    String? quality;
    final qMatch = RegExp(r'\b(2160p|1080p|720p|480p|4K|UHD)\b', caseSensitive: false)
        .firstMatch(text);
    if (qMatch != null) {
      final rawQ = qMatch[1]!.toLowerCase();
      quality = (rawQ == '4k' || rawQ == 'uhd') ? '2160p' : rawQ;
    }

    int? bytes;
    final sizeMatch = RegExp(
      r'(\d+(?:\.\d+)?)\s*(GB|MB)',
      caseSensitive: false,
    ).firstMatch(text);
    if (sizeMatch != null) {
      final numVal = double.tryParse(sizeMatch[1]!);
      if (numVal != null && numVal > 0) {
        final mult = sizeMatch[2]!.toUpperCase() == 'GB'
            ? 1000 * 1000 * 1000
            : 1000 * 1000;
        bytes = (numVal * mult).round();
      }
    }

    String edition;
    if (isAudioOnly) {
      edition = 'Dub Audio';
    } else if (text.contains('دو زبانه')) {
      edition = 'Dubbed';
    } else {
      edition = 'Original';
    }

    final lines = <String>[edition];
    if (RegExp(r'\bHDR10\+\b', caseSensitive: false).hasMatch(text)) {
      lines.add('HDR10+');
    } else if (RegExp(r'\bHDR\b', caseSensitive: false).hasMatch(text)) {
      lines.add('HDR');
    }
    return _BoxInfo(
      quality: quality,
      bytes: bytes,
      isAudioOnly: isAudioOnly,
      label: lines.join('\n'),
    );
  }

  static bool _canMatch(DlRoozSearchHit hit, MediaItem target, String? localId) {
    final wantsSeries = target.kind == MediaKind.episode;
    final isSeries = hit.item.kind == MediaKind.episode;
    if (wantsSeries != isSeries) return false;
    if (localId != null && hit.item.id == localId) return true;
    return true;
  }

  static String? _normalizeImdb(String? raw) {
    if (raw == null) return null;
    final match = _imdbPattern.firstMatch(raw.trim());
    return match?[0]?.toLowerCase();
  }

  @override
  Future<void> dispose() async {
    _episodeInventory = null;
    _recentSearch.clear();
  }
}

class DlRoozSearchHit {
  const DlRoozSearchHit({required this.item, required this.page});

  final MediaItem item;
  final Uri page;
}

class DlRoozDetailResult {
  const DlRoozDetailResult({
    required this.specs,
    this.imdbId,
    this.allEpisodes = const {},
  });

  final List<SourceSpec> specs;
  final String? imdbId;
  final Map<(int, int), List<SourceSpec>> allEpisodes;
}

class _StreamSubCall {
  const _StreamSubCall({required this.category, required this.season});

  final String category;
  final int season;
}

class _DlnIds {
  const _DlnIds({
    required this.postId,
    required this.groupId,
    required this.fileName,
    this.episode,
  });

  final String postId;
  final String groupId;
  final String fileName;
  final int? episode;
}

class _BoxInfo {
  const _BoxInfo({
    required this.quality,
    required this.bytes,
    required this.isAudioOnly,
    required this.label,
  });

  final String? quality;
  final int? bytes;
  final bool isAudioOnly;
  final String label;
}

class _DlEpisodeInventory {
  _DlEpisodeInventory({
    required this.show,
    required this.origin,
    required this.session,
    required this.episodes,
  });

  final (String, String?, int?) show;
  final Uri origin;
  final int session;
  final Map<(int, int), List<SourceSpec>> episodes;
  final Stopwatch age = Stopwatch()..start();
}

final _providerIdPattern = RegExp(r'^dlrooz:(film|series):(\d+)$');
final _postPathPattern = RegExp(r'^/post/(film|series)/(\d+)/');
final _trailingYearPattern = RegExp(r'\((\d{4})\)\s*$');
final _imdbPattern = RegExp(r'tt\d{7,8}', caseSensitive: false);
