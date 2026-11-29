import 'dart:async';
import 'dart:io';

import 'harness/guarded_async.dart';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/http/http_sparse_source.dart';
import 'package:transport/src/server/fake_sparse_source.dart';
import 'package:transport/src/server/sparse_source.dart';
import 'package:transport/src/server/range_server.dart';

const _mib = 1024 * 1024;

Future<List<int>> _get(Uri uri, String range) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(uri);
    request.headers.set(HttpHeaders.rangeHeader, range);
    final response = await request.close();
    return await response.expand((c) => c).toList();
  } finally {
    client.close(force: true);
  }
}

/// Emits slowly so the response is still mid-body when the client leaves.
class _SlowSource extends FakeSparseSource {
  _SlowSource(super.bytes);
  @override
  Stream<List<int>> read(ByteRange range) async* {
    await for (final chunk in super.read(range)) {
      yield chunk;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }
}

void main() {
  test('range server waits ten minutes for slow sources', () {
    expect(rangeWaitTimeout, const Duration(minutes: 10));
  });

  test(
    'client dropping the socket mid-body is logged, not an unhandled error',
    () async {
      final errors = <Object>[];
      final logger = MemoryLogger();
      await captureAsyncErrors(() async {
        final server = await RangeServer.start(logger: logger);
        final big = _SlowSource(List<int>.filled(32 * _mib, 7));
        final small = FakeSparseSource(List<int>.generate(64, (i) => i));
        final bigUri = server.register(big);
        final smallUri = server.register(small);
        final socket = await Socket.connect(bigUri.host, bigUri.port);
        socket.write(
          'GET ${bigUri.path} HTTP/1.1\r\nHost: x\r\nRange: bytes=0-\r\n\r\n',
        );
        final got = Completer<void>();
        socket.listen((_) {
          if (!got.isCompleted) got.complete();
        }, onError: (_) {});
        await got.future;
        socket.destroy();
        await Future<void>.delayed(const Duration(milliseconds: 500));
        expect(
          await _get(smallUri, 'bytes=0-9'),
          List<int>.generate(10, (i) => i),
        );
        await server.close();
      }, (e, s) => errors.add(e));
      expect(errors, isEmpty);
      expect(
        logger.records.any(
          (r) => r.level == LogLevel.info && r.message.contains('disconnected'),
        ),
        isTrue,
      );
      expect(logger.records.where((r) => r.level == LogLevel.error), isEmpty);
    },
  );

  test('disposing the source while a response waits ends it cleanly', () async {
    final errors = <Object>[];
    final logger = MemoryLogger();
    await captureAsyncErrors(() async {
      final server = await RangeServer.start(logger: logger);
      final source = FakeSparseSource(
        List<int>.filled(8 * _mib, 1),
        available: const [ByteRange(0, 4 * _mib - 1)],
      );
      final uri = server.register(source);
      final other = server.register(
        FakeSparseSource(List<int>.generate(64, (i) => i)),
      );
      final pending = _get(
        uri,
        'bytes=0-',
      ).then<Object?>((_) => null, onError: (Object e) => e);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await source.dispose();
      await pending;
      expect(await _get(other, 'bytes=0-9'), List<int>.generate(10, (i) => i));
      await server.close();
    }, (e, s) => errors.add(e));
    expect(errors, isEmpty);
    expect(
      logger.records.any(
        (r) => r.level == LogLevel.info && r.message.contains('disposed'),
      ),
      isTrue,
    );
    expect(logger.records.where((r) => r.level == LogLevel.error), isEmpty);
  });

  test('a far seek ends the read parked at the old position', () async {
    final dir = await Directory.systemTemp.createTemp('http-sparse-seek-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final source = HttpSparseSource(
      file: File('${dir.path}/x.partial'),
      totalBytes: 500 * 1024 * 1024,
    );
    addTearDown(source.dispose);
    final ended = expectLater(
      source.waitFor(const ByteRange(0, 9)),
      throwsA(isA<SparseSourceSuperseded>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await source.seekHint(300 * 1024 * 1024);
    await ended;
    // The reconnect at the refused read's offset passes once (ffmpeg's reconnect); another far-behind
    // offset is still refused.
    var reconnectDone = false;
    final reconnect = source.waitFor(const ByteRange(0, 9)).then((_) => reconnectDone = true);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(reconnectDone, isFalse);
    source.updateAvailability(RangeSet.empty().add(const ByteRange(0, 9)));
    await reconnect;
    expect(reconnectDone, isTrue);
    await expectLater(
      source.waitFor(const ByteRange(5 * _mib, 5 * _mib + 9)),
      throwsA(isA<SparseSourceSuperseded>()),
    );
    final near = expectLater(
      source.waitFor(ByteRange(299 * 1024 * 1024, 299 * 1024 * 1024 + 9)),
      throwsA(isNot(isA<SparseSourceSuperseded>())),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await source.dispose();
    await near;
  });

  test('a seek into bytes already held leaves the player\'s read-ahead alone', () async {
    // bug_history 2026-11-08 G8b: mpv's read-ahead at 135 MB (and its reconnect) was ended by a
    // seek to 27 MB that the store already held, so mpv reached EOF and playback stopped.
    final dir = await Directory.systemTemp.createTemp('http-sparse-held-seek-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    const mib = 1024 * 1024;
    final source = HttpSparseSource(
      file: File('${dir.path}/x.partial'),
      totalBytes: 500 * mib,
    );
    addTearDown(source.dispose);
    source.updateAvailability(RangeSet.empty().add(const ByteRange(0, 100 * mib - 1)));
    final ahead = expectLater(
      source.waitFor(const ByteRange(135 * mib, 135 * mib + 9)),
      throwsA(isNot(isA<SparseSourceSuperseded>())),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await source.seekHint(27 * mib);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await source.dispose();
    await ahead;
  });

  test(
    'HttpSparseSource.waitFor ends with SparseSourceDisposed on dispose',
    () async {
      final dir = await Directory.systemTemp.createTemp('http-sparse-dispose-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final source = HttpSparseSource(
        file: File('${dir.path}/x.partial'),
        totalBytes: 100,
      );
      addTearDown(source.dispose);
      final waiting = source.waitFor(const ByteRange(0, 9));
      final result = expectLater(waiting, throwsA(isA<SparseSourceDisposed>()));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await source.dispose();
      await result;
      await expectLater(
        source.waitFor(const ByteRange(0, 9)),
        throwsA(isA<SparseSourceDisposed>()),
      );
    },
  );
}
