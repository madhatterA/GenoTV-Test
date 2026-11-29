// Proof harness for the adaptive storage work (not part of the suite: no
// _test suffix). Real FsNative, default (Auto) options, a cache directory on
// a small volume.
// Run: SCEN=small|full CACHE=<dir on the volume> FILL=<junk file on the
//   volume> OUT=<log> flutter test test/harness/storage_proof.dart
//   small: HTTP and torrent open with ~1.2 GB free, read 20 MB at the start
//          and 20 MB after a far seek.
//   full:  torrent with ~2 GB free; the volume is filled until ENOSPC while
//          playing; reads must continue after the disk-full recovery.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'native_fixture.dart';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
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

void main() {
  final scen = _env['SCEN']!;
  final cache = Directory(_env['CACHE']!);
  final out = File(_env['OUT']!);
  final fs = FsNative();
  void note(String line) => out.writeAsStringSync('$line\n', mode: FileMode.append);
  String free() => '${(fs.freeBytes(cache.path) / _mib).round()} MiB free';

  Future<File> media(String name, int total) async {
    final dir = await Directory.systemTemp.createTemp('storage-proof-');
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
  Future<int> read(Uri uri, int from, int count) async {
    final req = await client.getUrl(uri);
    req.headers.set('range', 'bytes=$from-${from + count - 1}');
    final res = await req.close();
    var at = from;
    await for (final chunk in res) {
      expect(chunk, _bytes(at, chunk.length), reason: 'bytes at $at');
      at += chunk.length;
    }
    expect(at, from + count);
    return at - from;
  }

  late MemoryLogger logger;
  late StreamSourceImpl source;
  void dumpLogs() {
    for (final r in logger.records) {
      if (r.message.startsWith('Storage:') ||
          r.message.contains('Cache') ||
          r.level.index >= LogLevel.warn.index) {
        note('LOG ${r.timestamp.toIso8601String().substring(14, 23)} ${r.level} ${r.message} ${r.error ?? ''}');
      }
    }
  }

  setUp(() {
    cache.createSync(recursive: true);
    logger = MemoryLogger(capacity: 200000);
    source = StreamSourceImpl(logger: logger, cacheDir: cache);
    addTearDown(source.dispose);
    addTearDown(dumpLogs);
  });

  test('small volume: HTTP and torrent open and read', () async {
    if (scen != 'small') return;
    note('before: ${free()}');
    final httpFile = await media('http.bin', 160 * _mib);
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => origin.close(force: true));
    origin.listen((req) async {
      final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(req.headers.value('range') ?? '');
      final total = httpFile.lengthSync();
      final start = m == null ? 0 : int.parse(m[1]!);
      final end = m == null || m[2]!.isEmpty ? total - 1 : int.parse(m[2]!);
      req.response.headers.set('accept-ranges', 'bytes');
      if (m != null) {
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set('content-range', 'bytes $start-$end/$total');
      }
      req.response.contentLength = end - start + 1;
      if (req.method != 'HEAD') {
        try {
          await req.response.addStream(httpFile.openRead(start, end + 1));
        } on Object {
          // client closed mid-range
        }
      }
      await req.response.close().catchError((Object _) => req.response);
    });
    final http = await source.open(
      SourceSpec(kind: SourceKind.httpUrl, uri: Uri.parse('http://127.0.0.1:${origin.port}/http.bin')),
    );
    note('HTTP playbackUri direct=${http.playbackUri.port == origin.port}');
    if (http.playbackUri.port == origin.port) {
      // mpv reads the origin itself: do the same two reads against it.
      expect(await read(http.playbackUri, 0, 20 * _mib), 20 * _mib);
      expect(await read(http.playbackUri, 120 * _mib, 20 * _mib), 20 * _mib);
    } else {
      expect(await read(http.playbackUri, 0, 20 * _mib), 20 * _mib);
      await http.seekHint(120 * _mib);
      expect(await read(http.playbackUri, 120 * _mib, 20 * _mib), 20 * _mib);
    }
    await http.dispose();
    note('after http: ${free()}');

    final tfile = await media('clip.bin', 320 * _mib);
    final t = await source
        .open(SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse(await magnet(tfile))))
        .timeout(const Duration(seconds: 90));
    expect(await read(t.playbackUri, 0, 20 * _mib), 20 * _mib);
    await t.seekHint(250 * _mib);
    expect(await read(t.playbackUri, 250 * _mib, 20 * _mib), 20 * _mib);
    note('torrent open: ${free()}');
    await t.dispose();
    note('after torrent: ${free()}');
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('disk full mid-play: recovery and reads continue', () async {
    if (scen != 'full') return;
    note('before: ${free()}');
    final tfile = await media('clip.bin', 700 * _mib);
    final t = await source
        .open(SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse(await magnet(tfile))))
        .timeout(const Duration(seconds: 90));
    var at = 0;
    Future<void> readNext(int mib) async {
      await read(t.playbackUri, at, mib * _mib).timeout(const Duration(seconds: 60));
      at += mib * _mib;
    }

    final alerts = source.nativeTorrentSession!.alerts.listen((a) {
      if (a.kind != 2 && a.kind != 7 && a.kind != 5) note('${DateTime.now().toIso8601String().substring(14, 23)} alert kind=${a.kind} code=${a.errorCode} ${a.message}');
    });
    addTearDown(alerts.cancel);
    final status = t.status.listen((s) => note('status ${s.state} ${s.failure?.code ?? ''}'));
    addTearDown(status.cancel);
    await readNext(60);
    note('read 60 MiB: ${free()}');
    // Fill the volume until ENOSPC.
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
    // Another app keeps taking every byte the cache frees for 8 s, so the
    // writes below really hit ENOSPC; then the user frees 300 MiB (a real
    // full disk cannot be cured by the cache alone).
    final grabber = Timer.periodic(const Duration(milliseconds: 10), (_) {
      try {
        fill.writeFromSync(Uint8List(2 * _mib));
        fill.flushSync();
      } on FileSystemException {
        // still full
      }
    });
    final watch = Timer.periodic(const Duration(seconds: 3), (_) => note('tick ${free()}'));
    addTearDown(watch.cancel);
    Timer(const Duration(seconds: 8), () {
      grabber.cancel();
      final size = fill.lengthSync();
      fill.truncateSync(size - 300 * _mib);
      fill.closeSync();
      note('user freed 300 MiB: ${free()}');
    });
    await readNext(40);
    note('read 40 MiB more after ENOSPC (prefetched): ${free()}');
    // Far beyond the prefetched window: new pieces must be written on a full disk.
    await t.seekHint(600 * _mib);
    at = 600 * _mib;
    await readNext(60);
    note('read 60 MiB at 600 MiB after ENOSPC: ${free()}');
    await readNext(30);
    note('read 30 MiB more: ${free()}');
    await t.dispose();
  }, timeout: const Timeout(Duration(minutes: 8)));
}
