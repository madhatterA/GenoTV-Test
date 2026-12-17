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
import 'package:transport/src/cache/torrent_playback_budget.dart';
import 'package:transport/src/torrent/torrent_fetch.dart' show magnetInfoHash;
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

class _UnknownFs extends _FakeFs {
  _UnknownFs() : super(0);
  @override
  int totalRamBytes() => throw FsNativeException('ram', '', -1);
  @override
  int freeBytes(String path) => throw FsNativeException('free', path, -1);
}

Uint8List _bytes(int start, int count) {
  final out = Uint8List(count);
  for (var i = 0; i < count; i++) {
    final at = start + i;
    out[i] = (at * 31 + (at >> 8)) & 0xff;
  }
  return out;
}

Future<HttpServer> _origin([int total = _total, List<(int, int)>? ranges]) async {
  final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => origin.close(force: true));
  origin.listen((req) async {
    final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(req.headers.value('range') ?? '');
    final start = m == null ? 0 : int.parse(m[1]!);
    final end = m == null || m[2]!.isEmpty ? total - 1 : int.parse(m[2]!);
    if (req.method != 'HEAD') ranges?.add((start, end));
    req.response.headers.set('accept-ranges', 'bytes');
    if (m != null) {
      req.response.statusCode = HttpStatus.partialContent;
      req.response.headers.set('content-range', 'bytes $start-$end/$total');
    }
    req.response.contentLength = end - start + 1;
    if (req.method != 'HEAD') req.response.add(_bytes(start, end - start + 1));
    await req.response.close().catchError((Object _) => req.response);
  });
  return origin;
}

Future<String> _magnet(Directory work, {int total = _total}) async {
  final media = File('${work.path}/seed/clip.bin')..createSync(recursive: true);
  final raf = media.openSync(mode: FileMode.write);
  for (var at = 0; at < total; at += _mib) {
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

  group('HTTP grants', () {
    late PlaybackLedger grants;
    late Directory cache;

    setUp(() {
      grants = PlaybackLedger();
      cache = Directory('${work.path}/cache')..createSync();
    });

    StreamSourceImpl playback(FsNative fs) {
      final s = StreamSourceImpl(
        logger: logger,
        cacheDir: cache,
        fs: fs,
        measureDiskSpeed: false,
        playbackGrants: grants,
        residentBytes: () => 128 * _mib,
      );
      addTearDown(s.dispose);
      return s;
    }

    Future<SourceSpec> localOrigin() async {
      final origin = await _origin();
      return SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('http://127.0.0.1:${origin.port}/m.bin'),
      );
    }

    test('Minimal shares one bounded ring until the last reader and never writes media', () async {
      final spec = await localOrigin();
      final stream = playback(_FakeFs(100 * _gib));
      const options = TransportOptions(cacheLimitBytes: 0);
      final first = await stream.open(spec, options: options);
      final held = grants.promisedRam;
      expect(held, inInclusiveRange(8 * _mib, 48 * _mib));
      final second = await stream.open(spec, options: options);
      expect(grants.promisedRam, held);
      expect(grants.promisedDisk, 0);
      await first.dispose();
      expect(grants.promisedRam, held);
      expect(await _read(second.playbackUri, 0, 99), _bytes(0, 100));
      await second.dispose();
      expect(grants.promisedRam, 0);
      expect(cache.listSync(), isEmpty);
    });

    test('unknown probes still serve bytes from conservative RAM without disk', () async {
      final spec = await localOrigin();
      final handle = await playback(_UnknownFs()).open(spec);
      expect(handle.playbackUri, isNot(spec.uri));
      expect(grants.promisedRam, inInclusiveRange(8 * _mib, 24 * _mib));
      expect(grants.promisedDisk, 0);
      expect(await _read(handle.playbackUri, 0, 99), _bytes(0, 100));
      await handle.dispose();
      expect(grants.promisedRam, 0);
      expect(cache.listSync(), isEmpty);
    });

    test('safe fast disk charges the file, manual cap can force RAM, teardown releases both', () async {
      await File('${cache.path}/.disk_speed').writeAsString('120');
      final stream = playback(_FakeFs(100 * _gib));
      final handle = await stream.open(await localOrigin());
      expect(grants.promisedDisk, _total);
      expect(await _read(handle.playbackUri, 0, 99), _bytes(0, 100));
      await handle.dispose();
      expect(grants.promisedDisk, 0);
      final minimal = await stream.open(await localOrigin(), options: const TransportOptions(cacheLimitBytes: 1024));
      expect(grants.promisedDisk, 0);
      expect(grants.promisedRam, greaterThan(0));
      await minimal.dispose();
      expect(grants.promisedRam, 0);
    });

    test('bounded HTTP window serves distant ranges under a 32 MiB user cap', () async {
      await File('${cache.path}/.disk_speed').writeAsString('120');
      final stream = playback(_FakeFs(2 * _gib));
      final origin = await _origin(96 * _mib);
      final spec = SourceSpec(kind: SourceKind.httpUrl, uri: Uri.parse('http://127.0.0.1:${origin.port}/big.bin'));
      final handle = await stream.open(spec, options: const TransportOptions(cacheLimitBytes: 32 * _mib));
      try {
        expect(grants.promisedDisk, 32 * _mib);
        for (final offset in [0, 40 * _mib, 80 * _mib, 0]) {
          expect(await _read(handle.playbackUri, offset, offset + 255), _bytes(offset, 256));
          final allocated = stream.playbackStorage(spec)['allocated'];
          expect(allocated, isNotNull);
          expect(allocated!, lessThanOrEqualTo(grants.promisedDisk));
        }
      } finally {
        await handle.dispose();
      }
      expect(grants.promisedDisk, 0);
      expect(grants.promisedRam, 0);
    });

    test('bounded prefetch stops during idle playback and resumes below half', () async {
      final stream = playback(_UnknownFs());
      final requests = <(int, int)>[];
      const size = 96 * _mib;
      final origin = await _origin(size, requests);
      final spec = SourceSpec(kind: SourceKind.httpUrl, uri: Uri.parse('http://127.0.0.1:${origin.port}/idle.bin'));
      final handle = await stream.open(spec, options: const TransportOptions(cacheLimitBytes: 0));
      try {
        Future<void> waitUntil(bool Function() condition) async {
          for (var i = 0; i < 100 && !condition(); i++) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
          expect(condition(), isTrue, reason: requests.toString());
        }
        int last() => requests.where((pair) => pair.$1 < size ~/ 2)
            .fold(0, (v, pair) => pair.$2 > v ? pair.$2 : v);
        await waitUntil(() => last() >= 4 * _mib - 1);
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(last(), 4 * _mib - 1);
        final data = await _read(handle.playbackUri, 0, 3 * _mib + 262143);
        expect(data, _bytes(0, 3 * _mib + 262144));
        await waitUntil(() => last() > 4 * _mib);
        await handle.seekHint(54 * _mib);
        expect(await _read(handle.playbackUri, 54 * _mib, 54 * _mib + 1023),
            _bytes(54 * _mib, 1024));
        expect(requests.where((pair) => pair.$1 >= 54 * _mib && pair.$1 < size - 2 * _mib)
            .every((pair) => pair.$2 < 58 * _mib), isTrue);
      } finally {
        await handle.dispose();
      }
    });

    test('HTTP grants pressure ring survives repeated seeks with reader pins', () async {
      grants.reportPressure();
      final stream = playback(_UnknownFs());
      final origin = await _origin(96 * _mib);
      final spec = SourceSpec(kind: SourceKind.httpUrl, uri: Uri.parse('http://127.0.0.1:${origin.port}/pressure.bin'));
      final handle = await stream.open(spec, options: const TransportOptions(cacheLimitBytes: 0));
      try {
        expect(grants.promisedRam, 12 * _mib);
        expect(logged('ring=4194304 '), isTrue);
        for (final m in [0, 27, 55, 30, 80, 5]) {
          final from = m * _mib + 41;
          await handle.seekHint(from);
          final actual = await _read(handle.playbackUri, from, from + _mib - 1);
          expect(actual, _bytes(from, _mib));
        }
      } finally {
        await handle.dispose();
      }
      expect(grants.promisedRam, 0);
      expect(cache.listSync(), isEmpty);
    });

    test('Minimal HTTP re-fetches ranges after two RAM wraps without media writes', () async {
      final stream = playback(_UnknownFs());
      final origin = await _origin(96 * _mib);
      final spec = SourceSpec(kind: SourceKind.httpUrl, uri: Uri.parse('http://127.0.0.1:${origin.port}/ram.bin'));
      final handle = await stream.open(spec, options: const TransportOptions(cacheLimitBytes: 0));
      try {
        expect(handle.playbackUri, isNot(spec.uri));
        expect(grants.promisedRam, 24 * _mib);
        for (final offset in [0, 40 * _mib + 41, 80 * _mib + 67, 1337]) {
          expect(await _read(handle.playbackUri, offset, offset + 255), _bytes(offset, 256));
        }
      } finally {
        await handle.dispose();
      }
      expect(cache.listSync(), isEmpty);
      expect(grants.promisedRam, 0);
    });

    test('a refused open releases its pre-probe reservation', () async {
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      origin.listen((req) async {
        req.response.statusCode = 404;
        await req.response.close();
      });
      final spec = SourceSpec(kind: SourceKind.httpUrl, uri: Uri.parse('http://127.0.0.1:${origin.port}/missing'));
      await expectLater(
        playback(_FakeFs(100 * _gib)).open(spec),
        throwsA(
          isA<TransportFailure>().having(
            (e) => e.code,
            'code',
            'transport.http.unreachable',
          ),
        ),
      );
      expect(grants.promisedRam, 0);
      expect(grants.promisedDisk, 0);
    });
  });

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

  group('torrent grants', () {
    late PlaybackLedger grants;
    late Directory cache;

    setUp(() {
      grants = PlaybackLedger();
      cache = Directory('${work.path}/cache')..createSync();
    });

    StreamSourceImpl playback({int rss = 128 * _mib}) {
      final s = StreamSourceImpl(
        logger: logger,
        cacheDir: cache,
        fs: _FakeFs(100 * _gib),
        measureDiskSpeed: false,
        playbackGrants: grants,
        residentBytes: () => rss,
      );
      addTearDown(s.dispose);
      return s;
    }

    test('native double ring and read copies stay inside the grant', () {
      final budget = TorrentPlaybackBudget(grants);
      addTearDown(budget.close);
      expect(budget.reserve(totalRam: null, resident: null), 8 * _mib);
      expect(grants.promisedRam, 24 * _mib);
      for (final piece in [_mib ~/ 4, _mib ~/ 2, _mib, 2 * _mib, 4 * _mib]) {
        final ring = budget.ringFor(piece);
        expect(ring % piece, 0);
        expect(
          2 * ring + TorrentPlaybackBudget.readBuffer + TorrentPlaybackBudget.metadata,
          lessThanOrEqualTo(grants.promisedRam),
        );
      }
      expect(
        () => budget.ringFor(5 * _mib),
        throwsA(
          isA<TransportFailure>()
              .having((e) => e.code, 'code', 'transport.memory.insufficient')
              .having((e) => e.cause.toString(), 'cause', contains('28 MiB')),
        ),
      );
      expect(() => budget.ringFor(0), throwsA(isA<TransportFailure>()));
    });

    test('oversized local metadata releases the provisional reservation', () async {
      final file = File('${work.path}/large.torrent');
      await file.writeAsBytes(Uint8List(2 * _mib + 1));
      final spec = SourceSpec(kind: SourceKind.torrentFile, uri: file.uri);
      await expectLater(playback().open(spec), throwsA(isA<TransportFailure>()
          .having((e) => e.cause.toString(), 'cause', contains('2 MiB'))));
      expect(grants.promisedRam, 0);
      expect(grants.promisedDisk, 0);
    });

    test('Minimal charges native memory until the last reader, seeks and writes no payload', () async {
      final uri = Uri.parse(await _magnet(work, total: 64 * _mib));
      final spec = SourceSpec(kind: SourceKind.torrentMagnet, uri: uri);
      final stream = playback();
      const options = TransportOptions(cacheLimitBytes: 0);
      final first = await stream.open(spec, options: options);
      final held = grants.promisedRam;
      expect(held, inInclusiveRange(24 * _mib, 48 * _mib));
      expect(grants.promisedDisk, 0);
      final second = await stream.open(spec, options: options);
      expect(grants.promisedRam, held);
      final results = await Future.wait([
        _read(first.playbackUri, _mib - 2048, _mib + 2047),
        _read(second.playbackUri, 63 * _mib, 63 * _mib + 4095),
      ]);
      expect(results.first, _bytes(_mib - 2048, 4096));
      expect(results.last, _bytes(63 * _mib, 4096));
      await first.dispose();
      expect(grants.promisedRam, held);
      for (final m in [25, 50, 5]) {
        final offset = m * _mib;
        await second.seekHint(offset);
        expect(await _read(second.playbackUri, offset, offset + 4095), _bytes(offset, 4096));
        final stored = stream.nativeTorrentSession!.ramBytes(magnetInfoHash(uri)!);
        expect(stored, inInclusiveRange(1, held - 8 * _mib));
      }
      await second.dispose();
      expect(grants.promisedRam, 0);
      expect(cache.listSync(recursive: true).whereType<File>(), isEmpty);
    }, timeout: const Timeout(Duration(seconds: 90)));

    test('measured exhaustion refuses before native metadata', () async {
      final spec = SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse('magnet:?xt=invalid'));
      await expectLater(
        playback(rss: 1 << 60).open(spec),
        throwsA(
          isA<TransportFailure>()
              .having((e) => e.code, 'code', 'transport.memory.insufficient')
              .having((e) => e.cause.toString(), 'cause', contains('MiB')),
        ),
      );
      expect(grants.promisedRam, 0);
    });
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
