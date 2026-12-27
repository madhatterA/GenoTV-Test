import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'harness/native_fixture.dart';

import 'harness/guarded_async.dart';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';

/// Regression (owner, Runner YTS MP4): head read, then the tail (moov at the
/// end), then the middle, with the status polled all along. A healthy stream
/// must never report stalled/failed, and building a status must not trip the
/// "failure iff failed/stalled" assertion.
void main() {
  test(
    'F6d startup policy keeps leading pieces 0..2 strictly above tail until EOF is read',
    () {
      // Matches YTS 1080p 1.8 GB torrent shape (~1.92 MiB piece size, 1025 pieces).
      const pieceLength = 1927168;
      const fileLength = 1973302432;
      final mapper = PieceMapper(
        pieceLength: pieceLength,
        fileOffsetInTorrent: 0,
        fileLength: fileLength,
      );
      final ops = PieceScheduler.planContainerHeaders(
        mapper: mapper,
        available: RangeSet.empty(),
        tailBytes: 2 * 1024 * 1024,
      );
      final head = ops.where((o) => o.piece <= 2).toList();
      final tail = ops.where((o) => o.piece > 2).toList();
      expect(head.map((o) => o.piece).toList(), [0, 1, 2]);
      expect(head.every((o) => o.priority == 7), isTrue);
      expect(head.map((o) => o.deadlineMs).toList(), [0, 50, 100]);
      expect(tail, isNotEmpty);
      expect(tail.every((o) => o.priority == 6), isTrue);
      expect(
        tail.every((o) => o.deadlineMs != null && o.deadlineMs! >= 1500),
        isTrue,
      );
    },
  );

  test('mpv-like head/tail/middle reads never report a stall', () async {
    final fixture = await startNativeFixture(<String>[
      'tool/libtorrent_magnet_fixture.py',
      '--serve',
    ], workingDirectory: Directory.current.path);
    String? magnet;
    final ready = Completer<void>();
    final out = fixture.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          if (line.startsWith('magnet=')) {
            magnet = line.substring('magnet='.length);
            if (!ready.isCompleted) ready.complete();
          }
        });
    final err = fixture.stderr.drain<void>();
    final cache = await Directory.systemTemp.createTemp('transport-tail-');
    addTearDown(() async {
      if (await cache.exists()) await cache.delete(recursive: true);
    });
    final source = StreamSourceImpl(logger: _QuietLogger(), cacheDir: cache);
    addTearDown(source.dispose);
    final errors = <Object>[];
    final clock = Stopwatch()..start();
    void checkpoint(String stage) =>
        printOnFailure('${clock.elapsedMilliseconds}ms $stage');
    try {
      await captureAsyncErrors(
        () async {
          checkpoint('fixture ready wait');
          await ready.future.timeout(const Duration(seconds: 30));
          checkpoint('fixture ready');
          final handle = await source
              .open(
                SourceSpec(
                  kind: SourceKind.torrentMagnet,
                  uri: Uri.parse(magnet!),
                ),
              )
              .timeout(const Duration(seconds: 35));
          checkpoint('handle opened');
          final bad = <SourceStatus>[];
          final sub = handle.status.listen((s) {
            if (s.state == SourceState.stalled ||
                s.state == SourceState.failed) {
              bad.add(s);
            }
          });
          const size = 32 * 1024 * 1024;
          // Open-ended head read left idle past the stall threshold.
          final client = HttpClient();
          final headReq = await client.getUrl(handle.playbackUri);
          headReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
          checkpoint('head headers wait');
          final headRes = await headReq.close();
          checkpoint('head headers received');
          final headSub = headRes.listen((_) {})..pause();
          final tail = await _range(handle.playbackUri, size - 4096, size - 1);
          checkpoint('tail complete');
          expect(tail, hasLength(4096));
          checkpoint('middle seek begin');
          await handle.seekHint(size ~/ 2);
          checkpoint('middle seek end');
          final mid = await _range(
            handle.playbackUri,
            size ~/ 2,
            size ~/ 2 + 4095,
          );
          checkpoint('middle complete');
          expect(mid, hasLength(4096));
          await Future<void>.delayed(
            torrentStallThreshold + const Duration(seconds: 2),
          );
          expect(
            bad,
            isEmpty,
            reason: bad.map((s) => '${s.state} ${s.failure}').join(', '),
          );
          checkpoint('head cancel begin');
          await headSub.cancel();
          checkpoint('head cancel end');
          client.close(force: true);
          await sub.cancel();
          checkpoint('handle dispose begin');
          await handle.dispose();
          checkpoint('handle dispose end');
        },
        (e, s) {
          errors.add(e);
          printOnFailure('guarded error: $e\n$s');
        },
      );
      expect(errors, isEmpty);
    } finally {
      checkpoint('source dispose begin');
      await source.dispose();
      checkpoint('source dispose end');
      await out.cancel();
      checkpoint('fixture terminate');
      fixture.kill(ProcessSignal.sigterm);
      await err;
      checkpoint('fixture stderr drained');
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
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
