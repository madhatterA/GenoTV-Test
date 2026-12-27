import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/server/hls_proxy.dart';
import 'package:transport/transport.dart';

void main() {
  test(
    'RangeServer transparently rebinds after listening socket closes and serves bytes',
    () async {
      final log = MemoryLogger();
      final server = await RangeServer.start(logger: log);
      addTearDown(server.close);

      final initialPort = server.port;
      expect(
        log.records.any(
          (r) =>
              r.scope.contains('transport.server') &&
              r.message == 'transport.server bound' &&
              (r.data as Map?)?['kind'] == 'range' &&
              (r.data as Map?)?['port'] == initialPort &&
              (r.data as Map?)?['reason'] == 'initial',
        ),
        isTrue,
      );

      final payload = Uint8List.fromList(List<int>.generate(4096, (i) => i & 0xff));
      final source = FakeSparseSource(
        payload,
        available: [ByteRange(0, payload.length - 1)],
      );
      await server.closeSocketForTesting();

      await server.ensureListening(reason: 'resume_rebind');
      final reboundPort = server.port;
      expect(
        log.records.any(
          (r) =>
              r.scope.contains('transport.server') &&
              r.message == 'transport.server rebound' &&
              (r.data as Map?)?['kind'] == 'range' &&
              (r.data as Map?)?['previousPort'] == initialPort &&
              (r.data as Map?)?['port'] == reboundPort &&
              (r.data as Map?)?['reason'] == 'resume_rebind',
        ),
        isTrue,
      );

      final uri = server.register(source, filename: 'video.mp4');
      expect(uri.port, reboundPort);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.getUrl(uri);
      req.headers.set('range', 'bytes=0-1023');
      final res = await req.close();
      expect(res.statusCode, HttpStatus.partialContent);
      final body = await res.fold<List<int>>(<int>[], (acc, c) => acc..addAll(c));
      expect(body, payload.sublist(0, 1024));
    },
  );

  test(
    'HlsProxy transparently rebinds after listening socket closes and serves playlists',
    () async {
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      origin.listen((req) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        req.response.write('#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-ENDLIST\n');
        await req.response.close();
      });

      final log = MemoryLogger();
      final proxy = await HlsProxy.start(logger: log);
      addTearDown(proxy.close);

      final initialPort = proxy.port;
      await proxy.closeSocketForTesting();
      await proxy.ensureListening(reason: 'resume_rebind');
      final reboundPort = proxy.port;

      expect(
        log.records.any(
          (r) =>
              r.scope.contains('transport.server') &&
              r.message == 'transport.server rebound' &&
              (r.data as Map?)?['kind'] == 'hls' &&
              (r.data as Map?)?['previousPort'] == initialPort &&
              (r.data as Map?)?['port'] == reboundPort &&
              (r.data as Map?)?['reason'] == 'resume_rebind',
        ),
        isTrue,
      );

      final uri = proxy.register(
        SourceSpec(
          kind: SourceKind.hlsUrl,
          uri: Uri.parse('http://127.0.0.1:${origin.port}/index.m3u8'),
        ),
        const TransportOptions(),
      );
      expect(uri.port, reboundPort);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.getUrl(uri);
      final res = await req.close();
      expect(res.statusCode, HttpStatus.ok);
      final text = await utf8.decodeStream(res);
      expect(text, contains('#EXTM3U'));
    },
  );

  test(
    'HLS proxy reservation leaves room for EngineCacheProfile even under pressure',
    () async {
      const mib = 1024 * 1024;
      final cache = await Directory.systemTemp.createTemp('hls-budget-');
      addTearDown(() => cache.delete(recursive: true));

      final ledger = PlaybackLedger();
      // Drop capacityStep to 1 (32 MiB ceiling), matching Apple TV post-sleep pressure.
      ledger.reportPressure(MemoryPressureLevel.warning);
      ledger.reportPressure(MemoryPressureLevel.warning);
      expect(ledger.capacityStep, 1);

      final source = StreamSourceImpl(
        logger: MemoryLogger(),
        cacheDir: cache,
        measureDiskSpeed: false,
        playbackGrants: ledger,
        residentBytes: () => 190 * mib,
      );
      addTearDown(source.dispose);

      final handle = await source.open(
        SourceSpec(
          kind: SourceKind.hlsUrl,
          uri: Uri.parse('http://127.0.0.1:9/index.m3u8'),
        ),
      );
      // HLS proxy took at most 24 MiB out of 32 MiB, leaving >= 8 MiB for engine.
      expect(ledger.promisedRam, lessThanOrEqualTo(24 * mib));
      final engineLease = ledger.open(PlaybackWriter.engine);
      final sample = PlaybackCapacity(
        sampledAt: ledger.now,
        volume: 'media',
        portableFallback: true,
        totalRam: 4 * 1024 * mib,
        rss: 190 * mib,
        pressure: ledger.activePressureCap,
        ceiling: ledger.ceilingFor(150 * mib),
      );
      final engineGrant = engineLease.reserve(
        sample,
        ram: sample.ramAllowance(ledger.promisedRam),
        minimumRam: 1 * mib,
      );
      expect(engineGrant.ram, greaterThanOrEqualTo(8 * mib));

      engineLease.close();
      await handle.dispose();
      expect(ledger.promisedRam, 0);
    },
  );
}
