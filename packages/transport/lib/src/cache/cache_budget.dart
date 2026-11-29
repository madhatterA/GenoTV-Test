import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import '../torrent/lt_ffi_session.dart' show clearResumePieces;
import '../torrent/piece_mapper.dart';
import 'fs_native.dart';
import 'resume_pack.dart';

const int _gib = 1024 * 1024 * 1024;

/// A cached item not played for this long is deleted.
const Duration cacheRetention = Duration(days: 7);

/// An open stream the budget accounts for.
abstract interface class CacheClient {
  /// Disk bytes this stream's data currently occupies.
  FutureOr<int> get usedBytes;

  /// Eviction runs in steps of this size; the ahead window keeps that margin.
  int get batchBytes;

  /// The budget's limit changed: look at the window again.
  void reevaluate();
}

/// Sidecar file holding a torrent's resume data (incl. its metadata); the
/// source key has path characters, so the name is its FNV-1a 64-bit hash.
String resumeFileName(String key) {
  var h = 0xcbf29ce484222325;
  for (final unit in key.codeUnits) {
    h = ((h ^ unit) * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
  }
  return '${h.toUnsigned(64).toRadixString(16).padLeft(16, '0')}.resume';
}

/// Sidecar next to the resume file: where playback stopped (see [PackInfo]).
String packFileName(String key) =>
    resumeFileName(key).replaceFirst(RegExp(r'\.resume$'), '.pack');

/// One thing in the cache directory that belongs to a closed stream.
class CacheEntry {
  CacheEntry(this.entity, this.records, this.lastUsed, this.bytes, [this.pack]);
  final FileSystemEntity entity;
  final List<DownloadRecord> records;
  final DateTime lastUsed;
  final int bytes;

  /// Where playback stopped; null for an entry nothing has recorded.
  final PackInfo? pack;
}

/// The size limit of the media cache directory and what is on it. The
/// directory may be shared with other files: only entries this transport
/// created are ever deleted (`*.partial`, `*.partial.aria2`, idle
/// `aria2-window-*`, and torrent paths named by a [DownloadRecord]).
class CacheBudget {
  CacheBudget({
    required this.dir,
    required this.fs,
    required this._logger,
    required this.state,
    required this.openNames,
    required this.openKeys,
    this.clearPieces = clearResumePieces,
  });

  /// Edits torrent resume bytes (native; replaced in tests).
  final Uint8List Function(Uint8List resume, List<int> pieces) clearPieces;

  final Directory dir;
  final FsNative fs;
  final TransportStateRepository? state;

  /// Top-level names under [dir] that belong to open streams.
  final Set<String> Function() openNames;
  final Set<String> Function() openKeys;
  final AppLogger _logger;
  final List<CacheClient> _clients = <CacheClient>[];
  int limit = 2 * _gib;
  int _roomAtUsed = 0;

  /// Granularity of eviction for a stream, within [maxBytes].
  int batchFor(int maxBytes) => (limit ~/ 32).clamp(1024 * 1024, maxBytes);

  /// Data behind the play head that is kept for a quick seek back.
  int get backWindow => limit ~/ 4;

  void register(CacheClient client) => _clients.add(client);
  void unregister(CacheClient client) => _clients.remove(client);

  Future<int> get openUsed async {
    var total = 0;
    for (final client in _clients.toList()) {
      total += await client.usedBytes;
    }
    return total;
  }

  /// Bytes [client] may download ahead of the play head. A file of [total]
  /// bytes that fits the limit (with the other open streams) is downloaded
  /// whole: the answer is then [total] and nothing is ever evicted.
  Future<int> aheadFor(CacheClient client, {int? total}) async {
    final others = await openUsed - await client.usedBytes;
    if (total != null && total + others <= limit) return total;
    return math.max(0, limit - backWindow - client.batchBytes - others);
  }

  String? _top(String path) {
    final root = dir.path;
    return path.startsWith('$root/')
        ? path.substring(root.length + 1).split('/').first
        : null;
  }

  // A file deleted by its owner while the directory is scanned counts as 0.
  Future<int> _allocated(String path) async {
    try {
      return fs.allocatedBytes(path);
    } on FsNativeException {
      if (await File(path).exists()) rethrow;
      return 0;
    }
  }

  Future<int> _bytes(FileSystemEntity entity) async {
    if (entity is File) return _allocated(entity.path);
    if (entity is! Directory) return 0;
    var total = 0;
    await for (final child in entity.list(
      recursive: true,
      followLinks: false,
    )) {
      if (child is File) total += await _allocated(child.path);
    }
    return total;
  }

  /// Bytes the cache holds now: open streams plus closed entries.
  Future<int> usedBytes() async =>
      (await closedEntries()).fold<int>(0, (sum, e) => sum + e.bytes) +
      await openUsed;

  /// Tells every open stream the limit changed.
  void reevaluateAll() {
    for (final client in _clients.toList()) {
      client.reevaluate();
    }
  }

  /// Everything owned by streams that are not open, oldest use first.
  Future<List<CacheEntry>> closedEntries() async {
    if (!await dir.exists()) return const <CacheEntry>[];
    final open = openNames();
    final keys = openKeys();
    final records = state == null
        ? const <DownloadRecord>[]
        : [
            for (final r in await state!.all())
              if (!keys.contains(r.sourceKey)) r,
          ];
    final byName = <String, List<DownloadRecord>>{};
    for (final r in records) {
      final top = r.filePath == null ? null : _top(r.filePath!);
      if (top != null) (byName[top] ??= <DownloadRecord>[]).add(r);
    }
    final entries = <CacheEntry>[];
    await for (final entity in dir.list(followLinks: false)) {
      final name = entity.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
      final ours =
          byName.containsKey(name) ||
          name.endsWith('.partial') ||
          name.endsWith('.partial.aria2') ||
          name.endsWith('.partial.evicted') ||
          name.startsWith('aria2-window-');
      if (!ours || open.contains(name) || open.contains('$name.aria2')) {
        continue;
      }
      // A seek window's folder exists a moment before its job lists it as
      // open: while any stream is open, leave every window alone (they are
      // short-lived; leftovers go once nothing is open).
      if (name.startsWith('aria2-window-') && keys.isNotEmpty) continue;
      // A control or marker file belongs to its `.partial` (removed, trimmed
      // and measured with it); alone it is an orphan.
      final partial = name.endsWith('.partial.aria2')
          ? name.substring(0, name.length - '.aria2'.length)
          : name.endsWith('.partial.evicted')
          ? name.substring(0, name.length - '.evicted'.length)
          : null;
      if (partial != null && await File('${dir.path}/$partial').exists()) {
        continue;
      }
      try {
        final mine = byName[name] ?? const <DownloadRecord>[];
        final lastUsed = mine.isEmpty
            ? (await entity.stat()).modified.toUtc()
            : mine
                  .map((r) => r.lastUsedAt)
                  .reduce((a, b) => a.isAfter(b) ? a : b);
        PackInfo? pack;
        for (final r in mine) {
          pack = await readPack(r.sourceKey);
          if (pack != null) break;
        }
        var bytes = await _bytes(entity);
        if (name.endsWith('.partial')) {
          // Its control and marker files go with it.
          for (final side in ['$name.aria2', '$name.evicted']) {
            final file = File('${dir.path}/$side');
            if (await file.exists()) bytes += await _allocated(file.path);
          }
        }
        entries.add(CacheEntry(entity, mine, lastUsed, bytes, pack));
      } on PathNotFoundException {
        // A window closed during the scan has already freed its cache bytes.
        continue;
      }
    }
    entries.sort((a, b) => a.lastUsed.compareTo(b.lastUsed));
    return entries;
  }

  /// Deletes [entry] and its persisted state; returns the bytes freed.
  Future<int> remove(CacheEntry entry) async {
    final path = entry.entity.path;
    await _deleteIfPresent(entry.entity);
    if (path.endsWith('.partial')) {
      // Its control and eviction-marker files go with it.
      await _deleteIfPresent(File('$path.aria2'));
      await _deleteIfPresent(File('$path.evicted'));
    }
    for (final record in entry.records) {
      await forgetRecord(record);
    }
    return entry.bytes;
  }

  Future<void> _deleteIfPresent(FileSystemEntity entity) async {
    if (await entity.exists()) await entity.delete(recursive: true);
  }

  /// Drops the persisted state of a stream whose files are gone.
  Future<void> forgetRecord(DownloadRecord record) async {
    await _deleteIfPresent(
      File('${dir.path}/${resumeFileName(record.sourceKey)}'),
    );
    await _deleteIfPresent(File('${dir.path}/${packFileName(record.sourceKey)}'));
    final repo = state;
    if (repo == null) return;
    // The repository has no torrent-resume delete; empty bytes mean "none".
    if (record.kind != SourceKind.httpUrl) {
      await repo.putTorrentResumeData(record.sourceKey, Uint8List(0));
    }
    await repo.delete(record.sourceKey);
  }

  /// Deletes what a closed stream stored under [sourceKey] (its entry through [remove], plus its record when
  /// no file was left). Returns the bytes freed.
  Future<int> removeKey(String sourceKey) async {
    var freed = 0;
    for (final entry in await closedEntries()) {
      if (entry.records.any((r) => r.sourceKey == sourceKey)) freed += await remove(entry);
    }
    final record = await state?.get(sourceKey);
    if (record != null) await forgetRecord(record);
    return freed;
  }

  /// Clear cache: removes every closed stream. Returns the bytes freed.
  Future<int> clear() async {
    var freed = 0;
    for (final entry in await closedEntries()) {
      freed += await remove(entry);
    }
    // Records whose files were already gone.
    final keys = openKeys();
    for (final record in await state?.all() ?? const <DownloadRecord>[]) {
      if (!keys.contains(record.sourceKey)) await forgetRecord(record);
    }
    return freed;
  }

  /// Deletes every closed entry last used more than [cacheRetention] ago.
  Future<void> expire({DateTime? now}) async {
    final cutoff = (now ?? DateTime.now().toUtc()).subtract(cacheRetention);
    for (final entry in await closedEntries()) {
      if (entry.lastUsed.isBefore(cutoff)) {
        _logger.info('Cache entry unused for 7 days, removing '
            '${entry.entity.path}');
        await remove(entry);
      }
    }
  }

  File _packFile(String key) => File('${dir.path}/${packFileName(key)}');

  /// The pack record of [key], or null.
  Future<PackInfo?> readPack(String key) async {
    final file = _packFile(key);
    if (!await file.exists()) return null;
    return PackInfo.tryParse(await file.readAsString());
  }

  /// Forgets where playback of [key] stopped.
  Future<void> deletePack(String key) => _deleteIfPresent(_packFile(key));

  /// Records where playback of a closing stream stopped.
  Future<void> writePack(PackInfo pack) async {
    await dir.create(recursive: true);
    final file = _packFile(pack.key);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(pack.toJson(), flush: true);
    await tmp.rename(file.path);
  }

  /// Keeps closed + open data under [limit]. Closed titles go in this order,
  /// each LRU, until the excess is gone: entries nothing recorded, finished
  /// titles (whole), unfinished titles trimmed to their resume pack, packed
  /// titles (whole). Runs only after the open data grew by a batch.
  Future<void> makeRoom({bool force = false}) async {
    final used = await openUsed;
    if (!force && (used - _roomAtUsed).abs() < batchFor(16 * 1024 * 1024)) {
      return;
    }
    _roomAtUsed = used;
    final entries = await closedEntries();
    var excess = entries.fold<int>(0, (sum, e) => sum + e.bytes) + used - limit;
    if (excess <= 0) return;
    final orphans = <CacheEntry>[];
    final finished = <CacheEntry>[];
    final unpacked = <CacheEntry>[];
    final packed = <CacheEntry>[];
    for (final entry in entries) {
      final pack = entry.pack;
      if (pack == null) {
        orphans.add(entry);
      } else if (pack.packed) {
        packed.add(entry);
      } else if (pack.finished) {
        finished.add(entry);
      } else {
        unpacked.add(entry);
      }
    }
    for (final entry in [...orphans, ...finished]) {
      if (excess <= 0) return;
      _logger.info('Cache over limit, removing ${entry.entity.path}');
      excess -= await remove(entry);
    }
    for (final entry in unpacked) {
      if (excess <= 0) return;
      final freed = await _trimToPack(entry);
      if (freed == null) {
        _logger.info('Cache over limit, removing ${entry.entity.path}');
        excess -= await remove(entry);
      } else {
        _logger.info('Cache over limit, trimmed ${entry.entity.path} to its '
            'resume pack ($freed bytes freed)');
        excess -= freed;
        packed.add(entry);
      }
    }
    packed.sort((a, b) => a.lastUsed.compareTo(b.lastUsed));
    for (final entry in packed) {
      if (excess <= 0) return;
      _logger.info('Cache over limit, removing ${entry.entity.path}');
      excess -= await remove(entry);
    }
  }

  /// Frees everything of a closed title except its resume pack (file head,
  /// file tail, the data right after where playback stopped). Returns the
  /// bytes freed, or null when the entry cannot be trimmed safely.
  Future<int?> _trimToPack(CacheEntry entry) async {
    final pack = entry.pack!;
    final record = entry.records.firstWhere(
      (r) => r.sourceKey == pack.key,
      orElse: () => entry.records.first,
    );
    final path = record.filePath;
    if (path == null) return null;
    final keep = packRanges(
      total: pack.total,
      stop: pack.stop,
      ahead: packAheadBytes(limit),
    );
    final before = entry.bytes;
    final trimmed = record.kind == SourceKind.httpUrl
        ? await _trimHttp(path, pack, keep)
        : await _trimTorrent(path, pack, record, keep);
    if (!trimmed) return null;
    await writePack(pack.asPacked());
    return before - await _bytes(entry.entity);
  }

  /// HTTP `.partial`: the coverage file (`.partial.aria2`, the same one the
  /// live window keeps) loses every range outside [keep], then the file
  /// blocks of those ranges are freed. Coverage is written first so a crash
  /// never leaves coverage over freed blocks.
  Future<bool> _trimHttp(String path, PackInfo pack, RangeSet keep) async {
    final control = File('$path.aria2');
    if (!await control.exists() ||
        await File('$path.evicted').exists() ||
        !await File(path).exists()) {
      return false;
    }
    final Map<String, dynamic> coverage;
    var have = RangeSet.empty();
    try {
      coverage = jsonDecode(await control.readAsString()) as Map<String, dynamic>;
      if (coverage['total'] != pack.total) return false;
      for (final pair in coverage['ranges'] as List) {
        have = have.add(ByteRange(pair[0] as int, pair[1] as int));
      }
    } on FormatException {
      return false;
    } on TypeError {
      return false;
    }
    final gone = outsideRanges(have, keep);
    if (gone.ranges.isEmpty) return true;
    await control.writeAsString(
      jsonEncode({
        'total': pack.total,
        'ranges': [
          for (final r in withinRanges(have, keep).ranges) [r.start, r.endInclusive],
        ],
      }),
      flush: true,
    );
    for (final range in gone.ranges) {
      fs.punchHole(path, range.start, range.length);
    }
    return true;
  }

  /// Closed torrent: the stored resume data stops claiming the pieces outside
  /// [keep] (pieces partly inside stay), then the media file's blocks of those
  /// pieces are freed. Resume data first, for the same crash reason.
  Future<bool> _trimTorrent(
    String path,
    PackInfo pack,
    DownloadRecord record,
    RangeSet keep,
  ) async {
    final pieceLength = pack.pieceLength;
    final fileOffset = pack.fileOffset;
    if (pieceLength == null || fileOffset == null || !await File(path).exists()) {
      return false;
    }
    Uint8List? resume = await state?.torrentResumeData(record.sourceKey);
    final sidecar = File('${dir.path}/${resumeFileName(record.sourceKey)}');
    if (resume == null || resume.isEmpty) {
      resume = await sidecar.exists() ? await sidecar.readAsBytes() : null;
    }
    if (resume == null || resume.isEmpty) return false;
    final mapper = PieceMapper(
      pieceLength: pieceLength,
      fileOffsetInTorrent: fileOffset,
      fileLength: pack.total,
    );
    final kept = <int>{
      for (final range in keep.ranges) ...mapper.piecesForFileRange(range),
    };
    final drop = <int>[
      for (var piece = mapper.firstPiece; piece <= mapper.lastPiece; piece++)
        if (!kept.contains(piece)) piece,
    ];
    if (drop.isEmpty) return true;
    final trimmed = clearPieces(resume, drop);
    await state?.putTorrentResumeData(record.sourceKey, trimmed);
    final tmp = File('${sidecar.path}.pack.tmp');
    await tmp.writeAsBytes(trimmed, flush: true);
    await tmp.rename(sidecar.path);
    var runStart = drop.first;
    var previous = drop.first;
    void punch(int from, int to) {
      final start = mapper.fileRangeForPiece(from).start;
      final end = mapper.fileRangeForPiece(to).endInclusive;
      fs.punchHole(path, start, end - start + 1);
    }

    for (final piece in drop.skip(1)) {
      if (piece != previous + 1) {
        punch(runStart, previous);
        runStart = piece;
      }
      previous = piece;
    }
    punch(runStart, previous);
    return true;
  }
}
