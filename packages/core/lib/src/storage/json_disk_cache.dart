import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import '../logging/app_logger.dart';

/// A cached JSON payload paired with the timestamp it was persisted on disk.
typedef CachedJson = ({Object? json, DateTime savedAt});

/// Small answers saved on disk, one gzip file per key (planning/CLIENT_CACHE_PLAN.md
/// section 3). A file is named by a hash of the key and holds the key too, so a
/// hash collision reads as a miss. The save time is the file's modified time.
/// Over [maxBytes] the oldest files go first. A compact `index.json` manifest
/// tracks present keys so startup [preloadKeys] hydrates requested keys in one
/// batched isolate pass without scattered per-key lookups.
class JsonDiskCache {
  JsonDiskCache(this.dir, this._logger, {required this.maxBytes});

  final Directory dir;
  final AppLogger _logger;
  final int maxBytes;

  int? _bytes;
  int _tempCounter = 0;
  Future<void> _tail = Future<void>.value();
  Map<String, _ManifestEntry>? _manifest;

  static const _ext = '.json.gz';
  static const _indexFileName = 'index.json';
  static const _manifestVersion = 1;

  /// FNV-1a, 64 bit (core has no hashing dependency).
  static String _hash(String key) {
    var h = 0xcbf29ce484222325;
    for (final unit in utf8.encode(key)) {
      h = (h ^ unit) * 0x100000001b3;
    }
    return h.toUnsigned(64).toRadixString(16).padLeft(16, '0');
  }

  File _file(String key) =>
      File('${dir.path}${Platform.pathSeparator}${_hash(key)}$_ext');

  File get _indexFile =>
      File('${dir.path}${Platform.pathSeparator}$_indexFileName');

  Future<CachedJson?> read(String key) async {
    final manifest = _manifest;
    if (manifest != null && !manifest.containsKey(key)) return null;
    final file = _file(key);
    final int length;
    final DateTime savedAt;
    try {
      final stat = await file.stat();
      if (stat.type == FileSystemEntityType.notFound) return null;
      length = stat.size;
      savedAt = stat.modified;
    } on Object catch (error, stack) {
      _logger.warn('json cache: stat ${file.path}', error: error, stack: stack);
      return null;
    }
    try {
      final map =
          jsonDecode(utf8.decode(gzip.decode(await file.readAsBytes())))
              as Map<String, dynamic>;
      if (map['k'] != key) return null;
      return (json: map['j'], savedAt: savedAt);
    } on Object catch (error, stack) {
      // An unreadable file is a cache miss: delete it and load afresh.
      _logger.warn('json cache: bad ${file.path}', error: error, stack: stack);
      await _serial(() async {
        if (await file.exists()) {
          await file.delete();
          _bytes = ((_bytes ?? length) - length).clamp(0, 1 << 62);
        }
        if (_manifest != null && _manifest!.remove(key) != null) {
          await _saveManifest();
        }
      });
      return null;
    }
  }

  /// Hydrates all requested [keys] present in the manifest index in a single
  /// batched [Isolate.run] pass. If `index.json` is missing or corrupted, it
  /// is automatically rebuilt from the `.json.gz` files on disk.
  Future<Map<String, CachedJson>> preloadKeys(Iterable<String> keys) async {
    final requested = keys.toSet();
    if (requested.isEmpty) return const <String, CachedJson>{};

    final targets = <({String key, String path})>[];
    await _serial(() async {
      final manifest = await _ensureManifest();
      for (final key in requested) {
        final entry = manifest[key];
        if (entry != null) {
          targets.add((
            key: key,
            path: '${dir.path}${Platform.pathSeparator}${entry.fileName}',
          ));
        }
      }
    });

    if (targets.isEmpty) return const <String, CachedJson>{};

    final batch = await _runBatchReadInIsolate(targets);

    if (batch.corrupt.isNotEmpty) {
      await _serial(() async {
        var changed = false;
        for (final bad in batch.corrupt) {
          _logger.warn('json cache: bad ${bad.path}', error: bad.error);
          final file = File(bad.path);
          if (await file.exists()) {
            final len = await file.length();
            await file.delete();
            if (_bytes != null) {
              _bytes = (_bytes! - len).clamp(0, 1 << 62);
            }
          }
          if (_manifest != null && _manifest!.remove(bad.key) != null) {
            changed = true;
          }
        }
        if (changed) await _saveManifest();
      });
    }

    return <String, CachedJson>{
      for (final entry in batch.hits.entries)
        entry.key: (
          json: entry.value.json,
          savedAt: DateTime.fromMillisecondsSinceEpoch(entry.value.modifiedMs),
        ),
    };
  }

  Future<void> write(String key, Object? json) => _serial(() async {
    try {
      await dir.create(recursive: true);
      final manifest = await _ensureManifest();
      final total = await _total();
      final fileName = '${_hash(key)}$_ext';
      final file = File('${dir.path}${Platform.pathSeparator}$fileName');
      final data = gzip.encode(utf8.encode(jsonEncode({'k': key, 'j': json})));
      final temp = File('${file.path}.${_tempCounter++}.tmp');
      await temp.writeAsBytes(data, flush: true);
      final old = await file.exists() ? await file.length() : 0;
      await temp.rename(file.path);
      final stat = await file.stat();
      manifest[key] = _ManifestEntry(
        fileName: fileName,
        size: data.length,
        modifiedMs: stat.modified.millisecondsSinceEpoch,
      );
      _bytes = total - old + data.length;
      if (_bytes! > maxBytes) {
        await _prune();
      } else {
        await _saveManifest();
      }
    } on Object catch (error, stack) {
      _logger.warn('json cache: write failed', error: error, stack: stack);
    }
  });

  /// Bytes the saved answers take on disk (excluding the manifest index).
  Future<int> bytes() => _serial(() async {
    _bytes = null;
    await _total();
  }).then((_) => _bytes!);

  /// Deletes every saved answer (and the manifest index) and returns the
  /// cached-answer bytes freed.
  Future<int> clear() async {
    var freed = 0;
    await _serial(() async {
      if (await dir.exists()) {
        await for (final e in dir.list()) {
          if (e is! File) continue;
          if (e.path.endsWith(_ext)) {
            freed += await e.length();
          }
          await e.delete();
        }
      }
      _manifest = <String, _ManifestEntry>{};
      _bytes = 0;
    });
    return freed;
  }

  /// Removes the oldest files until the folder is within [maxBytes].
  Future<void> prune() => _serial(_prune);

  Future<void> _prune() async {
    if (!await dir.exists()) return;
    final files = <(File, int, DateTime)>[];
    await for (final e in dir.list()) {
      if (e is File && e.path.endsWith(_ext)) {
        final stat = await e.stat();
        files.add((e, stat.size, stat.modified));
      }
    }
    var total = files.fold<int>(0, (sum, f) => sum + f.$2);
    files.sort((a, b) => a.$3.compareTo(b.$3));
    final removedNames = <String>{};
    for (final f in files) {
      if (total <= maxBytes) break;
      await f.$1.delete();
      removedNames.add(f.$1.uri.pathSegments.last);
      total -= f.$2;
    }
    _bytes = total;
    if (_manifest != null) {
      if (removedNames.isNotEmpty) {
        _manifest!.removeWhere(
          (_, entry) => removedNames.contains(entry.fileName),
        );
      }
      await _saveManifest();
    }
  }

  Future<int> _total() async {
    if (_bytes != null) return _bytes!;
    if (!await dir.exists()) return _bytes = 0;
    var total = 0;
    await for (final e in dir.list()) {
      if (e is File && e.path.endsWith(_ext)) total += await e.length();
    }
    return _bytes = total;
  }

  Future<Map<String, _ManifestEntry>> _ensureManifest() async {
    final existing = _manifest;
    if (existing != null) return existing;
    if (!await dir.exists()) {
      return _manifest = <String, _ManifestEntry>{};
    }

    final indexFile = _indexFile;
    if (await indexFile.exists()) {
      try {
        final decoded = jsonDecode(await indexFile.readAsString());
        if (decoded is Map &&
            decoded['v'] == _manifestVersion &&
            decoded['entries'] is Map) {
          final parsed = <String, _ManifestEntry>{};
          final rawEntries = decoded['entries'] as Map;
          for (final entry in rawEntries.entries) {
            final k = entry.key;
            final v = entry.value;
            if (k is! String || v is! Map) {
              throw const FormatException('Invalid manifest entry');
            }
            final fileName = v['f'];
            final size = v['s'];
            final modifiedMs = v['m'];
            if (fileName is! String ||
                !fileName.endsWith(_ext) ||
                size is! num ||
                modifiedMs is! num) {
              throw const FormatException('Invalid manifest entry fields');
            }
            parsed[k] = _ManifestEntry(
              fileName: fileName,
              size: size.toInt(),
              modifiedMs: modifiedMs.toInt(),
            );
          }
          return _manifest = parsed;
        }
        throw const FormatException('Unsupported manifest schema');
      } on Object catch (error, stack) {
        _logger.warn(
          'json cache: corrupt manifest ${indexFile.path}, rebuilding',
          error: error,
          stack: stack,
        );
      }
    }

    return _rebuildManifest();
  }

  Future<Map<String, _ManifestEntry>> _rebuildManifest() async {
    final filePaths = <String>[];
    await for (final entity in dir.list()) {
      if (entity is File && entity.path.endsWith(_ext)) {
        filePaths.add(entity.path);
      }
    }
    final rebuilt = <String, _ManifestEntry>{};
    var totalBytes = 0;
    if (filePaths.isNotEmpty) {
      final scanned = await _runScanFilesInIsolate(filePaths);
      for (final item in scanned.entries) {
        rebuilt[item.key] = _ManifestEntry(
          fileName: item.fileName,
          size: item.size,
          modifiedMs: item.modifiedMs,
        );
        totalBytes += item.size;
      }
      for (final badPath in scanned.corruptPaths) {
        _logger.warn('json cache: bad $badPath during manifest rebuild');
        final f = File(badPath);
        if (await f.exists()) await f.delete();
      }
    }
    _manifest = rebuilt;
    _bytes = totalBytes;
    if (rebuilt.isNotEmpty || await _indexFile.exists()) {
      await _saveManifest();
    }
    return rebuilt;
  }

  Future<void> _saveManifest() async {
    final manifest = _manifest;
    if (manifest == null || !await dir.exists()) return;
    final payload = jsonEncode(<String, Object?>{
      'v': _manifestVersion,
      'entries': <String, Object?>{
        for (final entry in manifest.entries)
          entry.key: <String, Object?>{
            'f': entry.value.fileName,
            's': entry.value.size,
            'm': entry.value.modifiedMs,
          },
      },
    });
    final indexFile = _indexFile;
    final temp = File('${indexFile.path}.${_tempCounter++}.tmp');
    await temp.writeAsString(payload, flush: true);
    await temp.rename(indexFile.path);
  }

  /// One disk change at a time keeps the byte count and manifest exact.
  Future<void> _serial(Future<void> Function() task) {
    final next = _tail.then((_) => task());
    _tail = next.catchError((Object _) {});
    return next;
  }
}

final class _ManifestEntry {
  const _ManifestEntry({
    required this.fileName,
    required this.size,
    required this.modifiedMs,
  });

  final String fileName;
  final int size;
  final int modifiedMs;
}

Future<
  ({
    Map<String, ({Object? json, int modifiedMs})> hits,
    List<({String key, String path, String error})> corrupt,
  })
>
_runBatchReadInIsolate(List<({String key, String path})> targets) =>
    Isolate.run(() => _readBatchInIsolate(targets));

Future<
  ({
    List<({String key, String fileName, int size, int modifiedMs})> entries,
    List<String> corruptPaths,
  })
>
_runScanFilesInIsolate(List<String> paths) =>
    Isolate.run(() => _scanFilesInIsolate(paths));

({
  Map<String, ({Object? json, int modifiedMs})> hits,
  List<({String key, String path, String error})> corrupt,
})
_readBatchInIsolate(List<({String key, String path})> targets) {
  final hits = <String, ({Object? json, int modifiedMs})>{};
  final corrupt = <({String key, String path, String error})>[];
  for (final target in targets) {
    final file = File(target.path);
    try {
      final stat = file.statSync();
      if (stat.type == FileSystemEntityType.notFound) continue;
      final raw = file.readAsBytesSync();
      final map =
          jsonDecode(utf8.decode(gzip.decode(raw))) as Map<String, dynamic>;
      if (map['k'] != target.key) continue;
      hits[target.key] = (
        json: map['j'],
        modifiedMs: stat.modified.millisecondsSinceEpoch,
      );
    } on Object catch (error) {
      corrupt.add((key: target.key, path: target.path, error: '$error'));
    }
  }
  return (hits: hits, corrupt: corrupt);
}

({
  List<({String key, String fileName, int size, int modifiedMs})> entries,
  List<String> corruptPaths,
})
_scanFilesInIsolate(List<String> paths) {
  final entries =
      <({String key, String fileName, int size, int modifiedMs})>[];
  final corruptPaths = <String>[];
  for (final path in paths) {
    final file = File(path);
    try {
      final stat = file.statSync();
      if (stat.type == FileSystemEntityType.notFound) continue;
      final raw = file.readAsBytesSync();
      final map =
          jsonDecode(utf8.decode(gzip.decode(raw))) as Map<String, dynamic>;
      final key = map['k'];
      if (key is! String) {
        corruptPaths.add(path);
        continue;
      }
      entries.add((
        key: key,
        fileName: file.uri.pathSegments.last,
        size: stat.size,
        modifiedMs: stat.modified.millisecondsSinceEpoch,
      ));
    } on Object {
      corruptPaths.add(path);
    }
  }
  return (entries: entries, corruptPaths: corruptPaths);
}
