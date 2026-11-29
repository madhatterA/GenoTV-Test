import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'harness/native_fixture.dart';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';

void main() {
  test(
    'the external client can start after the fixture verifier completes',
    () async {
      final fixture = await startNativeFixture([
        'tool/libtorrent_magnet_fixture.py',
        '--serve',
      ]);
      final clock = Stopwatch()..start();
      void checkpoint(String stage) =>
          printOnFailure('${clock.elapsedMilliseconds}ms $stage');
      final magnet = Completer<String>();
      final verified = Completer<int?>();
      final output = fixture.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            printOnFailure(line);
            if (line.startsWith('magnet=') && !magnet.isCompleted) {
              magnet.complete(line.substring(7));
            }
            if (line.startsWith('magnet fixture passed:') &&
                !verified.isCompleted) {
              verified.complete(null);
            }
          });
      final errors = fixture.stderr
          .transform(utf8.decoder)
          .listen(printOnFailure);
      unawaited(
        fixture.exitCode.then((code) {
          if (!verified.isCompleted) {
            verified.complete(code);
          }
        }),
      );
      final cache = await Directory.systemTemp.createTemp(
        'late-magnet-client-',
      );
      addTearDown(() async {
        if (await cache.exists()) await cache.delete(recursive: true);
      });
      final first = StreamSourceImpl(
        logger: _QuietLogger(),
        cacheDir: Directory('${cache.path}/first'),
      );
      addTearDown(first.dispose);
      final late = StreamSourceImpl(
        logger: _QuietLogger(),
        cacheDir: Directory('${cache.path}/late'),
      );
      addTearDown(late.dispose);
      try {
        checkpoint('first open begin');
        final spec = SourceSpec(
          kind: SourceKind.torrentMagnet,
          uri: Uri.parse(
            await magnet.future.timeout(const Duration(seconds: 30)),
          ),
        );
        final warm = await first
            .open(spec)
            .timeout(const Duration(seconds: 35));
        checkpoint('first open end');
        expect(
          await _range(warm.playbackUri, 0, 4095),
          orderedEquals(List<int>.generate(4096, (i) => i % 251)),
        );
        checkpoint('first range end; verifier wait');
        expect(
          await verified.future.timeout(const Duration(seconds: 60)),
          isNull,
          reason: 'fixture exited before verification',
        );
        checkpoint('verifier complete; first dispose begin');
        await first.dispose();
        checkpoint('first dispose end; late open begin');
        final handle = await late
            .open(spec)
            .timeout(const Duration(seconds: 35));
        checkpoint('late open end');
        expect(
          await _range(handle.playbackUri, 0, 4095),
          orderedEquals(List<int>.generate(4096, (i) => i % 251)),
        );
        checkpoint('late range end');
      } finally {
        checkpoint('cleanup begin');
        await first.dispose();
        await late.dispose();
        await output.cancel();
        fixture.kill(ProcessSignal.sigterm);
        await fixture.exitCode;
        await errors.cancel();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
  test('production StreamSource opens the legal local magnet and serves exact seeks', () async {
    final fixture = await startNativeFixture(<String>[
      'tool/libtorrent_magnet_fixture.py',
      '--serve',
    ], workingDirectory: Directory.current.path);
    final lines = fixture.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    String? magnet;
    final ready = Completer<void>();
    final output = <String>[];
    final subscription = lines.listen((line) {
      output.add(line);
      if (line.startsWith('magnet=')) {
        magnet = line.substring('magnet='.length);
        if (!ready.isCompleted) ready.complete();
      }
    });
    final errors = fixture.stderr.transform(utf8.decoder).listen(output.add);
    final cache = await Directory.systemTemp.createTemp(
      'transport-torrent-e2e-',
    );
    addTearDown(() async {
      if (await cache.exists()) await cache.delete(recursive: true);
    });
    final source = StreamSourceImpl(logger: _QuietLogger(), cacheDir: cache);
    addTearDown(source.dispose);
    try {
      await ready.future.timeout(const Duration(seconds: 30));
      final handle = await source
          .open(
            SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse(magnet!)),
          )
          .timeout(const Duration(seconds: 35));
      try {
        final first = await _range(handle.playbackUri, 0, 4095);
        expect(first, hasLength(4096));
        expect(first, orderedEquals(List<int>.generate(4096, (i) => i % 251)));
        await handle.seekHint(24 * 1024 * 1024);
        final second = await _range(
          handle.playbackUri,
          24 * 1024 * 1024,
          24 * 1024 * 1024 + 4095,
        );
        expect(
          second,
          orderedEquals(
            List<int>.generate(4096, (i) => (i + 24 * 1024 * 1024) % 251),
          ),
        );
        // Live counters straight from libtorrent (shim transport_lt_torrent_stats).
        final stats = await (handle as TransportStatsProvider).readStats();
        final torrent = stats.torrent!;
        expect(torrent.infoHash, hasLength(40));
        expect(torrent.piecesTotal, greaterThan(0));
        expect(torrent.piecesHave, inInclusiveRange(1, torrent.piecesTotal));
        expect(torrent.pieceSize, greaterThan(0));
        expect(torrent.seeds, greaterThanOrEqualTo(0));
        expect(torrent.uploadBytesPerSecond, greaterThanOrEqualTo(0));
        expect(stats.totalBytes, greaterThan(0));
        expect(stats.downloadedBytes, greaterThan(0));
      } finally {
        await handle.dispose();
      }
      await source.dispose();
    } finally {
      await source.dispose();
      await subscription.cancel();
      await errors.cancel();
      fixture.kill(ProcessSignal.sigterm);
      await fixture.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          fixture.kill(ProcessSignal.sigkill);
          return -9;
        },
      );
    }
  }, timeout: const Timeout(Duration(minutes: 4)));
}

Future<List<int>> _range(Uri uri, int start, int end) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(uri);
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
    final response = await request.close();
    expect(response.statusCode, HttpStatus.partialContent);
    return await response.fold<List<int>>(
      <int>[],
      (all, chunk) => all..addAll(chunk),
    );
  } finally {
    client.close(force: true);
  }
}

final class _QuietLogger implements AppLogger {
  @override
  void debug(String message, {Object? data}) {}
  @override
  void info(String message, {Object? data}) {}
  @override
  void warn(String message, {Object? error, StackTrace? stack}) {}
  @override
  void error(String message, {required Object error, StackTrace? stack}) {}
  @override
  AppLogger scoped(String name) => this;
}
