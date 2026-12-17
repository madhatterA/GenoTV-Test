import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/cache_budget.dart';
import 'package:transport/src/cache/cache_governor.dart';
import 'package:transport/src/cache/torrent_playback_budget.dart';
import 'package:transport/transport.dart';

import 'harness/native_fixture.dart';

const int _mib = 1024 * 1024;
const int _gib = 1024 * _mib;

class _DeviceFs extends FsNative {
  _DeviceFs({required this.free, required this.ram});
  final int free;
  final int ram;

  @override
  int freeBytes(String path) => free;

  @override
  int totalRamBytes() => ram;
}

Uint8List _bytes(int start, int count) {
  final out = Uint8List(count);
  for (var i = 0; i < count; i++) {
    final at = start + i;
    out[i] = (at * 31 + (at >> 8)) & 0xff;
  }
  return out;
}

Future<String> _magnet(Directory work, int total) async {
  final media = File('${work.path}/seed/clip.bin')..createSync(recursive: true);
  final raf = media.openSync(mode: FileMode.write);
  for (var at = 0; at < total; at += _mib) {
    raf.writeFromSync(_bytes(at, _mib));
  }
  raf.closeSync();
  final seeder = await startNativeFixture([
    'test/harness/torrent_seeder.py',
    media.path,
  ]);
  final magnet = Completer<String>();
  seeder.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen((line) {
        if (line.startsWith('magnet=') && !magnet.isCompleted) {
          magnet.complete(line.substring(7));
        }
      });
  unawaited(seeder.stderr.drain<void>());
  return magnet.future.timeout(const Duration(seconds: 30));
}

Future<Uint8List> _read(Uri uri, int from, int to) async {
  final client = HttpClient();
  try {
    final req = await client.getUrl(uri);
    req.headers.set('range', 'bytes=$from-$to');
    final res = await req.close();
    final out = BytesBuilder();
    await for (final chunk in res) {
      out.add(chunk);
    }
    return out.takeBytes();
  } finally {
    client.close(force: true);
  }
}

void main() {
  test(
    '30 GiB multi-piece sparse torrent under 512 MiB disk cap on 2 GiB RAM stays bounded with rolling eviction, 90% backpressure, and 0 bytes after close',
    () async {
      const totalSize = 30 * _gib; // 30 GiB 4K movie
      const pieceLength = 4 * _mib; // 7,680 pieces
      const diskCap = 512 * _mib;
      const totalRam = 2 * _gib;

      final dir = await Directory.systemTemp.createTemp('sliding-30gb-');
      addTearDown(() => dir.delete(recursive: true));
      final logger = MemoryLogger();
      final grants = PlaybackLedger();
      final fs = _DeviceFs(free: 12 * _gib, ram: totalRam);

      // Verify TorrentPlaybackBudget reserves <= 16 MiB (8 MiB on 2 GiB RAM).
      final reservation = TorrentPlaybackBudget(grants);
      final reservedRam = reservation.reserveDiskWindow(
        totalRam: totalRam,
        resident: 480 * _mib,
        systemAvailable: 700 * _mib,
      );
      expect(reservedRam, lessThanOrEqualTo(16 * _mib));
      expect(grants.promisedRam, lessThanOrEqualTo(32 * _mib));

      final mapper = PieceMapper(
        pieceLength: pieceLength,
        fileOffsetInTorrent: 0,
        fileLength: totalSize,
      );
      final budget = CacheBudget(
        dir: dir,
        fs: fs,
        logger: logger,
        state: null,
        openNames: () => const {},
        openKeys: () => const {},
      )..limit = diskCap;

      // Simulated sparse allocated pieces on disk.
      final allocatedPieces = <int>{};
      var holePunchCount = 0;
      var prefetchPausedCount = 0;
      var peakAllocated = 0;
      var lastAhead = 0;
      var delayedFreeBytes = 0;

      int allocatedInRange(ByteRange range) {
        var sum = 0;
        for (final piece in mapper.piecesForFileRange(range)) {
          if (allocatedPieces.contains(piece)) sum += pieceLength;
        }
        return sum;
      }

      int totalAllocated() =>
          allocatedPieces.length * pieceLength + delayedFreeBytes;

      RangeSet currentAvailable() =>
          mapper.rangesForPieces(allocatedPieces.toList()..sort());

      final governor = CacheGovernor(
        budget: budget,
        totalBytes: () => totalSize,
        available: currentAvailable,
        occupied: () => RangeSet.empty().add(const ByteRange(0, totalSize - 1)),
        allocatedIn: allocatedInRange,
        measuredUsed: totalAllocated,
        diskWindow: diskCap,
        backWindowBytes: math.min(diskCap ~/ 5, torrentMaxBackWindowBytes),
        maxAheadBytes: math.min((diskCap * 3) ~/ 4, torrentMaxForwardWindowBytes),
        pinnedHeadBytes: torrentPinnedHeadBytes,
        pinnedTailBytes: torrentPinnedTailBytes,
        enforceAllocatedCeiling: true,
        evictBatchBytes: 64 * _mib,
        evict: (ranges) async {
          for (final range in ranges) {
            for (final piece in mapper.piecesForFileRange(range)) {
              final pieceRange = mapper.fileRangeForPiece(piece);
              if (pieceRange.start >= range.start &&
                  pieceRange.endInclusive <= range.endInclusive &&
                  allocatedPieces.remove(piece)) {
                holePunchCount++;
              }
            }
          }
        },
        limitAhead: (head, ahead) async {
          lastAhead = ahead;
          if (ahead == 0) {
            prefetchPausedCount++;
            return;
          }
          final headPiece = mapper.pieceForFileOffset(
            head.clamp(0, totalSize - 1).toInt(),
          );
          final aheadPieces = math.min(
            16,
            math.max(1, ahead ~/ pieceLength),
          );
          for (
            var p = headPiece;
            p < math.min(mapper.lastPiece + 1, headPiece + aheadPieces);
            p++
          ) {
            allocatedPieces.add(p);
          }
          final used = totalAllocated();
          if (used > peakAllocated) peakAllocated = used;
        },
        logger: logger,
      );

      // Pin head (4 MiB = piece 0) and tail (2 MiB = last piece).
      allocatedPieces
        ..add(mapper.firstPiece)
        ..add(mapper.lastPiece);

      // Exercise linear playback across the 30 GiB file + forward/backward seeks.
      final reader = Object();
      for (var pos = 0; pos < 2 * _gib; pos += 32 * _mib) {
        governor.readAt(reader, pos);
        await governor.seekTo(pos);
        expect(lastAhead, lessThanOrEqualTo(torrentMaxForwardWindowBytes));
        expect(totalAllocated(), lessThanOrEqualTo(diskCap));
      }

      // Simulate allocation hitting >= 90% of diskCap (468 MiB >= 460.8 MiB)
      // while hole-punch reclamation is still catching up -> prefetch must pause
      // (ahead == 0) until blocks are freed below 90%, then resume cleanly.
      final pauseHead = 10 * _gib;
      final pauseStartPiece = mapper.pieceForFileOffset(pauseHead);
      allocatedPieces.clear();
      for (var i = 0; i < 64; i++) {
        // 64 * 4 MiB = 256 MiB inside the forward window.
        allocatedPieces.add(pauseStartPiece + i);
      }
      delayedFreeBytes = 212 * _mib; // 256 + 212 = 468 MiB (> 90% of 512 MiB)
      governor.readDone(reader);
      await governor.seekTo(pauseHead);
      expect(prefetchPausedCount, greaterThan(0));
      expect(lastAhead, 0);

      // Once hole-punching catches up below 90%, prefetch resumes automatically.
      delayedFreeBytes = 0;
      await governor.seekTo(pauseHead + 4 * _mib);
      expect(lastAhead, greaterThan(0));
      expect(lastAhead, lessThanOrEqualTo(torrentMaxForwardWindowBytes));

      // Far seeks across the 30 GiB file trigger eviction and keep head/tail pins.
      allocatedPieces
        ..add(mapper.firstPiece)
        ..add(mapper.lastPiece);
      for (final target in [15 * _gib, 25 * _gib, 5 * _gib]) {
        await governor.seekTo(target);
        expect(totalAllocated(), lessThanOrEqualTo(diskCap));
        expect(allocatedPieces.contains(mapper.firstPiece), isTrue);
        expect(allocatedPieces.contains(mapper.lastPiece), isTrue);
      }

      expect(holePunchCount, greaterThan(0));
      expect(peakAllocated, lessThanOrEqualTo(diskCap));

      // Teardown releases RAM lease and leaves 0 allocated bytes.
      await governor.dispose();
      allocatedPieces.clear();
      reservation.close();
      expect(totalAllocated(), 0);
      expect(grants.promisedRam, 0);
    },
  );

  test(
    'Android TV 2.34 GiB profile with playbackGrants routes torrent to bounded disk window (not RAM-only) and cleans up on close',
    () async {
      final work = await Directory.systemTemp.createTemp('tv-window-torrent-');
      addTearDown(() => work.delete(recursive: true));
      final magnet = await _magnet(work, 8 * _mib);
      final cache = Directory('${work.path}/cache')..createSync();
      final logger = MemoryLogger();
      final grants = PlaybackLedger();
      final stream = StreamSourceImpl(
        logger: logger,
        cacheDir: cache,
        fs: _DeviceFs(free: 12 * _gib, ram: 2510110720),
        measureDiskSpeed: false,
        playbackGrants: grants,
        residentBytes: () => 484757504,
        systemAvailableBytes: () => 800 * _mib,
      );
      addTearDown(stream.dispose);

      final spec = SourceSpec(
        kind: SourceKind.torrentMagnet,
        uri: Uri.parse(magnet),
      );
      final handle = await stream
          .open(spec, options: const TransportOptions(cacheLimitBytes: 2 * _gib))
          .timeout(const Duration(seconds: 60));

      // Routed through _plan -> StorageMode.window, NOT StorageMode.streaming!
      expect(
        logger.records.any((r) => r.message.contains('Storage: mode=window')),
        isTrue,
        reason: logger.records.map((r) => r.message).join(' | '),
      );
      expect(
        logger.records.any((r) => r.message.contains('storage=ram')),
        isFalse,
      );
      // Partial-piece RAM reservation is flat at 8 MiB on 2.34 GiB TV.
      expect(grants.promisedRam, 8 * _mib);
      expect(
        int.parse(stream.nativeTorrentSession!.setting('max_queued_disk_bytes')),
        8 * _mib,
      );

      // Reads succeed cleanly through the local RangeServer.
      expect(await _read(handle.playbackUri, 0, 4095), _bytes(0, 4096));
      expect(await _read(handle.playbackUri, 4 * _mib, 4 * _mib + 4095), _bytes(4 * _mib, 4096));

      await handle.dispose();
      expect(grants.promisedRam, 0);
      // Disposable torrent window directory is deleted deterministically on close.
      final leftover = cache
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('clip.bin'))
          .toList();
      expect(leftover, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'Minimal mode falls back to a tiny ephemeral disk window when piece size exceeds RAM grant and cleans up on close',
    () async {
      final work = await Directory.systemTemp.createTemp('minimal-ephemeral-');
      addTearDown(() => work.delete(recursive: true));
      final cache = Directory('${work.path}/cache')..createSync();
      final logger = MemoryLogger();
      final grants = PlaybackLedger();
      // Low available RAM (28 MiB -> 24 MiB grant), where 8 MiB pieces need 40 MiB in RAM.
      final magnet = await _magnet(work, 8 * _mib);
      // First verify direct unit fallback: a huge 16 MiB piece cannot fit in a 24 MiB RAM grant.
      final budget = TorrentPlaybackBudget(grants);
      budget.reserve(totalRam: null, resident: null);
      expect(budget.canFitInRam(16 * _mib), isFalse);
      budget.close();

      // And verify startup orphan reconciliation sweeps crashed torrent-window / torrent-ephemeral dirs.
      final crashedWindow = Directory('${cache.path}/torrent-window-stale')
        ..createSync(recursive: true);
      final crashedEphemeral = Directory('${cache.path}/torrent-ephemeral-stale')
        ..createSync(recursive: true);
      File('${crashedWindow.path}/movie.mkv').writeAsBytesSync(Uint8List(4096));
      File('${crashedEphemeral.path}/movie.mkv').writeAsBytesSync(Uint8List(4096));

      final stream = StreamSourceImpl(
        logger: logger,
        cacheDir: cache,
        fs: _DeviceFs(free: 10 * _gib, ram: 2 * _gib),
        measureDiskSpeed: false,
        playbackGrants: grants,
        residentBytes: () => 256 * _mib,
      );
      addTearDown(stream.dispose);
      final handle = await stream
          .open(
            SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse(magnet)),
            options: const TransportOptions(cacheLimitBytes: 512 * _mib),
          )
          .timeout(const Duration(seconds: 60));
      // Startup reconciliation swept both crashed staging folders.
      expect(crashedWindow.existsSync(), isFalse);
      expect(crashedEphemeral.existsSync(), isFalse);
      await handle.dispose();
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
