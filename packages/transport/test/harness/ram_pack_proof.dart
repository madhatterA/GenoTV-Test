// Proof harness for the RAM torrent + resume pack work (not part of the suite:
// no _test suffix). Real FsNative, a cache directory on a small volume.
// Run: SCEN=ram|full|pack CACHE=<dir on the volume> FILL=<junk file on the
//   volume> OUT=<log> flutter test test/harness/ram_pack_proof.dart
//   ram:  ~1.2 GB free. A torrent opens in memory; 20 MB at the start, 20 MB
//         after a far seek, 20 MB back at the start; sha256 of every read.
//   full: ~2.9 GB free, a torrent in disk mode; the volume is then filled to 0
//         bytes free and KEPT full (nothing is ever freed for the cache).
//   pack: four closed titles (HTTP and torrent, finished and unfinished), a
//         tight limit, then a reopen at the stop offset.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'native_fixture.dart';

import 'package:contracts/contracts.dart';
import 'package:contracts/fakes/fake_repositories.dart';
import 'package:core/core.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/cache_budget.dart';
import 'package:transport/transport.dart';

final _env = Platform.environment;
const _mib = 1024 * 1024;

Uint8List _bytes(int start, int count) {
  final out = Uint8List(count);
  for (var i = 0; i < count; i++) {
    final at = start + i;
    out[i] = (at * 31 + (at >> 8)) & 0xff;
  }
  return out;
}

String _sha(List<int> data) => sha256.convert(data).toString();

void main() {
  final scen = _env['SCEN']!;
  final cache = Directory(_env['CACHE']!);
  final out = File(_env['OUT']!);
  final fs = FsNative();
  void note(String line) => out.writeAsStringSync('$line\n', mode: FileMode.append);
  String free() => '${(fs.freeBytes(cache.path) / _mib).round()} MiB free';

  Future<File> media(String name, int total) async {
    final dir = await Directory.systemTemp.createTemp('ram-proof-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/$name')..createSync();
    final raf = file.openSync(mode: FileMode.write);
    for (var at = 0; at < total; at += _mib) {
      raf.writeFromSync(_bytes(at, _mib));
    }
    raf.closeSync();
    return file;
  }

  Future<String> magnet(File file) async {
    final seeder = await startNativeFixture(['test/harness/torrent_seeder.py', file.path]);
    final m = Completer<String>();
    seeder.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((l) {
      if (l.startsWith('magnet=') && !m.isCompleted) m.complete(l.substring(7));
    });
    unawaited(seeder.stderr.drain<void>());
    return m.future.timeout(const Duration(seconds: 30));
  }

  final client = HttpClient();
  tearDownAll(() => client.close(force: true));
  /// Reads [count] bytes at [from] through [uri]; returns the sha256 and checks every byte.
  Future<String> read(Uri uri, int from, int count) async {
    final req = await client.getUrl(uri);
    req.headers.set('range', 'bytes=$from-${from + count - 1}');
    final res = await req.close();
    var at = from;
    final digest = AccumulatorSink<Digest>();
    final input = sha256.startChunkedConversion(digest);
    await for (final chunk in res) {
      expect(chunk, _bytes(at, chunk.length), reason: 'bytes at $at');
      input.add(chunk);
      at += chunk.length;
    }
    input.close();
    expect(at, from + count);
    return digest.events.single.toString();
  }

  String expected(int from, int count) {
    final input = AccumulatorSink<Digest>();
    final conv = sha256.startChunkedConversion(input);
    for (var at = from; at < from + count; at += _mib) {
      conv.add(_bytes(at, (from + count - at).clamp(0, _mib)));
    }
    conv.close();
    return input.events.single.toString();
  }

  late MemoryLogger logger;
  void dumpLogs() {
    for (final r in logger.records) {
      if (r.message.startsWith('Storage:') ||
          r.message.contains('Cache') ||
          r.message.contains('ring=') ||
          r.level.index >= LogLevel.warn.index) {
        note('LOG ${r.timestamp.toIso8601String().substring(14, 23)} ${r.level} ${r.message} ${r.error ?? ''}');
      }
    }
  }

  void listCache(String label) {
    note('--- cache listing: $label (${free()})');
    for (final e in cache.listSync(recursive: true).whereType<File>()) {
      final name = e.path.substring(cache.path.length + 1);
      note('  ${fs.allocatedBytes(e.path).toString().padLeft(11)} allocated  ${e.lengthSync().toString().padLeft(11)} length  $name');
    }
  }

  setUp(() {
    cache.createSync(recursive: true);
    logger = MemoryLogger(capacity: 200000);
    addTearDown(dumpLogs);
  });

  test('ram: torrent from memory on a nearly full volume', () async {
    if (scen != 'ram') return;
    note('before: ${free()}');
    final source = StreamSourceImpl(logger: logger, cacheDir: cache);
    addTearDown(source.dispose);
    final tfile = await media('clip.bin', 900 * _mib);
    final link = await magnet(tfile);
    final t = await source
        .open(SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse(link)))
        .timeout(const Duration(seconds: 90));
    final lt = source.nativeTorrentSession!;
    final hash = lt.infoHashOf(Uint8List.fromList(utf8.encode(link)), magnet: true);
    Future<void> step(String label, int from) async {
      if (from != 0 || label.startsWith('start')) await t.seekHint(from);
      final sha = await read(t.playbackUri, from, 20 * _mib);
      note('$label: read 20 MiB at ${from ~/ _mib} MiB sha256=$sha expected=${expected(from, 20 * _mib)} '
          'match=${sha == expected(from, 20 * _mib)}');
      note('  RAM held ${(lt.ramBytes(hash) / _mib).toStringAsFixed(1)} MiB; ${free()}');
    }

    await step('start', 0);
    await step('far seek', 800 * _mib);
    await step('seek back', 0);
    listCache('torrent open in memory');
    await t.dispose();
    note('RAM after close: ${lt.ramBytes(hash)} (-1 = released)');
    listCache('after close');
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('full: the disk fills to 0 bytes free and stays full', () async {
    if (scen != 'full') return;
    note('before: ${free()}');
    final source = StreamSourceImpl(logger: logger, cacheDir: cache);
    addTearDown(source.dispose);
    final tfile = await media('clip.bin', 1500 * _mib);
    final link = await magnet(tfile);
    final t = await source
        .open(SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse(link)))
        .timeout(const Duration(seconds: 90));
    final lt = source.nativeTorrentSession!;
    final hash = lt.infoHashOf(Uint8List.fromList(utf8.encode(link)), magnet: true);
    var at = 0;
    Future<void> readNext(int mib) async {
      final sha = await read(t.playbackUri, at, mib * _mib).timeout(const Duration(seconds: 90));
      note('read ${mib} MiB at ${at ~/ _mib} MiB ok=${sha == expected(at, mib * _mib)}; RAM ${lt.ramBytes(hash) < 0 ? 'not in memory (disk mode)' : '${(lt.ramBytes(hash) / _mib).toStringAsFixed(1)} MiB'}; ${free()}');
      at += mib * _mib;
    }

    await readNext(60);
    listCache('disk mode, before the fill');
    final fill = File(_env['FILL']!).openSync(mode: FileMode.write);
    final junk = Uint8List(8 * _mib);
    var filled = 0;
    try {
      while (true) {
        fill.writeFromSync(junk);
        fill.flushSync();
        filled += 8;
      }
    } on FileSystemException catch (e) {
      note('fill stopped after $filled MiB: errno=${e.osError?.errorCode} ${free()}');
    }
    // Another app takes every byte that frees up, for the rest of the test:
    // the volume stays at 0 bytes free.
    final grabber = Timer.periodic(const Duration(milliseconds: 5), (_) {
      try {
        fill.writeFromSync(Uint8List(1 * _mib));
        fill.flushSync();
      } on FileSystemException {
        // still full
      }
    });
    addTearDown(grabber.cancel);
    final watch = Timer.periodic(const Duration(seconds: 3), (_) => note('tick ${free()}'));
    addTearDown(watch.cancel);
    await readNext(40);
    note('read 40 MiB more with the disk full');
    await t.seekHint(1300 * _mib);
    at = 1300 * _mib;
    await readNext(60);
    note('read the 60 MB span at 1300 MiB with ${free()}');
    listCache('after the disk filled');
    await t.dispose();
    grabber.cancel();
    fill.closeSync();
  }, timeout: const Timeout(Duration(minutes: 8)));

  test('pack: finished and unfinished titles, a tight limit, a reopen at the stop offset', () async {
    if (scen != 'pack') return;
    const size = 200 * _mib;
    final httpFiles = {
      '/h1.bin': await media('h1.bin', size),
      '/h2.bin': await media('h2.bin', size),
      '/dummy.bin': await media('dummy.bin', 10 * _mib),
    };
    final requests = <String>[];
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => origin.close(force: true));
    origin.listen((req) async {
      final file = httpFiles[req.uri.path]!;
      final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(req.headers.value('range') ?? '');
      final total = file.lengthSync();
      final start = m == null ? 0 : int.parse(m[1]!);
      final end = m == null || m[2]!.isEmpty ? total - 1 : int.parse(m[2]!);
      requests.add('${req.method} ${req.uri.path} $start-$end');
      req.response.headers.set('accept-ranges', 'bytes');
      if (m != null) {
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set('content-range', 'bytes $start-$end/$total');
      }
      req.response.contentLength = end - start + 1;
      if (req.method != 'HEAD') {
        try {
          await req.response.addStream(file.openRead(start, end + 1));
        } on Object {
          // client closed mid-range
        }
      }
      await req.response.close().catchError((Object _) => req.response);
    });
    SourceSpec http(String path) =>
        SourceSpec(kind: SourceKind.httpUrl, uri: Uri.parse('http://127.0.0.1:${origin.port}$path'));
    final ta = await magnet(await media('ta.bin', size));
    final tb = await magnet(await media('tb.bin', size));
    SourceSpec torrent(String link) => SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse(link));

    // The app persists its records in the database; one in-memory repository
    // plays that part across the three sessions.
    final state = FakeTransportStateRepository();
    StreamSourceImpl session(int limit) {
      final s = StreamSourceImpl(
        logger: logger,
        cacheDir: cache,
        exactCacheLimit: true,
        measureDiskSpeed: false,
        state: state,
      );
      addTearDown(s.dispose);
      return s;
    }

    TransportOptions limit(int bytes) => TransportOptions(cacheLimitBytes: bytes);

    // Session 1: each title is read from the start to where "playback stopped".
    final s1 = session(0);
    final stops = <String, int>{};
    Future<void> play(SourceSpec spec, String name, int upTo) async {
      final h = await s1.open(spec, options: limit(2048 * _mib)).timeout(const Duration(seconds: 90));
      for (var at = 0; at < upTo; at += 20 * _mib) {
        await read(h.playbackUri, at, (upTo - at).clamp(0, 20 * _mib));
      }
      stops[name] = upTo;
      // Let the rest of the file land (the file fits the limit: it is fetched whole).
      final deadline = DateTime.now().add(const Duration(seconds: 90));
      while (DateTime.now().isBefore(deadline) && (await h.status.first).available.ranges.fold<int>(0, (s, r) => s + r.length) < size) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      await h.dispose();
      note('played $name to ${upTo ~/ _mib} MiB (stop), ${free()}');
    }

    await play(http('/h1.bin'), 'h1 (http, finished)', 190 * _mib);
    await play(http('/h2.bin'), 'h2 (http, unfinished)', 120 * _mib);
    await play(torrent(ta), 'ta (torrent, finished)', 190 * _mib);
    await play(torrent(tb), 'tb (torrent, unfinished)', 120 * _mib);
    await s1.dispose();
    listCache('four titles closed, nothing evicted');
    for (final f in cache.listSync().whereType<File>().where((f) => f.path.endsWith('.pack'))) {
      note('SIDECAR ${f.uri.pathSegments.last}: ${f.readAsStringSync()}');
    }

    // Session 2: a tight limit, opening a small dummy title triggers makeRoom.
    final s2 = session(0);
    final before = <String, int>{
      for (final f in cache.listSync().whereType<File>().where((f) => f.path.endsWith('.partial')))
        f.uri.pathSegments.last: fs.allocatedBytes(f.path),
    };
    final dummy = await s2.open(http('/dummy.bin'), options: limit(150 * _mib));
    await dummy.dispose();
    await s2.dispose();
    note('limit 150 MiB applied while opening a dummy title');
    listCache('after the tight limit');
    note('allocated before the trim: $before');
    for (final f in cache.listSync().whereType<File>().where((f) => f.path.endsWith('.pack'))) {
      note('SIDECAR ${f.uri.pathSegments.last}: ${f.readAsStringSync()}');
    }

    // Session 3: reopen the unfinished titles at their stop offset.
    requests.clear();
    final s3 = session(0);
    final h = await s3.open(http('/h2.bin'), options: limit(2048 * _mib)).timeout(const Duration(seconds: 60));
    final stop = stops['h2 (http, unfinished)']!;
    final clock = Stopwatch()..start();
    final sha = await read(h.playbackUri, stop, 8 * _mib);
    note('HTTP reopen: read 8 MiB at the stop offset ${stop ~/ _mib} MiB in ${clock.elapsedMilliseconds} ms '
        'ok=${sha == expected(stop, 8 * _mib)}');
    final head = await read(h.playbackUri, 0, 8 * _mib);
    note('HTTP reopen: file head ok=${head == expected(0, 8 * _mib)}');
    final packLo = stop - 4 * _mib, packHi = stop + 32 * _mib;
    final inPack = requests.where((r) {
      final m = RegExp(r'(\d+)-(\d+)$').firstMatch(r)!;
      return r.contains('/h2.bin') && int.parse(m[1]!) < packHi && int.parse(m[2]!) >= packLo && !r.startsWith('HEAD');
    }).toList();
    note('origin requests during the reopen: ${requests.length}; touching the pack range [$packLo, $packHi): ${inPack.length} $inPack');
    note('origin requests: $requests');
    await h.dispose();

    final t = await s3.open(torrent(tb), options: limit(2048 * _mib)).timeout(const Duration(seconds: 90));
    final avail = (await t.status.first).available;
    final tstop = stops['tb (torrent, unfinished)']!;
    note('torrent reopen: available at open: ${avail.ranges.map((r) => '${r.start ~/ _mib}-${(r.endInclusive + 1) ~/ _mib} MiB').toList()}');
    final tclock = Stopwatch()..start();
    final tsha = await read(t.playbackUri, tstop, 8 * _mib);
    note('torrent reopen: read 8 MiB at the stop offset ${tstop ~/ _mib} MiB in ${tclock.elapsedMilliseconds} ms '
        'ok=${tsha == expected(tstop, 8 * _mib)}');
    await t.dispose();
    await s3.dispose();
  }, timeout: const Timeout(Duration(minutes: 15)));
}

/// Collects the single digest of a chunked conversion.
class AccumulatorSink<T> implements Sink<T> {
  final List<T> events = [];
  @override
  void add(T data) => events.add(data);
  @override
  void close() {}
}
