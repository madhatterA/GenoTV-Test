import 'dart:async';
import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';
// ignore: implementation_imports
import 'package:transport/src/cache/http_playback_budget.dart';
// ignore: implementation_imports
import 'package:transport/src/server/hls_proxy.dart';

const _mib = 1024 * 1024;
const _gib = 1024 * _mib;

void main() {
  test('HttpPlaybackBudget generation fence revokes <= N and blocks stale reserves', () {
    final ledger = PlaybackLedger();
    final gen1 = HttpPlaybackBudget(
      ledger,
      totalRam: 4 * _gib,
      resident: () => 256 * _mib,
    );
    expect(gen1.generation, 1);
    gen1.beforeProbe();
    expect(ledger.promisedRam, HttpPlaybackBudget.flight);
    expect(HttpPlaybackBudget.activeCount(ledger), 1);

    // Revoking generation 1 closes gen1 and releases its promised bytes.
    final revoked = HttpPlaybackBudget.revokeThrough(ledger, gen1.generation);
    expect(revoked, 1);
    expect(gen1.isClosed, isTrue);
    expect(HttpPlaybackBudget.activeCount(ledger), 0);
    expect(ledger.promisedRam, 0);

    // Stale generation cannot resurrect or reserve again.
    expect(() => gen1.beforeProbe(), throwsStateError);
    expect(
      () => HttpPlaybackBudget(
        ledger,
        totalRam: 4 * _gib,
        resident: () => 256 * _mib,
        generation: 1,
      ),
      throwsStateError,
    );

    // Generation 2 reserves cleanly.
    final gen2 = HttpPlaybackBudget(
      ledger,
      totalRam: 4 * _gib,
      resident: () => 256 * _mib,
    );
    expect(gen2.generation, 2);
    gen2.beforeProbe();
    expect(ledger.promisedRam, HttpPlaybackBudget.flight);
    gen2.close();
    expect(ledger.promisedRam, 0);
  });

  test('HlsProxy revokeThrough aborts active socket and releases RAM lease immediately', () async {
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => origin.close(force: true));
    final segmentStarted = Completer<void>();
    origin.listen((req) async {
      if (req.uri.path == '/master.m3u8') {
        req.response
          ..statusCode = HttpStatus.ok
          ..write('#EXTM3U\n#EXTINF:1,\nseg.ts\n#EXT-X-ENDLIST\n');
        await req.response.close();
        return;
      }
      // Hold segment open like an active media stream.
      req.response
        ..statusCode = HttpStatus.ok
        ..contentLength = 1024 * 1024
        ..bufferOutput = false;
      req.response.add(List<int>.filled(4096, 1));
      await req.response.flush();
      if (!segmentStarted.isCompleted) segmentStarted.complete();
    });

    final ledger = PlaybackLedger();
    final proxy = await HlsProxy.start();
    addTearDown(proxy.close);

    final lease1 = ledger.open(PlaybackWriter.transport);
    lease1.reserve(
      PlaybackCapacity(
        sampledAt: ledger.now,
        volume: 'media',
        totalRam: 4 * _gib,
        rss: 256 * _mib,
        portableFallback: true,
      ),
      ram: 48 * _mib,
      minimumRam: HlsProxy.minimumRam,
    );
    final uri1 = proxy.register(
      SourceSpec(
        kind: SourceKind.hlsUrl,
        uri: Uri.parse('http://127.0.0.1:${origin.port}/master.m3u8'),
      ),
      const TransportOptions(),
      ram: 48 * _mib,
      release: lease1.close,
    );
    final gen1 = proxy.currentGeneration;
    expect(ledger.promisedRam, 48 * _mib);

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final playlistRes = await (await client.getUrl(uri1)).close();
    final playlist = await playlistRes
        .transform(const SystemEncoding().decoder)
        .join();
    final segUrl = playlist
        .split('\n')
        .firstWhere((line) => line.startsWith('http://'));
    final segResFuture = client.getUrl(Uri.parse(segUrl)).then((r) => r.close());
    segResFuture.ignore();
    await segmentStarted.future.timeout(const Duration(seconds: 2));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(proxy.activeSocketCount, 1);

    // Register generation 2 before revoking generation 1 to verify fence isolation.
    final lease2 = ledger.open(PlaybackWriter.transport);
    proxy.register(
      SourceSpec(
        kind: SourceKind.hlsUrl,
        uri: Uri.parse('http://127.0.0.1:${origin.port}/master.m3u8'),
      ),
      const TransportOptions(),
      ram: 16 * _mib,
      release: lease2.close,
    );

    final revoked = proxy.revokeThrough(gen1);
    expect(revoked, 1);
    // Generation 1 lease MUST be released deterministically even while segment socket was active.
    expect(ledger.promisedRam, 0);
    expect(proxy.activeRegistrationCount, 1);
    lease2.close();
    expect(proxy.revokeThrough(proxy.currentGeneration), 1);
    expect(proxy.activeRegistrationCount, 0);
  });

  test('rapid HLS -> HTTP -> HLS switching within 1 second never hits transport.memory.insufficient', () async {
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => origin.close(force: true));
    final payload = List<int>.filled(128 * 1024, 42);
    origin.listen((req) async {
      if (req.uri.path == '/master.m3u8') {
        req.response
          ..statusCode = HttpStatus.ok
          ..write('#EXTM3U\n#EXTINF:1,\nseg.ts\n#EXT-X-ENDLIST\n');
        await req.response.close();
        return;
      }
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range != null) {
        final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range)!;
        final start = int.parse(match.group(1)!);
        final end = match.group(2)!.isEmpty
            ? payload.length - 1
            : int.parse(match.group(2)!).clamp(start, payload.length - 1);
        req.response
          ..statusCode = HttpStatus.partialContent
          ..headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/${payload.length}',
          )
          ..contentLength = end - start + 1
          ..add(payload.sublist(start, end + 1));
        await req.response.close();
        return;
      }
      req.response
        ..statusCode = HttpStatus.ok
        ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..contentLength = payload.length
        ..add(payload);
      await req.response.close();
    });

    final cacheDir = await Directory.systemTemp.createTemp('gen-switch-');
    addTearDown(() async {
      if (await cacheDir.exists()) await cacheDir.delete(recursive: true);
    });
    final ledger = PlaybackLedger();
    final source = StreamSourceImpl(
      logger: MemoryLogger(),
      cacheDir: cacheDir,
      playbackGrants: ledger,
      residentBytes: () => 256 * _mib,
      measureDiskSpeed: false,
    );
    addTearDown(source.dispose);

    final hlsSpec = SourceSpec(
      kind: SourceKind.hlsUrl,
      uri: Uri.parse('http://127.0.0.1:${origin.port}/master.m3u8'),
    );
    final httpSpec = SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('http://127.0.0.1:${origin.port}/movie.mp4'),
    );

    final watch = Stopwatch()..start();
    for (final spec in [hlsSpec, httpSpec, hlsSpec, httpSpec]) {
      final handle = await source.open(
        spec,
        options: const TransportOptions(cacheLimitBytes: 0),
      );
      final hlsGen = HlsProxy.currentMaxGeneration;
      final httpGen = HttpPlaybackBudget.currentGeneration(ledger);
      await handle.dispose();
      if (httpGen > 0) HttpPlaybackBudget.revokeThrough(ledger, httpGen);
      if (hlsGen > 0) HlsProxy.revokeAllThrough(hlsGen);
      expect(ledger.promisedRam, 0);
    }
    watch.stop();
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
  });
}
