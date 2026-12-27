import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import 'content_source_failure.dart';
import 'provider_http.dart';
import 'session_file.dart';
import 'stream_values.dart';

class ThirtyNamaProvider implements SourceProvider {
  ThirtyNamaProvider({
    required this.http,
    required this.logger,
    File? sessionFile,
    Uri? searchUrl,
    Uri? actionUrl,
    this.domain,
  }) : sessionFile = sessionFile ?? defaultSessionFile('30nama'),
       searchUrl =
           searchUrl ??
           Uri.parse(
             'https://stg-ciera.webpanel.systems/videoContent/user-video-content/explore',
           ),
       _actionUrl =
           actionUrl ?? Uri.parse('https://interface.30nama.com/api/v1/action');

  final ProviderHttp http;
  final AppLogger logger;
  final File sessionFile;
  final Uri searchUrl;
  final Uri _actionUrl;

  /// The user's Providers domain for the action API (the search host is a
  /// separate service and stays), read on every request (phase 14).
  final Uri? Function()? domain;

  Uri get actionUrl =>
      rebase(_actionUrl, Uri.parse(_actionUrl.origin), domain?.call());

  /// Route checks for 30nama's search and action hosts (no user token sent).
  List<RouteCheck> routeChecks() => [
    ...hostChecks(
      searchUrl.replace(
        queryParameters: const {
          'search': 'matrix',
          'type': 'movies',
          'with_elastic': 'true',
          'page': '1',
          'limit': '1',
        },
      ),
      parses((b) => _map(jsonDecode(b))['success'] == true),
      headers: const {
        'Accept': 'application/json',
        'c-platform': 'website',
      },
    ),
    ...hostChecks(
      actionUrl.replace(path: '/', queryParameters: null, fragment: null),
      (r) => r.text.trim().isNotEmpty,
    ),
  ];
  @override
  String get id => 'thirtynama';
  @override
  String get displayName => '30nama';

  @override
  Future<MediaPage> browse(BrowseQuery query) async =>
      MediaPage(items: [], total: 0, hasMore: false);
  @override
  Future<MediaPage> search(String query, {int limit = 50}) async =>
      MediaPage(items: [], total: 0, hasMore: false);

  final StreamController<List<SourceSpec>> _partialStreams =
      StreamController<List<SourceSpec>>.broadcast();
  RequestCancelToken? _activeCancel;

  /// Incremental stream batches emitted as `stream` and `download` endpoints
  /// finish concurrently during [resolve].
  Stream<List<SourceSpec>> get partialStreams => _partialStreams.stream;

  /// Cancels any in-flight HTTP calls for the active resolve.
  void cancelActive() {
    _activeCancel?.cancel();
    _activeCancel = null;
  }

  @override
  Future<List<SourceSpec>> resolve(MediaItem item) => resolveIncremental(item);

  /// Resolves [item] with read-only idempotent POST failover, concurrent
  /// `stream` + `download` requests, optional incremental [onPartial] batch
  /// callbacks, and cooperative [cancel] support.
  Future<List<SourceSpec>> resolveIncremental(
    MediaItem item, {
    void Function(List<SourceSpec> partial)? onPartial,
    RequestCancelToken? cancel,
  }) async {
    final clock = Stopwatch()..start();
    if (item.imdbId == null) {
      throw const ContentSourceFailure.notFound('This title has no IMDb id.');
    }
    if (item.kind == MediaKind.episode &&
        (item.seasonNumber == null || item.episodeNumber == null)) {
      throw const ContentSourceFailure.notFound('Choose an episode first.');
    }
    final token = cancel ?? RequestCancelToken();
    _activeCancel = token;
    try {
      final tokenValue = await readSessionToken(sessionFile, 'access_token');
      final headers = {..._apiHeaders, 'c-token': tokenValue};
      // The site's own search (full_search) matches an IMDb id and returns
      // exactly that title. The explore endpoint below is a name index only:
      // it does not index the IMDb id of every entry (Coyote vs. Acme), so it
      // is the fallback, by same title and year (up to 3 pages).
      final providerId =
          await _findByImdb(item.imdbId!, headers, cancel: token) ??
          _str(
            (await _find(item, _nameQuery(item.title), 3, cancel: token))?['id'],
          );
      if (providerId.isEmpty) throw const ContentSourceFailure.notFound();
      final failures = <ContentSourceFailure>[];

      void emitPartial(List<SourceSpec> batch) {
        if (batch.isEmpty || token.isCancelled) return;
        final ordered = orderStreams(batch);
        onPartial?.call(ordered);
        if (_partialStreams.hasListener && !_partialStreams.isClosed) {
          _partialStreams.add(ordered);
        }
      }

      Future<Map<String, dynamic>> links(String action, String flag) async {
        try {
          final reply = _map(
            await http.postForm(
              actionUrl.resolve('${actionUrl.path}/$action/id/$providerId'),
              {flag: 'false'},
              headers: headers,
              idempotent: true,
              cancel: token,
            ),
          );
          if (reply['success'] != true) throw _rejection(reply);
          final result = _map(reply['result']);
          final partial = action == 'stream'
              ? _sources(item, result, const {})
              : _sources(item, const {}, result);
          emitPartial(partial);
          return result;
        } on RequestCancelledException {
          rethrow;
        } on ContentSourceFailure catch (error) {
          failures.add(_classify(error));
          return const {};
        }
      }

      // Fetch stream (HLS) and download (HTTP) links concurrently; each branch
      // captures its own ContentSourceFailure so one error still yields the
      // other branch's streams.
      final results = await Future.wait<Map<String, dynamic>>(
        [
          links('stream', 'freeStream'),
          links('download', 'freeDownload'),
        ],
        eagerError: false,
      );
      if (token.isCancelled) throw const RequestCancelledException();
      final stream = results[0];
      final download = results[1];
      final specs = orderStreams(_sources(item, stream, download));
      if (specs.isEmpty && failures.isNotEmpty) {
        throw failures.firstWhere(
          (failure) => failure.code != 'provider.unavailable',
          orElse: () => failures.first,
        );
      }
      logger.info(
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
    } on RequestCancelledException {
      logger.info(
        'Resolve $id ${item.id}: cancelled in ${clock.elapsedMilliseconds} ms',
      );
      throw const ContentSourceFailure.unavailable('cancelled');
    } on ContentSourceFailure catch (error) {
      final failure = _classify(error);
      logger.warn(
        'Resolve $id ${item.id}: ${failure.code} in ${clock.elapsedMilliseconds} ms',
      );
      if (identical(error, failure)) rethrow;
      throw failure;
    } finally {
      if (identical(_activeCancel, token)) _activeCancel = null;
    }
  }

  // A refused link is not proof of an expired session. Only an explicit
  // authentication rejection should send the viewer back to sign-in.
  static ContentSourceFailure _rejection(Map<String, dynamic> reply) =>
      switch (_str(reply['code']).toLowerCase()) {
        '401' ||
        'invalid_token' ||
        'invalid_session' ||
        'token_expired' => const ContentSourceFailure.authRequired(),
        '403' => const ContentSourceFailure.accessBlocked(
          '30nama denied access to this title.',
        ),
        'subscription_required' =>
          const ContentSourceFailure.subscriptionRequired(
            'This title requires a 30nama subscription.',
          ),
        _ => const ContentSourceFailure.unavailable(),
      };

  static ContentSourceFailure _classify(ContentSourceFailure error) =>
      error.code == 'provider.auth_required' && error.cause == 403
      ? const ContentSourceFailure.accessBlocked(
          '30nama denied access to this title.',
        )
      : error;

  /// 30nama's site search for an IMDb id (`tt...` as `query`); returns the id
  /// of the post whose `imdb_id` equals [imdbId], or null.
  Future<String?> _findByImdb(
    String imdbId,
    Map<String, String> headers, {
    RequestCancelToken? cancel,
  }) async {
    final result = _map(
      await http.postForm(
        actionUrl.resolve(
          '${actionUrl.path}/full_search/type/all/orderby/relevant/order/desc/page/1',
        ),
        {'query': imdbId},
        headers: headers,
        idempotent: true,
        cancel: cancel,
      ),
    );
    if (result['success'] != true) {
      throw _rejection(result);
    }
    for (final post in _list(_map(_map(result['result'])['title'])['posts'])) {
      final entry = _map(post);
      if (_str(entry['imdb_id']).toLowerCase() == imdbId.toLowerCase()) {
        return _str(entry['id']);
      }
    }
    return null;
  }

  /// Searches 30nama for [query]; returns the entry for [item], or null.
  Future<Map<String, dynamic>?> _find(
    MediaItem item,
    String query,
    int maxPages, {
    RequestCancelToken? cancel,
  }) async {
    for (var page = 1; page <= maxPages; page++) {
      final result = _map(
        await http.getJsonWithCancel(
          searchUrl.replace(
            queryParameters: {
              'search': query,
              'type': item.kind == MediaKind.movie ? 'movies' : 'series',
              'with_elastic': 'true',
              'page': '$page',
              'limit': '20',
            },
          ),
          headers: {'Accept': 'application/json', 'c-platform': 'website'},
          cancel: cancel,
        ),
      );
      if (result['success'] != true) {
        throw const ContentSourceFailure.unavailable();
      }
      final matches = _list(_map(result['data'])['items']).map(_map).toList();
      for (final entry in matches) {
        if (_isTitle(item, entry)) return entry;
      }
      if (matches.length < 20) break;
    }
    return null;
  }

  /// 30nama's fuzzy search ranks every "vs."/"v"/"versus" title above the one
  /// asked for ("Coyote vs. Acme" sits on page 6, "Coyote Acme" on page 1), so
  /// the name query keeps only the significant words.
  static String _nameQuery(String title) {
    final words = title
        .replaceAll(RegExp(r'[^\p{L}\p{N}\s]', unicode: true), ' ')
        .split(RegExp(r'\s+'))
        .where(
          (w) =>
              w.isNotEmpty &&
              !const {'vs', 'v', 'versus'}.contains(w.toLowerCase()),
        );
    return words.isEmpty ? title : words.join(' ');
  }

  static bool _isTitle(MediaItem item, Map<String, dynamic> entry) {
    final id = _str(_map(_map(entry['ratings'])['imdb'])['sub_path'])
        .split('/')
        .where((x) => x.isNotEmpty)
        .lastOrNull;
    if (id != null) return id.toLowerCase() == item.imdbId!.toLowerCase();
    // No IMDb id on the entry: "<title> <year>" must equal ours.
    final name = _str(_map(_map(entry['info'])['en'])['title']);
    final m = RegExp(r'^(.*?)\s+(\d{4})$').firstMatch(name);
    if (m == null) return false;
    String norm(String t) =>
        t.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
    return norm(m.group(1)!) == norm(item.title) &&
        (item.year == null || '${item.year}' == m.group(2));
  }

  List<SourceSpec> _sources(
    MediaItem item,
    Map<String, dynamic> stream,
    Map<String, dynamic> download,
  ) {
    final specs = <SourceSpec>[];
    if (item.kind == MediaKind.episode) {
      for (final entry in _list(_map(stream['list'])['${item.seasonNumber}'])) {
        final data = _map(entry);
        if (int.tryParse(_str(_map(data['data'])['number'])) ==
            item.episodeNumber) {
          specs.addAll(_hls(_map(data['file'])['source']));
        }
      }
      for (final raw in _list(download['download'])) {
        final entry = _map(raw);
        if (int.tryParse(_str(entry['season_int'] ?? entry['season'])) !=
            item.seasonNumber) {
          continue;
        }
        for (final rawLink in _list(entry['link'])) {
          final link = _map(rawLink);
          if (int.tryParse(_str(link['episode'])) == item.episodeNumber) {
            final spec = _file(link['dl'], entry);
            if (spec != null) specs.add(spec);
          }
        }
      }
    } else {
      specs.addAll(_hls(_map(stream['file'])['source']));
      for (final raw in _list(download['download'])) {
        final entry = _map(raw);
        final spec = _file(entry['dl'], entry);
        if (spec != null) specs.add(spec);
      }
    }
    return specs;
  }

  Iterable<SourceSpec> _hls(Object? raw) sync* {
    for (final entry in _list(raw)) {
      final data = _map(entry);
      final uri = Uri.tryParse(_str(data['auto']));
      if (uri?.scheme != 'https') continue;
      final label = _str(data['label']);
      yield SourceSpec(
        kind: SourceKind.hlsUrl,
        uri: uri!,
        headers: const {'User-Agent': 'Mozilla/5.0'},
        quality: parseQuality(label),
        label: 'HLS · ${label == 'خودکار' ? 'Auto' : label}',
      );
    }
  }

  SourceSpec? _file(Object? raw, Map<String, dynamic> data) {
    final uri = Uri.tryParse(_str(raw));
    if (uri?.scheme != 'https') return null;
    final quality = parseQuality(
      '${_str(data['resolution'])} ${_str(data['quality'])}',
    );
    final size = _str(data['size']);
    return SourceSpec(
      kind: SourceKind.httpUrl,
      uri: uri!,
      headers: const {'User-Agent': 'Mozilla/5.0'},
      quality: quality,
      expectedBytes: parseSizeBytes(size),
      fileHint: _str(data['filename'] ?? data['file_name']).isEmpty
          ? null
          : _str(data['filename'] ?? data['file_name']),
      label: [
        quality,
        _str(data['encoder']),
        _str(data['tags']),
        size,
      ].whereType<String>().where((part) => part.isNotEmpty).join(' · '),
    );
  }

  static const Map<String, String> _apiHeaders = {
    'c-api-key':
        'YygufGCvFgYR3g9sjD92Ct5ZSx7SJs4JXpuCeTS24nWAszaL4u3qCDZRULpejmzF',
    'c-useragent': 'Website',
    'c-app-version': '1.0.0',
    'c-platform': 'Website',
  };

  /// True when a saved session exists (it may still have expired).
  Future<bool> get signedIn async {
    try {
      await readSessionToken(sessionFile, 'access_token');
      return true;
    } on ContentSourceFailure {
      return false;
    }
  }

  /// Fast synchronous local check for whether a saved session token exists.
  bool get hasSessionSync => hasSessionTokenSync(sessionFile, 'access_token');

  int _loginGeneration = 0;
  String? _loginCode;
  Future<bool>? _activePoll;

  void cancelQrLogin([String? code]) {
    if (code != null && code != _loginCode) return;
    _loginGeneration++;
    _loginCode = null;
    _activePoll = null;
  }

  /// Starts a QR sign-in: [url] is what the QR encodes; a device already
  /// signed in to 30nama opens it to approve. Same API as 30nama.com/auth.
  Future<({String code, Uri url})> startQrLogin() async {
    cancelQrLogin();
    final generation = _loginGeneration;
    final result = _map(
      _map(
        await http.postForm(
          actionUrl.resolve('${actionUrl.path}/qrcode/'),
          const {},
          headers: _apiHeaders,
        ),
      )['result'],
    );
    final code = _str(result['code']);
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(code)) {
      throw const ContentSourceFailure.invalidResponse(
        '30nama returned no valid QR code',
      );
    }
    if (generation != _loginGeneration) throw const RequestCancelledException();
    _loginCode = code;
    final url = _str(result['url']);
    return (
      code: code,
      url: url.startsWith('https://30nama.com/auth/')
          ? Uri.parse(url)
          : Uri.parse('https://30nama.com/auth/${Uri.encodeComponent(code)}'),
    );
  }

  /// True once [code] was approved; the session is then saved.
  Future<bool> pollQrLogin(String code) {
    if (code != _loginCode) return Future.value(false);
    final generation = _loginGeneration;
    return _activePoll ??= _poll(code, generation).whenComplete(() {
      if (generation == _loginGeneration) _activePoll = null;
    });
  }

  Future<bool> _poll(String code, int generation) async {
    final response = _map(
      await http.postForm(
        actionUrl.resolve(
          '${actionUrl.path}/qrlogin/code/${Uri.encodeComponent(code)}',
        ),
        const {},
        headers: _apiHeaders,
        redactLastPathSegment: true,
      ),
    );
    if (generation != _loginGeneration) return false;
    final token = _str(_map(response['result'])['usertoken']);
    if (response['success'] != true || token.isEmpty) return false;
    // Stage the file, then check ownership immediately before publication.
    final pending = File('${sessionFile.path}.$generation.pending');
    try {
      await writeSession(pending, {
        'access_token': token,
        'provider': '30nama-app-qr',
      });
      if (generation != _loginGeneration) return false;
      pending.renameSync(sessionFile.path);
      cancelQrLogin(code);
    } finally {
      if (await pending.exists()) await pending.delete();
    }
    logger.info('30nama QR sign-in saved');
    return true;
  }

  Future<void> signOut() {
    cancelQrLogin();
    return deleteSession(sessionFile);
  }

  @override
  Future<void> dispose() async {
    cancelActive();
    cancelQrLogin();
    if (!_partialStreams.isClosed) await _partialStreams.close();
    http.close();
  }
}

Map<String, dynamic> _map(Object? value) =>
    value is Map ? value.map((key, item) => MapEntry('$key', item)) : {};
List<dynamic> _list(Object? value) => value is List ? value : [];
String _str(Object? value) => value?.toString().trim() ?? '';
