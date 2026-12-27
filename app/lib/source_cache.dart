import 'dart:convert';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

/// Telemetry sample emitted by [CachedSourceProvider] for logging and
/// Settings → Providers diagnostics.
final class SourceResolveMetric {
  const SourceResolveMetric({
    required this.providerId,
    required this.mediaId,
    required this.durationMs,
    required this.streamCount,
    required this.outcome,
    required this.fromCache,
    this.negativeCacheHit = false,
  });

  final String providerId;
  final String mediaId;
  final int durationMs;
  final int streamCount;
  final String outcome;
  final bool fromCache;
  final bool negativeCacheHit;
}

/// Stream lists saved on disk per provider and title, so switching
/// providers or reopening a title does not load them again (owner
/// 2026-10-10). A list with any direct link (HTTP, HLS) is kept 24 hours,
/// because those addresses go stale; a torrent-only list 7 days, magnets do
/// not expire (owner 2026-11-14). Verified `provider.not_found` outcomes are
/// negative-cached for 5 minutes and cleared immediately on manual Refresh.
/// The folder is held to [maxBytes], oldest first.
class SourceCache {
  SourceCache(this.dir, this._logger, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  static const Duration retention = Duration(days: 7);
  static const Duration directRetention = Duration(hours: 24);
  static const Duration notFoundTtl = Duration(minutes: 5);
  static const int maxBytes = 5 * 1024 * 1024;

  static const Set<String> _transientHeaderKeys = <String>{
    'authorization',
    'cookie',
    'proxy-authorization',
    'c-token',
    'x-auth-token',
    'x-api-key',
  };

  final Directory dir;
  final AppLogger _logger;
  final DateTime Function() _now;

  AppLogger get logger => _logger;

  String _cacheId(String providerId) => switch (providerId) {
    'film2media' || 'moviejavan' => '$providerId-v2',
    _ => providerId,
  };

  File _file(String providerId, MediaItem item) {
    // Older lists contain Film2Media browser actions and MovieJavan health
    // marks from before the probe rejected HTML.
    final cacheId = _cacheId(providerId);
    return File(
      '${dir.path}${Platform.pathSeparator}'
      '${Uri.encodeComponent(cacheId)}__${Uri.encodeComponent(item.id)}.json',
    );
  }

  File _notFoundFile(String providerId, MediaItem item) {
    final cacheId = _cacheId(providerId);
    return File(
      '${dir.path}${Platform.pathSeparator}'
      '${Uri.encodeComponent(cacheId)}__${Uri.encodeComponent(item.id)}__notfound.json',
    );
  }

  static bool _isNotFoundFile(File file) =>
      file.path.endsWith('__notfound.json');

  static bool _torrent(SourceSpec spec) =>
      spec.kind == SourceKind.torrentMagnet ||
      spec.kind == SourceKind.torrentFile;

  /// Older than 24 h with any direct link, or older than 7 days. Empty lists
  /// are never treated as valid cached results (prevents 7-day empty poisoning).
  static bool _expired(Duration age, List<SourceSpec> specs) =>
      specs.isEmpty ||
      age > retention ||
      (age > directRetention && !specs.every(_torrent));

  /// A saved file is the plain list (older versions) or `{specs, health}`.
  List<SourceSpec> _decode(String raw) => [
    for (final entry in _specsOf(jsonDecode(raw)))
      _spec(entry as Map<String, dynamic>),
  ];

  static List<dynamic> _specsOf(Object? json) =>
      json is Map ? json['specs'] as List<dynamic> : json as List<dynamic>;

  /// The link-check marks saved with the list (`works` / `dead` per address).
  Future<Map<String, String>> readHealth(
    String providerId,
    MediaItem item,
  ) async {
    final file = _file(providerId, item);
    try {
      if (!await file.exists()) return const {};
      final json = jsonDecode(await file.readAsString());
      return json is Map && json['health'] is Map
          ? (json['health'] as Map).cast<String, String>()
          : const {};
    } on Object catch (error, stack) {
      _logger.warn('source cache: health ${file.path}', error: error, stack: stack);
      return const {};
    }
  }

  /// Adds the marks to the saved list without renewing its age.
  Future<void> writeHealth(
    String providerId,
    MediaItem item,
    Map<String, String> health,
  ) async {
    final file = _file(providerId, item);
    if (!await file.exists()) return;
    final saved = await file.lastModified();
    final specs = _specsOf(jsonDecode(await file.readAsString()));
    await file.writeAsString(jsonEncode({'specs': specs, 'health': health}));
    await file.setLastModified(saved);
  }

  Future<List<SourceSpec>?> read(String providerId, MediaItem item) async {
    final file = _file(providerId, item);
    if (!await file.exists()) return null;
    try {
      final specs = _decode(await file.readAsString());
      if (_expired(
        _now().difference(await file.lastModified()),
        specs,
      )) {
        await file.delete();
        return null;
      }
      return specs;
    } on Object catch (error, stack) {
      // An unreadable file is a cache miss: delete it and load afresh.
      _logger.warn(
        'source cache: bad ${file.path}',
        error: error,
        stack: stack,
      );
      await file.delete();
      return null;
    }
  }

  /// Reads a verified `not_found` negative-cache marker if present and younger
  /// than [notFoundTtl] (`5 min`). Returns the cached message or `null`.
  Future<String?> readNotFound(String providerId, MediaItem item) async {
    final file = _notFoundFile(providerId, item);
    if (!await file.exists()) return null;
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map || decoded['notFound'] != true) {
        await file.delete();
        return null;
      }
      final atRaw = decoded['at'];
      final savedAt = atRaw is String
          ? DateTime.tryParse(atRaw)
          : await file.lastModified();
      if (savedAt == null || _now().difference(savedAt) >= notFoundTtl) {
        await file.delete();
        return null;
      }
      return decoded['message'] as String? ?? 'No streams found.';
    } on Object {
      if (await file.exists()) await file.delete();
      return null;
    }
  }

  /// Records a verified `provider.not_found` marker valid for [notFoundTtl].
  /// Never call this for `HTTP 429`, timeouts, network, auth, or circuit errors.
  Future<void> writeNotFound(
    String providerId,
    MediaItem item, {
    String? message,
  }) async {
    await dir.create(recursive: true);
    await _notFoundFile(providerId, item).writeAsString(
      jsonEncode(<String, Object?>{
        'notFound': true,
        'at': _now().toUtc().toIso8601String(),
        'message': ?message,
      }),
    );
  }

  Future<void> write(
    String providerId,
    MediaItem item,
    List<SourceSpec> specs,
  ) async {
    await dir.create(recursive: true);
    final nf = _notFoundFile(providerId, item);
    if (await nf.exists()) await nf.delete();
    await _file(
      providerId,
      item,
    ).writeAsString(jsonEncode({'specs': [for (final spec in specs) _json(spec)]}));
  }

  Future<void> forget(String providerId, MediaItem item) async {
    final file = _file(providerId, item);
    if (await file.exists()) await file.delete();
    final nf = _notFoundFile(providerId, item);
    if (await nf.exists()) await nf.delete();
  }

  /// Deletes every expired list, then the oldest ones until the folder is
  /// within [maxBytes].
  /// Bytes the saved lists take on disk.
  Future<int> bytes() async {
    if (!await dir.exists()) return 0;
    var total = 0;
    await for (final e in dir.list()) {
      if (e is File) total += await e.length();
    }
    return total;
  }

  /// Deletes every saved list and returns the bytes freed.
  Future<int> clear() async {
    if (!await dir.exists()) return 0;
    var freed = 0;
    await for (final e in dir.list()) {
      if (e is! File) continue;
      freed += await e.length();
      await e.delete();
    }
    return freed;
  }

  Future<void> prune() async {
    if (!await dir.exists()) return;
    final now = _now();
    final kept = <(File, FileStat)>[];
    await for (final entity in dir.list()) {
      if (entity is! File) continue;
      final stat = await entity.stat();
      try {
        if (_isNotFoundFile(entity)) {
          final decoded = jsonDecode(await entity.readAsString());
          final atRaw = decoded is Map ? decoded['at'] : null;
          final savedAt = atRaw is String
              ? DateTime.tryParse(atRaw)
              : stat.modified;
          if (savedAt == null || now.difference(savedAt) >= notFoundTtl) {
            await entity.delete();
            continue;
          }
        } else if (_expired(
          now.difference(stat.modified),
          _decode(await entity.readAsString()),
        )) {
          await entity.delete();
          continue;
        }
      } on Object catch (error, stack) {
        _logger.warn(
          'source cache: bad ${entity.path}',
          error: error,
          stack: stack,
        );
        await entity.delete();
        continue;
      }
      kept.add((entity, stat));
    }
    kept.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
    var total = kept.fold<int>(0, (sum, f) => sum + f.$2.size);
    for (final (file, stat) in kept) {
      if (total <= maxBytes) break;
      await file.delete();
      total -= stat.size;
    }
  }

  static Map<String, Object?> _json(SourceSpec spec) => <String, Object?>{
    'kind': spec.kind.name,
    'uri': spec.uri.toString(),
    // Strip transient auth/session headers before persisting on disk.
    'headers': <String, String>{
      for (final entry in spec.headers.entries)
        if (!_transientHeaderKeys.contains(entry.key.toLowerCase()))
          entry.key: entry.value,
    },
    'fileHint': spec.fileHint,
    'expectedBytes': spec.expectedBytes,
    'label': spec.label,
    'quality': spec.quality,
    'seasonNumber': spec.seasonNumber,
    'episodeNumber': spec.episodeNumber,
    'episodeTitle': spec.episodeTitle,
    if (spec.serverVariants.isNotEmpty)
      'serverVariants': [
        for (final v in spec.serverVariants)
          <String, Object?>{
            'id': v.id,
            'label': v.label,
            'uri': v.uri.toString(),
            if (v.role != null) 'role': v.role,
          },
      ],
    if (spec.providerSubtitles.isNotEmpty)
      'providerSubtitles': [
        for (final s in spec.providerSubtitles)
          <String, Object?>{
            'id': s.id,
            'language': s.language,
            'label': s.label,
            'uri': s.uri.toString(),
            if (s.providerId != null) 'providerId': s.providerId,
            if (s.aiGenerated) 'aiGenerated': true,
          },
      ],
  };

  static SourceSpec _spec(Map<String, dynamic> json) => SourceSpec(
    kind: SourceKind.values.byName(json['kind'] as String),
    uri: Uri.parse(json['uri'] as String),
    headers: (json['headers'] as Map<String, dynamic>).cast<String, String>(),
    fileHint: json['fileHint'] as String?,
    expectedBytes: json['expectedBytes'] as int?,
    label: json['label'] as String?,
    quality: json['quality'] as String?,
    seasonNumber: json['seasonNumber'] as int?,
    episodeNumber: json['episodeNumber'] as int?,
    episodeTitle: json['episodeTitle'] as String?,
    serverVariants: [
      if (json['serverVariants'] is List)
        for (final raw in json['serverVariants'] as List)
          if (raw is Map &&
              raw['id'] is String &&
              raw['label'] is String &&
              raw['uri'] is String)
            ServerVariant(
              id: raw['id'] as String,
              label: raw['label'] as String,
              uri: Uri.parse(raw['uri'] as String),
              role: raw['role'] as String?,
            ),
    ],
    providerSubtitles: [
      if (json['providerSubtitles'] is List)
        for (final raw in json['providerSubtitles'] as List)
          if (raw is Map &&
              raw['id'] is String &&
              raw['language'] is String &&
              raw['label'] is String &&
              raw['uri'] is String)
            ProviderSubtitleSpec(
              id: raw['id'] as String,
              language: raw['language'] as String,
              label: raw['label'] as String,
              uri: Uri.parse(raw['uri'] as String),
              providerId: raw['providerId'] as String?,
              aiGenerated: raw['aiGenerated'] == true,
            ),
    ],
  );
}

/// [inner] with its stream lists served from [cache] when saved, plus a
/// 5-minute negative cache for verified `provider.not_found` outcomes and
/// structured `app.sources` telemetry logging.
class CachedSourceProvider implements SourceProvider {
  CachedSourceProvider(this.inner, this.cache, {this.onMetric});

  final SourceProvider inner;
  final SourceCache cache;
  final void Function(SourceResolveMetric metric)? onMetric;

  @override
  String get id => inner.id;
  @override
  String get displayName => inner.displayName;
  @override
  Future<MediaPage> browse(BrowseQuery query) => inner.browse(query);
  @override
  Future<MediaPage> search(String query, {int limit = 50}) =>
      inner.search(query, limit: limit);

  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async {
    final sourcesLog = cache.logger.scoped('sources');
    final saved = await cache.read(id, item);
    if (saved != null && saved.isNotEmpty) {
      sourcesLog.info(
        'cache_hit $id ${item.id}: ${saved.length} streams',
        data: <String, Object?>{
          'event': 'cache_hit',
          'provider': id,
          'mediaId': item.id,
          'streams': saved.length,
          'durationMs': 0,
          'outcome': 'ok',
        },
      );
      onMetric?.call(
        SourceResolveMetric(
          providerId: id,
          mediaId: item.id,
          durationMs: 0,
          streamCount: saved.length,
          outcome: 'ok',
          fromCache: true,
        ),
      );
      return saved;
    }
    final cachedNotFound = await cache.readNotFound(id, item);
    if (cachedNotFound != null) {
      sourcesLog.info(
        'negative_cache_hit $id ${item.id}: provider.not_found',
        data: <String, Object?>{
          'event': 'negative_cache_hit',
          'provider': id,
          'mediaId': item.id,
          'streams': 0,
          'durationMs': 0,
          'outcome': 'provider.not_found',
        },
      );
      onMetric?.call(
        SourceResolveMetric(
          providerId: id,
          mediaId: item.id,
          durationMs: 0,
          streamCount: 0,
          outcome: 'provider.not_found',
          fromCache: true,
          negativeCacheHit: true,
        ),
      );
      throw ProviderFailure(
        code: 'provider.not_found',
        message: cachedNotFound,
      );
    }
    final clock = Stopwatch()..start();
    try {
      final specs = await inner.resolve(item);
      final durationMs = clock.elapsedMilliseconds;
      if (specs.isNotEmpty) {
        await cache.write(id, item, specs);
      }
      sourcesLog.info(
        'resolve_done $id ${item.id}: ${specs.length} streams in $durationMs ms',
        data: <String, Object?>{
          'event': 'resolve_done',
          'provider': id,
          'mediaId': item.id,
          'streams': specs.length,
          'durationMs': durationMs,
          'outcome': specs.isEmpty ? 'empty' : 'ok',
        },
      );
      onMetric?.call(
        SourceResolveMetric(
          providerId: id,
          mediaId: item.id,
          durationMs: durationMs,
          streamCount: specs.length,
          outcome: specs.isEmpty ? 'empty' : 'ok',
          fromCache: false,
        ),
      );
      return specs;
    } on ProviderFailure catch (failure) {
      final durationMs = clock.elapsedMilliseconds;
      // Only verified provider.not_found enters the 5-minute negative cache;
      // HTTP 429 (provider.quota_reached), provider.network, timeouts, auth,
      // subscription, circuit-open, and cancellations are NEVER negative-cached.
      if (failure.code == 'provider.not_found') {
        await cache.writeNotFound(id, item, message: failure.message);
      }
      sourcesLog.info(
        'resolve_done $id ${item.id}: ${failure.code} in $durationMs ms',
        data: <String, Object?>{
          'event': 'resolve_done',
          'provider': id,
          'mediaId': item.id,
          'streams': 0,
          'durationMs': durationMs,
          'outcome': failure.code,
        },
      );
      onMetric?.call(
        SourceResolveMetric(
          providerId: id,
          mediaId: item.id,
          durationMs: durationMs,
          streamCount: 0,
          outcome: failure.code,
          fromCache: false,
        ),
      );
      rethrow;
    } on Object catch (error) {
      final durationMs = clock.elapsedMilliseconds;
      sourcesLog.info(
        'resolve_done $id ${item.id}: ${error.runtimeType} in $durationMs ms',
        data: <String, Object?>{
          'event': 'resolve_done',
          'provider': id,
          'mediaId': item.id,
          'streams': 0,
          'durationMs': durationMs,
          'outcome': error.runtimeType.toString(),
        },
      );
      onMetric?.call(
        SourceResolveMetric(
          providerId: id,
          mediaId: item.id,
          durationMs: durationMs,
          streamCount: 0,
          outcome: error.runtimeType.toString(),
          fromCache: false,
        ),
      );
      rethrow;
    }
  }

  @override
  Future<void> dispose() => inner.dispose();
}
