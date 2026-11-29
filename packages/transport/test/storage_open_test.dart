import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'harness/native_fixture.dart';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/cache_budget.dart';
import 'package:transport/src/cache/storage_policy.dart';
import 'package:transport/src/torrent/lt_ffi_session.dart';
import 'package:transport/src/torrent/media_file_selector.dart';
import 'package:transport/src/torrent/piece_mapper.dart';
import 'package:transport/src/torrent/torrent_metadata.dart';
import 'package:transport/src/torrent/torrent_sparse_source.dart';
import 'package:transport/transport.dart';

const _mib = 1024 * 1024;
const _gib = 1024 * _mib;
const _total = 8 * _mib;

class _FakeFs extends FsNative {
  _FakeFs(this.free);
  final int free;
  @override
  int freeBytes(String path) => free;
}

Uint8List _bytes(int start, int count) {
  final out = Uint8List(count);
  for (var i = 0; i < count; i++) {
    final at = start + i;
    out[i] = (at * 31 + (at >> 8)) & 0xff;
  }
  return out;
}

Future<HttpServer> _origin() async {
  final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => origin.close(force: true));
  origin.listen((req) async {
    final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(req.headers.value('range') ?? '');
    final start = m == null ? 0 : int.parse(m[1]!);
    final end = m == null || m[2]!.isEmpty ? _total - 1 : int.parse(m[2]!);
    req.response.headers.set('accept-ranges', 'bytes');
    if (m != null) {
      req.response.statusCode = HttpStatus.partialContent;
      req.response.headers.set('content-range', 'bytes $start-$end/$_total');
    }
    req.response.contentLength = end - start + 1;
    if (req.method != 'HEAD') req.response.add(_bytes(start, end - start + 1));
    await req.response.close().catchError((Object _) => req.response);
  });
  return origin;
}

Future<String> _magnet(Directory work) async {
  final media = File('${work.path}/seed/clip.bin')..createSync(recursive: true);
  final raf = media.openSync(mode: FileMode.write);
  for (var at = 0; at < _total; at += _mib) {
    raf.writeFromSync(_bytes(at, _mib));
  }
  raf.closeSync();
  final seeder = await startNativeFixture(['test/harness/torrent_seeder.py', media.path]);
  final magnet = Completer<String>();
  seeder.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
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
  late Directory work;
  late MemoryLogger logger;
  setUp(() async {
    work = await Directory.systemTemp.createTemp('storage-open-');
    addTearDown(() => work.delete(recursive: true));
    logger = MemoryLogger();
  });

  StreamSourceImpl source(int free) {
    final s = StreamSourceImpl(
      logger: logger,
      cacheDir: Directory('${work.path}/cache'),
      fs: _FakeFs(free),
      measureDiskSpeed: false,
    );
    addTearDown(s.dispose);
    return s;
  }

  bool logged(String text) => logger.records.any((r) => r.message.contains(text));

  group('HTTP', () {
    test('1.15 GB free (the owner case): served from memory, nothing on disk', () async {
      final origin = await _origin();
      final spec = SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('http://127.0.0.1:${origin.port}/m.bin'),
      );
      final handle = await source((1.15 * _gib).round()).open(spec);
      expect(handle.playbackUri, isNot(spec.uri));
      expect(logged('Storage: mode=streaming'), isTrue);
      expect(logged('kind=http'), isTrue);
      expect(logged('storage=ram'), isTrue);
      expect(await _read(handle.playbackUri, 0, 99), _bytes(0, 100));
      await handle.dispose();
      expect(
        Directory('${work.path}/cache').listSync().where((e) => e.path.endsWith('.partial')),
        isEmpty,
      );
    });

    test('plenty of free space: the cache window serves it', () async {
      final origin = await _origin();
      final spec = SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('http://127.0.0.1:${origin.port}/m.bin'),
      );
      final handle = await source(100 * _gib).open(spec);
      expect(handle.playbackUri, isNot(spec.uri));
      expect(logged('Storage: mode=fullFile'), isTrue);
      expect(await _read(handle.playbackUri, 0, 99), _bytes(0, 100));
      await handle.dispose();
    });

    test('Minimal keeps nothing on disk even with plenty free', () async {
      final origin = await _origin();
      final spec = SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('http://127.0.0.1:${origin.port}/m.bin'),
      );
      final handle = await source(100 * _gib).open(
        spec,
        options: const TransportOptions(cacheLimitBytes: 0),
      );
      expect(handle.playbackUri, isNot(spec.uri));
      expect(logged('storage=ram'), isTrue);
      await handle.dispose();
    });

    test('a custom user agent still streams from memory', () async {
      final origin = await _origin();
      final spec = SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('http://127.0.0.1:${origin.port}/m.bin'),
      );
      final handle = await source((1.15 * _gib).round()).open(
        spec,
        options: const TransportOptions(userAgent: 'x'),
      );
      expect(handle.playbackUri, isNot(spec.uri));
      expect(logged('storage=ram'), isTrue, reason: logger.records.map((r) => r.message).join(' | '));
      await handle.dispose();
    });
  });

  test('the first open measures the disk speed in the background', () async {
    final origin = await _origin();
    final s = StreamSourceImpl(
      logger: logger,
      cacheDir: Directory('${work.path}/cache'),
      fs: _FakeFs(100 * _gib),
    );
    final handle = await s.open(
      SourceSpec(kind: SourceKind.httpUrl, uri: Uri.parse('http://127.0.0.1:${origin.port}/m.bin')),
    );
    await handle.dispose();
    await s.dispose();
    expect(File('${work.path}/cache/.disk_speed').existsSync(), isTrue);
    expect(File('${work.path}/cache/.disk_speed_probe').existsSync(), isFalse);
  });

  group('torrent', () {
    test('1.15 GB free opens in memory and reads', () async {
      final magnet = await _magnet(work);
      final handle = await source((1.15 * _gib).round()).open(
        SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse(magnet)),
      ).timeout(const Duration(seconds: 60));
      expect(logged('Storage: mode=streaming'), isTrue);
      expect(logged('kind=torrent'), isTrue);
      expect(await _read(handle.playbackUri, 0, 4095), _bytes(0, 4096));
      await handle.dispose();
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('400 MB free is no refusal for a torrent: it plays from memory', () async {
      final magnet = await _magnet(work);
      final handle = await source(400 * _mib).open(
        SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse(magnet)),
      ).timeout(const Duration(seconds: 60));
      expect(logged('storage=ram'), isTrue);
      expect(await _read(handle.playbackUri, 0, 4095), _bytes(0, 4096));
      await handle.dispose();
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('a disk-full file error moves the torrent to memory and keeps playing; others fail', () async {
      final magnet = await _magnet(work);
      final session = LtFfiSession();
      addTearDown(session.dispose);
      final cache = Directory('${work.path}/lt')..createSync();
      final torrent = session.addMagnet(magnet, savePath: cache.path);
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (!torrent.metadataReady && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(torrent.metadataReady, isTrue, reason: session.error);
      final files = [
        for (var i = 0; i < torrent.fileCount; i++)
          () {
            final f = torrent.file(i);
            return TorrentFile(path: f.path, offset: f.offset, length: f.size);
          }(),
      ];
      final selected = const MediaFileSelector().select(
        TorrentMetadata(files: files, pieceLength: torrent.pieceLength),
      );
      final src = TorrentSparseSource.fromNative(
        torrent: torrent,
        fileIndex: files.indexOf(selected),
        mapper: PieceMapper(
          pieceLength: torrent.pieceLength,
          fileOffsetInTorrent: selected.offset,
          fileLength: selected.length,
        ),
      );
      addTearDown(src.dispose);
      final budget = CacheBudget(
        dir: cache,
        fs: _FakeFs(10 * _gib),
        logger: logger,
        state: null,
        openNames: () => {},
        openKeys: () => {},
      )..limit = 4 * _gib;
      var fullEvents = 0;
      var movedEvents = 0;
      final mediaFile = File('${cache.path}/${selected.path}');
      await src.enableCacheLimit(
        budget: budget,
        logger: logger,
        filePath: mediaFile.path,
        ramFallback: TorrentRam(key: torrent.infoHash, ringBytes: 64 * _mib),
        onDiskFull: () async {
          fullEvents++;
          budget.limit = streamingFloorBytes;
        },
        onMovedToRam: () async {
          movedEvents++;
          if (mediaFile.existsSync()) mediaFile.deleteSync();
        },
      );
      await src.waitFor(const ByteRange(0, 4095)).timeout(const Duration(seconds: 30));
      expect(mediaFile.existsSync(), isTrue, reason: 'on disk before the disk is full');
      src.onAlert(const LtAlertEvent(4, errorCode: 28, message: 'no space'));
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(fullEvents, 1);
      expect(movedEvents, 1);
      expect(budget.limit, streamingFloorBytes);
      expect(src.inRam, isTrue);
      expect(logged('Storage: disk full -> torrent moved to memory'), isTrue);
      expect(src.currentStatus.state, isNot(SourceState.failed));
      expect(src.currentStatus.failure, isNull);
      // The torrent lives in memory now: reads still work, the file stays gone.
      await src.waitFor(const ByteRange(0, 4095)).timeout(const Duration(seconds: 30));
      final out = Uint8List(4096);
      expect(torrent.read(files.indexOf(selected), 0, out), 4096);
      expect(out, _bytes(0, 4096));
      expect(session.ramBytes(torrent.infoHash), greaterThan(0));
      expect(mediaFile.existsSync(), isFalse);
      // Another file error keeps today's behaviour: the stream fails.
      src.onAlert(const LtAlertEvent(4, errorCode: 13, message: 'denied'));
      expect(fullEvents, 1);
      expect(src.currentStatus.state, SourceState.failed);
      expect(src.currentStatus.failure?.code, 'transport.torrent.file_error');
      expect(movedEvents, 1);
    }, timeout: const Timeout(Duration(minutes: 2)));
  });
}
