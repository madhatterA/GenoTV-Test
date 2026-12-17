import 'dart:convert';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

/// Stream lists saved on disk per provider and title, so switching
/// providers or reopening a title does not load them again (owner
/// 2026-10-10). A list with any direct link (HTTP, HLS) is kept 24 hours,
/// because those addresses go stale; a torrent-only list 7 days, magnets do
/// not expire (owner 2026-11-14). The play-source Refresh button replaces a
/// list. The folder is held to [maxBytes], oldest first.
class SourceCache {
  SourceCache(this.dir, this._logger);

  static const Duration retention = Duration(days: 7);
  static const Duration directRetention = Duration(hours: 24);
  static const int maxBytes = 5 * 1024 * 1024;

  final Directory dir;
  final AppLogger _logger;

  File _file(String providerId, MediaItem item) {
    // Older lists contain Film2Media browser actions and MovieJavan health
    // marks from before the probe rejected HTML.
    final cacheId = switch (providerId) {
      'film2media' || 'moviejavan' => '$providerId-v2',
      _ => providerId,
    };
    return File(
      '${dir.path}${Platform.pathSeparator}'
      '${Uri.encodeComponent(cacheId)}__${Uri.encodeComponent(item.id)}.json',
    );
  }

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
        DateTime.now().difference(await file.lastModified()),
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

  Future<void> write(
    String providerId,
    MediaItem item,
    List<SourceSpec> specs,
  ) async {
    await dir.create(recursive: true);
    await _file(
      providerId,
      item,
    ).writeAsString(jsonEncode({'specs': [for (final spec in specs) _json(spec)]}));
  }

  Future<void> forget(String providerId, MediaItem item) async {
    final file = _file(providerId, item);
    if (await file.exists()) await file.delete();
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
    final now = DateTime.now();
    final kept = <(File, FileStat)>[];
    await for (final entity in dir.list()) {
      if (entity is! File) continue;
      final stat = await entity.stat();
      try {
        if (_expired(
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
    'headers': spec.headers,
    'fileHint': spec.fileHint,
    'expectedBytes': spec.expectedBytes,
    'label': spec.label,
    'quality': spec.quality,
    'seasonNumber': spec.seasonNumber,
    'episodeNumber': spec.episodeNumber,
    'episodeTitle': spec.episodeTitle,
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
  );
}

/// [inner] with its stream lists served from [cache] when saved.
class CachedSourceProvider implements SourceProvider {
  CachedSourceProvider(this.inner, this.cache);

  final SourceProvider inner;
  final SourceCache cache;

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
    final saved = await cache.read(id, item);
    if (saved != null && saved.isNotEmpty) return saved;
    final specs = await inner.resolve(item);
    if (specs.isNotEmpty) {
      await cache.write(id, item, specs);
    }
    return specs;
  }

  @override
  Future<void> dispose() => inner.dispose();
}
