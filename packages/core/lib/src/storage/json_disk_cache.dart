import 'dart:convert';
import 'dart:io';

import '../logging/app_logger.dart';

/// Small answers saved on disk, one gzip file per key (planning/CLIENT_CACHE_PLAN.md
/// section 3). A file is named by a hash of the key and holds the key too, so a
/// hash collision reads as a miss. The save time is the file's modified time.
/// Over [maxBytes] the oldest files go first. The folder is listed once (first
/// write or prune); after that a running byte count is kept.
class JsonDiskCache {
  JsonDiskCache(this.dir, this._logger, {required this.maxBytes});

  final Directory dir;
  final AppLogger _logger;
  final int maxBytes;

  int? _bytes;
  int _tempCounter = 0;
  Future<void> _tail = Future<void>.value();

  static const _ext = '.json.gz';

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

  Future<({Object? json, DateTime savedAt})?> read(String key) async {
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
          _bytes = (_bytes ?? length) - length;
        }
      });
      return null;
    }
  }

  Future<void> write(String key, Object? json) => _serial(() async {
    try {
      await dir.create(recursive: true);
      final total = await _total();
      final file = _file(key);
      final data = gzip.encode(utf8.encode(jsonEncode({'k': key, 'j': json})));
      final temp = File('${file.path}.${_tempCounter++}.tmp');
      await temp.writeAsBytes(data, flush: true);
      final old = await file.exists() ? await file.length() : 0;
      await temp.rename(file.path);
      _bytes = total - old + data.length;
      if (_bytes! > maxBytes) await _prune();
    } on Object catch (error, stack) {
      _logger.warn('json cache: write failed', error: error, stack: stack);
    }
  });

  /// Bytes the saved answers take on disk.
  Future<int> bytes() => _serial(() async {
    _bytes = null;
    await _total();
  }).then((_) => _bytes!);

  /// Deletes every saved answer and returns the bytes freed.
  Future<int> clear() async {
    var freed = 0;
    await _serial(() async {
      if (await dir.exists()) {
        await for (final e in dir.list()) {
          if (e is! File) continue;
          freed += await e.length();
          await e.delete();
        }
      }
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
    for (final f in files) {
      if (total <= maxBytes) break;
      await f.$1.delete();
      total -= f.$2;
    }
    _bytes = total;
  }

  Future<int> _total() async {
    if (_bytes != null) return _bytes!;
    var total = 0;
    await for (final e in dir.list()) {
      if (e is File && e.path.endsWith(_ext)) total += await e.length();
    }
    return _bytes = total;
  }

  /// One disk change at a time keeps the byte count exact.
  Future<void> _serial(Future<void> Function() task) {
    final next = _tail.then((_) => task());
    _tail = next.catchError((Object _) {});
    return next;
  }
}
