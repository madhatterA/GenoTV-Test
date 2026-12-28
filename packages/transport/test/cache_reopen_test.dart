import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:contracts/fakes/fake_repositories.dart';
import 'package:core/core.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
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

void main() {
  late Directory root;
  late Directory cache1;
  late Directory cache2;
  late HttpServer origin;
  late FakeTransportStateRepository state1;
  late FakeTransportStateRepository state2;
  late HttpClient client;
  var total = 20 * _mib;
  var etag = '"a"';
  var headDelay = Duration.zero;
  // (start, length) of every origin request that asked for more than a probe byte.
  final bigRequests = <(int, int)>[];

  SourceSpec spec() => SourceSpec(
    kind: SourceKind.httpUrl,
    uri: Uri.parse('http://127.0.0.1:${origin.port}/movie.bin'),
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('cache-reopen-');
    cache1 = await Directory('${root.path}/one').create();
    cache2 = await Directory('${root.path}/two').create();
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    state1 = FakeTransportStateRepository();
    state2 = FakeTransportStateRepository();
    client = HttpClient();
    total = 20 * _mib;
    etag = '"a"';
    headDelay = Duration.zero;
    bigRequests.clear();
    origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin.listen((req) async {
      final m = RegExp(
        r'bytes=(\d+)-(\d*)',
      ).firstMatch(req.headers.value('range') ?? '');
      final start = m == null ? 0 : int.parse(m[1]!);
      final end = m == null || m[2]!.isEmpty
          ? total - 1
          : int.parse(m[2]!).clamp(0, total - 1);
      if (req.method == 'HEAD') await Future<void>.delayed(headDelay);
      // The probe sends HEAD/GET without a range or bytes=0- and hangs up after the headers.
      if (end - start > 0 && (m == null ? false : !(start == 0 && m[2]!.isEmpty))) bigRequests.add((start, end - start + 1));
      req.response.headers
        ..set('accept-ranges', 'bytes')
        ..set('etag', etag);
      if (m != null) {
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set('content-range', 'bytes $start-$end/$total');
      }
      req.response.contentLength = end - start + 1;
      if (req.method != 'HEAD') {
        try {
          for (var at = start; at <= end; at += _mib) {
            req.response.add(_bytes(at, (end - at + 1).clamp(0, _mib)));
            await req.response.flush();
            // Slow enough that the app is "killed" part way.
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        } on Object {
          // client closed mid-range
        }
      }
      await req.response.close().catchError((Object _) => req.response);
    });
  });

  tearDown(() async {
    client.close(force: true);
    await origin.close(force: true);
  });

  /// Opens in cache1, waits until at least 8 MiB of coverage is saved, then copies the files and the record
  /// to cache2 without any clean close: what a killed app leaves behind. Returns the first covered range end.
  Future<int> kill() async {
    final source = StreamSourceImpl(exactCacheLimit: true, measureDiskSpeed: false, 
      logger: MemoryLogger(),
      cacheDir: cache1,
      state: state1,
    );
    final handle = await source.open(
      spec(),
      options: const TransportOptions(cacheLimitBytes: 64 * _mib),
    );
    final req = await client.getUrl(handle.playbackUri);
    req.headers.set('range', 'bytes=0-${_mib - 1}');
    await (await req.close()).drain<void>();
    final partial = cache1.listSync().whereType<File>().firstWhere(
      (f) => f.path.endsWith('.partial'),
    );
    final control = File('${partial.path}.aria2');
    var prefix = 0;
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (prefix < 8 * _mib) {
      expect(DateTime.now().isBefore(deadline), isTrue, reason: 'no coverage');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (!control.existsSync()) continue;
      try {
        final ranges =
            (jsonDecode(control.readAsStringSync())
                    as Map<String, dynamic>)['ranges']
                as List;
        if (ranges.isNotEmpty && ranges.first[0] == 0) {
          prefix = (ranges.first[1] as int) + 1;
        }
      } on FormatException {
        // caught mid-write
      }
    }
    final name = partial.uri.pathSegments.last;
    final copy = File('${cache2.path}/$name');
    await partial.copy(copy.path);
    final srcBlocks = Directory('${partial.path}.blocks');
    if (await srcBlocks.exists()) {
      final dstBlocks = Directory('${copy.path}.blocks');
      await dstBlocks.create(recursive: true);
      await for (final entry in srcBlocks.list()) {
        if (entry is File) {
          final bName = entry.uri.pathSegments.last;
          await entry.copy('${dstBlocks.path}/$bName');
        }
      }
    }
    // The kill came when only the first 8 MiB were saved as covered.
    prefix = 8 * _mib;
    await File('${copy.path}.aria2').writeAsString(
      jsonEncode({
        'total': total,
        'ranges': [
          [0, prefix - 1],
        ],
      }),
    );
    expect(File('${partial.path}.evicted').existsSync(), isFalse);
    final record = (await state1.all()).single;
    await state2.upsert(
      DownloadRecord(
        sourceKey: record.sourceKey,
        kind: record.kind,
        filePath: copy.path,
        totalBytes: record.totalBytes,
        validator: record.validator,
        lastUsedAt: record.lastUsedAt,
      ),
    );
    await handle.dispose();
    await source.dispose();
    return prefix;
  }

  Future<String> readAll(StreamSourceImpl source, int length) async {
    final handle = await source.open(
      spec(),
      options: const TransportOptions(cacheLimitBytes: 64 * _mib),
    );
    final req = await client.getUrl(handle.playbackUri);
    req.headers.set('range', 'bytes=0-${length - 1}');
    final digest = (await sha256.bind(await req.close()).first).toString();
    await handle.dispose();
    return digest;
  }

  String sha(int length) => sha256.convert(_bytes(0, length)).toString();

  test('a killed app reopens its cache and does not download it again', () async {
    final prefix = await kill();
    bigRequests.clear();
    final source = StreamSourceImpl(exactCacheLimit: true, measureDiskSpeed: false, 
      logger: MemoryLogger(),
      cacheDir: cache2,
      state: state2,
    );
    addTearDown(source.dispose);
    expect(await readAll(source, total), sha(total));
    expect(
      bigRequests.where((r) => r.$1 < prefix),
      isEmpty,
      reason: 'bytes below $prefix were on disk; requests: $bigRequests',
    );
    await source.dispose();
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('a different validator with the same size keeps the cache', () async {
    final prefix = await kill();
    etag = '"other-edge"';
    bigRequests.clear();
    final source = StreamSourceImpl(exactCacheLimit: true, measureDiskSpeed: false, 
      logger: MemoryLogger(),
      cacheDir: cache2,
      state: state2,
    );
    addTearDown(source.dispose);
    expect(await readAll(source, total), sha(total));
    expect(bigRequests.where((r) => r.$1 < prefix), isEmpty);
    await source.dispose();
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('a different validator and size discards the partial and downloads fresh', () async {
    await kill();
    etag = '"new-file"';
    total = 12 * _mib;
    bigRequests.clear();
    final source = StreamSourceImpl(exactCacheLimit: true, measureDiskSpeed: false, 
      logger: MemoryLogger(),
      cacheDir: cache2,
      state: state2,
    );
    addTearDown(source.dispose);
    expect(await readAll(source, total), sha(total));
    expect((await state2.all()).single.totalBytes, total);
    await source.dispose();
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('two signed URLs with the same cacheKey share one record and one file', () async {
    SourceSpec signed(String sig) => SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('http://127.0.0.1:${origin.port}/movie.bin?sig=$sig'),
      cacheKey: 'prov|tt1|-|720p',
    );
    final source = StreamSourceImpl(exactCacheLimit: true, measureDiskSpeed: false, 
      logger: MemoryLogger(),
      cacheDir: cache1,
      state: state1,
    );
    addTearDown(source.dispose);
    const options = TransportOptions(cacheLimitBytes: 64 * _mib);
    for (final sig in ['1', '2']) {
      final handle = await source.open(signed(sig), options: options);
      final req = await client.getUrl(handle.playbackUri);
      req.headers.set('range', 'bytes=0-${_mib - 1}');
      final res = await req.close();
      await res.drain<void>();
      await handle.dispose();
    }
    final records = await state1.all();
    expect(records, hasLength(1));
    expect(
      cache1.listSync().whereType<File>().where((f) => f.path.endsWith('.partial')),
      hasLength(1),
    );
    await source.dispose();
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a stored size starts the stream without waiting for the probe; a changed size is saved for the next open', () async {
    await kill();
    headDelay = const Duration(seconds: 3);
    total = 12 * _mib;
    final logger = MemoryLogger();
    final source = StreamSourceImpl(exactCacheLimit: true, measureDiskSpeed: false, logger: logger, cacheDir: cache2, state: state2);
    addTearDown(source.dispose);
    final clock = Stopwatch()..start();
    final handle = await source.open(
      spec(),
      options: const TransportOptions(cacheLimitBytes: 64 * _mib),
    );
    expect(clock.elapsedMilliseconds, lessThan(2000));
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!logger.records.any((r) => r.message.contains('differs from the origin'))) {
      expect(DateTime.now().isBefore(deadline), isTrue, reason: 'no size warning');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    await handle.dispose();
    await source.dispose();
    expect((await state2.all()).single.totalBytes, 12 * _mib);
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('cachedBytes reads the saved coverage of a stored stream', () async {
    final prefix = await kill();
    final source = StreamSourceImpl(exactCacheLimit: true, measureDiskSpeed: false, logger: MemoryLogger(), cacheDir: cache2, state: state2);
    addTearDown(source.dispose);
    final key = (await state2.all()).single.sourceKey;
    final bytes = await source.cachedBytes(key);
    expect(bytes.have, prefix);
    expect(bytes.total, 20 * _mib);
    expect((await source.cachedBytes('httpUrl|unknown|')).have, 0);
    await source.dispose();
  }, timeout: const Timeout(Duration(seconds: 60)));
}
