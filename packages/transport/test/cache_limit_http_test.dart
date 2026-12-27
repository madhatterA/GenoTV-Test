import 'dart:io';
import 'dart:typed_data';

import 'package:contracts/fakes/fake_repositories.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';

const _mib = 1024 * 1024;
const _total = 32 * _mib;
const _limit = 12 * _mib;

Uint8List _bytes(int start, int count) {
  final out = Uint8List(count);
  for (var i = 0; i < count; i++) {
    final at = start + i;
    out[i] = (at * 31 + (at >> 8)) & 0xff;
  }
  return out;
}

void main() {
  test(
    'HTTP stream stays under the cache limit and re-fetches evicted data',
    () async {
      final cache = await Directory.systemTemp.createTemp('cache-limit-http-');
      addTearDown(() => cache.delete(recursive: true));
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      origin.listen((req) async {
        final m = RegExp(r'bytes=(\d+)-(\d*)')
            .firstMatch(req.headers.value('range') ?? '');
        final start = m == null ? 0 : int.parse(m[1]!);
        final end = m == null || m[2]!.isEmpty ? _total - 1 : int.parse(m[2]!);
        req.response.headers.set('accept-ranges', 'bytes');
        if (m != null) {
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(
            'content-range',
            'bytes $start-$end/$_total',
          );
        }
        req.response.contentLength = end - start + 1;
        if (req.method != 'HEAD') {
          try {
            for (var at = start; at <= end; at += _mib) {
              final n = (end - at + 1).clamp(0, _mib);
              req.response.add(_bytes(at, n));
              await req.response.flush();
            }
          } on Object {
            // client closed mid-range (seek)
          }
        }
        await req.response.close().catchError((Object _) => req.response);
      });
      final fs = FsNative();
      final source = StreamSourceImpl(exactCacheLimit: true, measureDiskSpeed: false, logger: MemoryLogger(), cacheDir: cache);
      addTearDown(source.dispose);
      final handle = await source.open(
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('http://127.0.0.1:${origin.port}/m.bin'),
        ),
        options: TransportOptions(cacheLimitBytes: _limit),
      );
      int onDisk() => cache.listSync().whereType<File>().fold(
        0,
        (sum, f) => sum + fs.allocatedBytes(f.path),
      );
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      Future<int> read(int from, int to, {required bool sampleDisk}) async {
        final req = await client.getUrl(handle.playbackUri);
        req.headers.set('range', 'bytes=$from-$to');
        final res = await req.close();
        var at = from;
        var peak = 0;
        await for (final chunk in res) {
          expect(chunk, _bytes(at, chunk.length), reason: 'bytes at $at');
          at += chunk.length;
          if (sampleDisk && at % _mib < chunk.length) {
            final used = onDisk();
            if (used > peak) peak = used;
          }
        }
        expect(at, to + 1);
        return peak;
      }

      final peak = await read(0, _total - 1, sampleDisk: true);
      expect(peak, lessThanOrEqualTo(_limit + 12 * _mib));
      expect(
        peak,
        lessThan(_total),
        reason: 'eviction/pause kept data off disk',
      );
      final evicted = fs.allocatedBytes(
        cache.listSync().whereType<File>().first.path,
        offset: 3 * _mib,
        length: 2 * _mib,
      );
      expect(evicted, 0);
      expect(
        cache.listSync().whereType<File>().any(
          (f) => f.path.endsWith('.evicted'),
        ),
        isTrue,
        reason: 'crash recovery is marked before punching',
      );
      await handle.seekHint(3 * _mib);
      await read(3 * _mib, 5 * _mib - 1, sampleDisk: false);
      await handle.dispose();
      await source.dispose();
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test(
    'distinct-size mirrors under shared cacheKey keep separate partial caches with zero drop warnings',
    () async {
      final cache = await Directory.systemTemp.createTemp('cache-multi-size-');
      addTearDown(() => cache.delete(recursive: true));
      final state = FakeTransportStateRepository();
      final log = MemoryLogger();
      const sizeA = 4 * _mib;
      const sizeB = 6 * _mib;
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      origin.listen((req) async {
        final total = req.uri.path.contains('mirrorB') ? sizeB : sizeA;
        final m = RegExp(r'bytes=(\d+)-(\d*)')
            .firstMatch(req.headers.value('range') ?? '');
        final start = m == null ? 0 : int.parse(m[1]!);
        final end = m == null || m[2]!.isEmpty ? total - 1 : int.parse(m[2]!);
        req.response.headers
          ..set('accept-ranges', 'bytes')
          ..set('etag', total == sizeB ? '"etag-b"' : '"etag-a"');
        if (m != null) {
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(
            'content-range',
            'bytes $start-$end/$total',
          );
        }
        req.response.contentLength = end - start + 1;
        if (req.method != 'HEAD') {
          req.response.add(_bytes(start, end - start + 1));
        }
        await req.response.close().catchError((Object _) => req.response);
      });

      final source = StreamSourceImpl(
        exactCacheLimit: true,
        measureDiskSpeed: false,
        logger: log,
        cacheDir: cache,
        state: state,
      );
      addTearDown(source.dispose);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      Future<void> openAndRead(SourceSpec spec) async {
        final handle = await source.open(
          spec,
          options: const TransportOptions(cacheLimitBytes: 32 * _mib),
        );
        final req = await client.getUrl(handle.playbackUri);
        req.headers.set('range', 'bytes=0-${512 * 1024 - 1}');
        final res = await req.close();
        final got = await res.fold<List<int>>(<int>[], (a, c) => a..addAll(c));
        expect(got, _bytes(0, 512 * 1024));
        await handle.dispose();
      }

      // Open mirror A (4 MiB) with rotating signed query token -> shares 1 record.
      await openAndRead(
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('http://127.0.0.1:${origin.port}/mirrorA.mkv?sig=1'),
          cacheKey: 'prov|ep1|720p',
          expectedBytes: sizeA,
        ),
      );
      await openAndRead(
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('http://127.0.0.1:${origin.port}/mirrorA.mkv?sig=2'),
          cacheKey: 'prov|ep1|720p',
          expectedBytes: sizeA,
        ),
      );
      final afterA = await state.all();
      expect(afterA, hasLength(1));
      final pathA = afterA.single.filePath!;
      expect(File(pathA).existsSync(), isTrue);

      // Switch to mirror B (6 MiB) sharing the same base cacheKey -> keeps A and stores B separately.
      await openAndRead(
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('http://127.0.0.1:${origin.port}/mirrorB.mkv?sig=3'),
          cacheKey: 'prov|ep1|720p',
          expectedBytes: sizeB,
        ),
      );
      final afterB = await state.all();
      expect(afterB, hasLength(2));
      expect(File(pathA).existsSync(), isTrue);
      expect(
        afterB.map((r) => r.totalBytes).toSet(),
        equals({sizeA, sizeB}),
      );
      expect(
        log.records.where((r) => r.message.contains('partial is dropped')),
        isEmpty,
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );
}
