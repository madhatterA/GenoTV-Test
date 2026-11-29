import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'harness/native_fixture.dart';

import 'package:contracts/contracts.dart';
import 'package:contracts/fakes/fake_repositories.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/cache_budget.dart';
import 'package:transport/src/cache/resume_pack.dart';
import 'package:transport/src/torrent/lt_ffi_session.dart';
import 'package:transport/transport.dart';

const _mib = 1024 * 1024;

Uint8List _bytes(int start, int count) {
  final out = Uint8List(count);
  for (var i = 0; i < count; i++) {
    final at = start + i;
    out[i] = (at * 31 + (at >> 8)) & 0xff;
  }
  return out;
}

/// A sparse file of [total] bytes with real data written at [chunks] (start -> length).
File _sparse(String path, int total, Map<int, int> chunks) {
  final file = File(path)..parent.createSync(recursive: true);
  final raf = file.openSync(mode: FileMode.write);
  raf.truncateSync(total);
  for (final entry in chunks.entries) {
    raf.setPositionSync(entry.key);
    for (var at = 0; at < entry.value; at += _mib) {
      raf.writeFromSync(_bytes(entry.key + at, _mib));
    }
  }
  raf.closeSync();
  return file;
}

void main() {
  group('pack ranges', () {
    test('head, tail and the data around the stop position', () {
      final keep = packRanges(total: 1000 * _mib, stop: 300 * _mib, ahead: 32 * _mib);
      expect(keep.ranges.map((r) => (r.start, r.endInclusive)), [
        (0, 8 * _mib - 1),
        (296 * _mib, 332 * _mib - 1),
        (992 * _mib, 1000 * _mib - 1),
      ]);
    });

    test('stop near the start folds into the head', () {
      final keep = packRanges(total: 1000 * _mib, stop: 2 * _mib, ahead: 32 * _mib);
      expect(keep.ranges.first.start, 0);
      expect(keep.ranges.first.endInclusive, 34 * _mib - 1);
      expect(keep.ranges.length, 2);
    });

    test('stop near the end folds into the tail', () {
      final keep = packRanges(total: 1000 * _mib, stop: 995 * _mib, ahead: 256 * _mib);
      expect(keep.ranges.last.endInclusive, 1000 * _mib - 1);
      expect(keep.ranges.last.start, 991 * _mib);
      expect(keep.ranges.length, 2);
    });

    test('a tiny file is kept whole', () {
      for (final total in [3 * _mib, 10 * _mib, 20 * _mib]) {
        final keep = packRanges(total: total, stop: total ~/ 2, ahead: 32 * _mib);
        expect(keep.ranges.length, 1);
        expect(keep.ranges.single.start, 0);
        expect(keep.ranges.single.endInclusive, total - 1);
      }
    });

    test('ahead: a twentieth of the budget, 32 to 256 MiB', () {
      expect(packAheadBytes(100 * _mib), 32 * _mib);
      expect(packAheadBytes(4096 * _mib), 204 * _mib + 819 * 1024 ~/ 1024 * 0 + (4096 * _mib ~/ 20 - 204 * _mib));
      expect(packAheadBytes(100 * 1024 * _mib), 256 * _mib);
    });

    test('finished from 90 percent', () {
      expect(PackInfo.closed(key: 'k', stop: 89, total: 100).finished, isFalse);
      expect(PackInfo.closed(key: 'k', stop: 90, total: 100).finished, isTrue);
    });

    test('the sidecar round trips', () {
      final pack = PackInfo.closed(key: 'k|x', stop: 5, total: 50, pieceLength: 4, fileOffset: 2);
      final back = PackInfo.tryParse(pack.toJson())!;
      expect((back.key, back.stop, back.total, back.finished, back.packed, back.pieceLength, back.fileOffset),
          ('k|x', 5, 50, false, false, 4, 2));
      expect(PackInfo.tryParse('{nope')?.key, isNull);
    });
  });

  group('closed titles under a tight limit', () {
    late Directory cache;
    late FakeTransportStateRepository state;
    late CacheBudget budget;
    late MemoryLogger logger;
    setUp(() {
      logger = MemoryLogger();
      cache = Directory.systemTemp.createTempSync('pack-cache-');
      addTearDown(() => cache.delete(recursive: true));
      state = FakeTransportStateRepository();
      budget = CacheBudget(
        dir: cache,
        fs: FsNative(),
        logger: logger,
        state: state,
        openNames: () => {},
        openKeys: () => {},
      );
    });

    /// A closed HTTP title with [data] written into a [total]-byte `.partial`
    /// and its coverage file; [pack] decides how it is classified.
    Future<String> httpTitle(String name, int ageMinutes, {PackInfo? Function(String key)? pack}) async {
      const total = 400 * _mib;
      final path = '${cache.path}/$name.partial';
      _sparse(path, total, {0: 16 * _mib});
      File('$path.aria2').writeAsStringSync(jsonEncode({'total': total, 'ranges': [[0, 16 * _mib - 1]]}));
      final key = 'httpUrl|$name';
      final spec = pack == null ? null : pack(key);
      if (spec != null) {
        await state.upsert(DownloadRecord(
          sourceKey: key,
          kind: SourceKind.httpUrl,
          filePath: path,
          totalBytes: total,
          lastUsedAt: DateTime.now().toUtc().subtract(Duration(minutes: ageMinutes)),
        ));
        await budget.writePack(spec);
      }
      return path;
    }

    Future<Map<String, String>> fourTitles() async {
      // Oldest first by use: packed, unfinished, finished, then the orphan (no record).
      final d = await httpTitle('d-packed', 40, pack: (k) => PackInfo.closed(key: k, stop: 300 * _mib, total: 400 * _mib).asPacked());
      final c = await httpTitle('c-unfinished', 30, pack: (k) => PackInfo.closed(key: k, stop: 300 * _mib, total: 400 * _mib));
      final b = await httpTitle('b-finished', 20, pack: (k) => PackInfo.closed(key: k, stop: 380 * _mib, total: 400 * _mib));
      final a = await httpTitle('a-orphan', 10);
      return {'a': a, 'b': b, 'c': c, 'd': d};
    }

    test('order: orphan, finished (whole), unfinished (trimmed to the pack), packed (whole)', () async {
      final p = await fourTitles();
      // 4 x 16 MiB on disk. Excess 8 MiB: only the orphan goes (newest use, but first in order).
      budget.limit = 56 * _mib;
      await budget.makeRoom(force: true);
      expect(File(p['a']!).existsSync(), isFalse);
      for (final k in ['b', 'c', 'd']) {
        expect(File(p[k]!).existsSync(), isTrue, reason: k);
      }
      // Excess 24 MiB more: the finished title is next, whole; the unfinished
      // one is trimmed to its pack (16 -> 8 MiB) and the older packed one stays.
      budget.limit = 26 * _mib;
      await budget.makeRoom(force: true);
      expect(File(p['b']!).existsSync(), isFalse);
      expect(File('${p['b']}.aria2').existsSync(), isFalse);
      expect(File(p['d']!).existsSync(), isTrue);
      expect(File(p['c']!).existsSync(), isTrue);
      expect(budget.fs.allocatedBytes(p['c']!), 8 * _mib);
      final coverage = jsonDecode(File('${p['c']}.aria2').readAsStringSync()) as Map<String, dynamic>;
      expect(coverage['ranges'], [[0, 8 * _mib - 1]]);
      expect((await budget.readPack('httpUrl|c-unfinished'))!.packed, isTrue);
      // Still over: both are packed now, least recently used first, whole.
      budget.limit = 14 * _mib;
      await budget.makeRoom(force: true);
      expect(File(p['d']!).existsSync(), isFalse);
      expect(File(p['c']!).existsSync(), isTrue);
      budget.limit = 4 * _mib;
      await budget.makeRoom(force: true);
      expect(File(p['c']!).existsSync(), isFalse);
      expect(File('${cache.path}/${packFileName('httpUrl|c-unfinished')}').existsSync(), isFalse);
    });

    test('an unfinished title is trimmed before any packed one is removed', () async {
      final p = await fourTitles();
      budget.limit = 52 * _mib;
      await budget.makeRoom(force: true);
      // Orphan (16) and finished (16) are not enough? 64 - 52 = 12 -> orphan only.
      expect(File(p['a']!).existsSync(), isFalse);
      expect(File(p['b']!).existsSync(), isTrue);
      budget.limit = 40 * _mib;
      await budget.makeRoom(force: true);
      expect(File(p['b']!).existsSync(), isFalse);
      expect(File(p['c']!).existsSync(), isTrue);
      expect(File(p['d']!).existsSync(), isTrue);
      expect(budget.fs.allocatedBytes(p['c']!), 16 * _mib, reason: 'under the limit: not trimmed');
    });

    test('a trimmed HTTP title reopens: the freed range is missing, the pack range is intact', () async {
      final p = await fourTitles();
      budget.limit = 20 * _mib;
      await budget.makeRoom(force: true);
      final c = File(p['c']!);
      expect(c.existsSync(), isTrue);
      final raf = c.openSync();
      addTearDown(raf.closeSync);
      raf.setPositionSync(0);
      expect(raf.readSync(8 * _mib), _bytes(0, 8 * _mib), reason: 'head intact');
      raf.setPositionSync(8 * _mib);
      expect(raf.readSync(1 * _mib).every((b) => b == 0), isTrue, reason: 'freed blocks read as zeros');
      final coverage = jsonDecode(File('${p['c']}.aria2').readAsStringSync()) as Map<String, dynamic>;
      // The coverage no longer claims what was freed: a reopen refetches it.
      expect(coverage['ranges'], [[0, 8 * _mib - 1]]);
    });

    test('sidecar lifecycle: not media, deleted with its entry on remove, clear and expire', () async {
      final p = await fourTitles();
      final sidecar = File('${cache.path}/${packFileName('httpUrl|b-finished')}');
      expect(sidecar.existsSync(), isTrue);
      final entries = await budget.closedEntries();
      expect(entries.map((e) => e.entity.path), isNot(contains(sidecar.path)));
      expect(entries.fold<int>(0, (s, e) => s + e.bytes), closeTo(64 * _mib, 1024), reason: 'the sidecar adds no media bytes');
      final b = entries.firstWhere((e) => e.entity.path == p['b']);
      await budget.remove(b);
      expect(sidecar.existsSync(), isFalse);
      final other = File('${cache.path}/${packFileName('httpUrl|c-unfinished')}');
      expect(other.existsSync(), isTrue);
      await budget.expire(now: DateTime.now().toUtc().add(const Duration(days: 8)));
      expect(other.existsSync(), isFalse);
      expect(File('${cache.path}/${packFileName('httpUrl|d-packed')}').existsSync(), isFalse);
      await httpTitle('e', 1, pack: (k) => PackInfo.closed(key: k, stop: 1, total: 400 * _mib));
      expect(File('${cache.path}/${packFileName('httpUrl|e')}').existsSync(), isTrue);
      await budget.clear();
      expect(File('${cache.path}/${packFileName('httpUrl|e')}').existsSync(), isFalse);
    });

    test('a tiny title is kept whole by the trim and goes whole only when still over', () async {
      final small = File('${cache.path}/s.partial')..writeAsBytesSync(Uint8List(4 * _mib));
      File('${small.path}.aria2').writeAsStringSync(jsonEncode({'total': 4 * _mib, 'ranges': [[0, 4 * _mib - 1]]}));
      await state.upsert(DownloadRecord(
        sourceKey: 'httpUrl|s',
        kind: SourceKind.httpUrl,
        filePath: small.path,
        totalBytes: 4 * _mib,
        lastUsedAt: DateTime.now().toUtc(),
      ));
      await budget.writePack(PackInfo.closed(key: 'httpUrl|s', stop: 1 * _mib, total: 4 * _mib));
      budget.limit = 2 * _mib;
      await budget.makeRoom(force: true);
      expect(small.existsSync(), isFalse, reason: 'nothing to trim, so it is removed as a packed title');
    });
  });

  group('torrent', () {
    test('a closed torrent stops claiming the pieces outside the pack, the file blocks go', () async {
      final cache = Directory.systemTemp.createTempSync('pack-torrent-');
      addTearDown(() => cache.delete(recursive: true));
      final state = FakeTransportStateRepository();
      const pieceLength = 1 * _mib;
      const fileOffset = 512 * 1024; // the file starts mid-piece
      const total = 400 * _mib;
      final media = _sparse('${cache.path}/show/e1.mkv', total, {0: 24 * _mib});
      const key = 'torrentMagnet|x';
      await state.upsert(DownloadRecord(
        sourceKey: key,
        kind: SourceKind.torrentMagnet,
        filePath: media.path,
        totalBytes: total,
        lastUsedAt: DateTime.now().toUtc(),
      ));
      final resume = Uint8List.fromList([1, 2, 3]);
      await state.putTorrentResumeData(key, resume);
      List<int>? cleared;
      final budget = CacheBudget(
        dir: cache,
        fs: FsNative(),
        logger: MemoryLogger(),
        state: state,
        openNames: () => {},
        openKeys: () => {},
        clearPieces: (bytes, pieces) {
          expect(bytes, resume);
          cleared = pieces;
          return Uint8List.fromList([9, 9]);
        },
      )..limit = 10 * _mib;
      await budget.writePack(PackInfo.closed(
        key: key,
        stop: 300 * _mib,
        total: total,
        pieceLength: pieceLength,
        fileOffset: fileOffset,
      ));
      await budget.makeRoom(force: true);
      // The file starts 0.5 MiB into piece 0, so its first 8 MiB are pieces 0..8:
      // piece 8 is only partly inside the head and stays.
      expect(cleared, isNotNull);
      expect(cleared!.first, 9);
      expect(cleared!.contains(0), isFalse);
      expect(cleared!.contains(8), isFalse, reason: 'a piece partly inside the pack stays');
      expect(await state.torrentResumeData(key), Uint8List.fromList([9, 9]));
      expect(File('${cache.path}/${resumeFileName(key)}').readAsBytesSync(), [9, 9]);
      expect(media.existsSync(), isTrue);
      // Pieces 9..23 held data and were cleared: the blocks are gone, 9 pieces stay.
      final allocated = budget.fs.allocatedBytes(media.path);
      expect(allocated, lessThanOrEqualTo(10 * _mib));
      expect(allocated, greaterThanOrEqualTo(8 * _mib));
      expect((await budget.readPack(key))!.packed, isTrue);
    });

    test('resume_clear_pieces: the cleared pieces lose their have bit, nothing else changes', () async {
      const total = 16 * _mib;
      final media = File('${Directory.systemTemp.path}/rcp-${DateTime.now().microsecondsSinceEpoch}/clip.bin')
        ..createSync(recursive: true);
      addTearDown(() => media.parent.delete(recursive: true));
      final raf = media.openSync(mode: FileMode.write);
      for (var at = 0; at < total; at += _mib) {
        raf.writeFromSync(_bytes(at, _mib));
      }
      raf.closeSync();
      final seeder = await startNativeFixture(['test/harness/torrent_seeder.py', media.path]);
      final magnet = Completer<String>();
      seeder.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
        if (line.startsWith('magnet=') && !magnet.isCompleted) magnet.complete(line.substring(7));
      });
      unawaited(seeder.stderr.drain<void>());
      final link = await magnet.future.timeout(const Duration(seconds: 30));
      final save = Directory.systemTemp.createTempSync('rcp-save-');
      addTearDown(() => save.delete(recursive: true));
      final session = LtFfiSession();
      addTearDown(session.dispose);
      final torrent = session.addMagnet(link, savePath: save.path);
      final deadline = DateTime.now().add(const Duration(seconds: 60));
      while (DateTime.now().isBefore(deadline) &&
          (!torrent.metadataReady || torrent.pieceBitfield().where((b) => b != 0).length < 16)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      final resume = torrent.saveResume();
      // The resume `pieces` entry is a bitfield, piece 0 in the top bit of byte 0.
      List<int> have(Uint8List data) {
        final dict = _bdecode(data) as Map<String, Object>;
        final bits = (dict['pieces'] as Uint8List?) ?? Uint8List(2);
        return [for (var i = 0; i < 16; i++) (bits[i ~/ 8] >> (7 - i % 8)) & 1];
      }

      expect(have(resume), List.filled(16, 1));
      final after = have(clearResumePieces(resume, [0, 1, 5, 15]));
      for (var i = 0; i < 16; i++) {
        expect(after[i], [0, 1, 5, 15].contains(i) ? 0 : 1, reason: 'piece $i');
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  });
}

Object _bdecode(Uint8List d, [List<int>? at]) {
  final pos = at ?? [0];
  final c = d[pos[0]];
  if (c == 0x69) {
    final end = d.indexOf(0x65, pos[0]);
    final v = int.parse(ascii.decode(d.sublist(pos[0] + 1, end)));
    pos[0] = end + 1;
    return v;
  }
  if (c == 0x6c || c == 0x64) {
    pos[0]++;
    final items = <Object>[];
    while (d[pos[0]] != 0x65) {
      items.add(_bdecode(d, pos));
    }
    pos[0]++;
    if (c == 0x6c) return items;
    return <String, Object>{
      for (var i = 0; i < items.length; i += 2) ascii.decode(items[i] as Uint8List): items[i + 1],
    };
  }
  final colon = d.indexOf(0x3a, pos[0]);
  final length = int.parse(ascii.decode(d.sublist(pos[0], colon)));
  pos[0] = colon + 1 + length;
  return Uint8List.sublistView(d, colon + 1, colon + 1 + length);
}
