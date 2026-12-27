import 'dart:async';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/http/aria2_backend.dart';
import 'package:transport/src/http/http_sparse_source.dart';
import 'package:transport/src/server/sparse_source.dart';
import 'package:transport/src/cache/http_read_window.dart';

const mib = 1024 * 1024;

class _DelayedBackend implements Aria2Backend {
  final gates = <Completer<void>>[];
  final demands = <ByteRange>[];

  @override
  Future<void> changeWindow(
    String jobId,
    ByteRange range, {
    bool updateAhead = false,
    bool copyAll = false,
  }) {
    demands.add(range);
    final gate = Completer<void>();
    gates.add(gate);
    return gate.future;
  }

  @override
  Future<void> readThrough(String jobId, int offset) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  var now = Duration.zero;
  var pressure = false;
  late HttpReadWindow window;
  setUp(() {
    now = Duration.zero;
    pressure = false;
    window = HttpReadWindow(elapsed: () => now, pressure: () => pressure);
  });

  test(
    'slow backend coalesces demand, newest missing chunk wins even at capacity',
    () async {
      final backend = _DelayedBackend();
      final source = HttpSparseSource(
        file: File('unused'),
        totalBytes: 32 * mib,
        backend: backend,
        jobId: 'fixture',
        readWindow: window,
      );
      addTearDown(source.dispose);
      final waits = [
        for (var i = 0; i < 10; i++)
          expectLater(
            source.waitFor(
              ByteRange(i * mib, i * mib + 255),
              downloadRange: ByteRange(i * mib, 32 * mib - 1),
            ),
            throwsA(isA<SparseSourceDisposed>()),
          ),
      ];
      await Future<void>.delayed(Duration.zero);
      expect(backend.demands, [const ByteRange(0, 255)]);
      backend.gates.single.complete();
      await Future<void>.delayed(Duration.zero);
      expect(backend.demands.last, const ByteRange(9 * mib, 9 * mib + 255));
      expect(backend.gates, hasLength(2));
      backend.gates.last.complete();
      await source.dispose();
      await Future.wait(waits);
    },
  );

  int next(int head, {int limit = 32 * mib, bool disk = false}) =>
      window.ahead(head, limit, disk: disk);

  void consume(int head, int bytes, {int seconds = 1}) {
    window.read(head);
    for (var i = 1; i <= 16; i++) {
      now += Duration(microseconds: seconds * 1000000 ~/ 16);
      window.read(head + bytes * i ~/ 16);
    }
  }

  test(
    'stops at a fixed high mark until below half and clamps to a smaller grant',
    () {
      expect(next(0), 4 * mib);
      expect(next(mib), 3 * mib);
      expect(next(2 * mib), 2 * mib);
      expect(next(3 * mib), 4 * mib);
      expect(next(3 * mib, limit: 999), 999);
      expect(next(3 * mib, limit: 0), 0);
    },
  );

  test('rolling peak expires, rounds up to a chunk and follows the medium', () {
    consume(0, 3 * mib);
    expect(next(3 * mib), 18 * mib);
    consume(3 * mib, mib);
    expect(next(4 * mib), 17 * mib);
    for (var i = 4; i < 10; i++) {
      consume(i * mib, mib);
    }
    expect(next(10 * mib), 6 * mib);
    expect(next(10 * mib, disk: true), 12 * mib);
    pressure = true;
    expect(next(10 * mib, disk: true), 4 * mib);
    pressure = false;
    consume(10 * mib, mib + 1);
    expect(next(11 * mib + 1), 7 * mib);
  });

  test(
    'seek bursts and pauses are excluded, bounded history rewards actual reuse',
    () {
      consume(0, mib);
      window.seek(100 * mib, held: false);
      window.read(100 * mib);
      window.read(160 * mib);
      now += const Duration(seconds: 10);
      window.read(161 * mib);
      expect(next(161 * mib), 4 * mib);
      expect(window.history(20 * mib, 4 * mib, 10 * mib), 4 * mib);
      window.seek(158 * mib, held: true);
      expect(window.history(20 * mib, 4 * mib, 10 * mib), greaterThan(4 * mib));
      expect(window.history(20 * mib, 4 * mib, 16 * mib), 4 * mib);
      pressure = true;
      expect(window.history(20 * mib, 4 * mib, 10 * mib), 0);
      pressure = false;
      now += const Duration(seconds: 40);
      expect(window.history(20 * mib, 4 * mib, 10 * mib), 4 * mib);
    },
  );

  test(
    'pre-seek reader cannot steer the window back after an uncached seekHint',
    () async {
      final backend = _DelayedBackend();
      final source = HttpSparseSource(
        file: File('unused'),
        totalBytes: 64 * mib,
        backend: backend,
        jobId: 'fixture',
        readWindow: window,
      );
      addTearDown(source.dispose);
      // Old reader starts before seek (order = 1).
      final oldWait = expectLater(
        source.waitFor(const ByteRange(2 * mib, 2 * mib + 255)),
        throwsA(isA<SparseSourceDisposed>()),
      );
      await Future<void>.delayed(Duration.zero);
      expect(backend.demands, [const ByteRange(2 * mib, 2 * mib + 255)]);
      backend.gates.single.complete();

      // Uncached seek moves _steerFloorOrder past order 1.
      final seekDone = source.seekHint(28 * mib);
      await Future<void>.delayed(Duration.zero);
      backend.gates.last.complete();
      await seekDone;

      final afterSeek = backend.demands.length;
      // Wait a tick: old pre-seek reader is still parked alone in _waiters and
      // must NOT steer the window back to 2 MiB.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(backend.demands.length, afterSeek);
      await source.dispose();
      await oldWait;
    },
  );
}
