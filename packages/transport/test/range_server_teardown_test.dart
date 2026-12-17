import 'dart:async';
import 'dart:io';

import 'harness/guarded_async.dart';

import 'package:transport/src/torrent/piece_mapper.dart';
import 'package:transport/src/torrent/torrent_sparse_source.dart';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/server/fake_sparse_source.dart';
import 'package:transport/src/server/range_server.dart';
import 'package:transport/src/server/sparse_source.dart';

class _ClosingSource extends FakeSparseSource {
  _ClosingSource() : super(List.filled(1024 * 1024, 42));
  final closeRead = Completer<void>();

  @override
  Stream<List<int>> read(ByteRange range) async* {
    yield List.filled(256 * 1024, 42);
    await closeRead.future;
    throw const SparseSourceDisposed();
  }
}

class _ClosingDemandSource extends _ClosingSource {
  @override
  void releaseDemand(Object token) => throw const SparseSourceDisposed();
}

class _CancelledWaitingSource extends FakeSparseSource {
  _CancelledWaitingSource() : super(List.filled(1024 * 1024, 42));
  final waiting = Completer<void>();
  final cancelled = Completer<void>();
  final release = Completer<void>();

  @override
  Stream<List<int>> read(ByteRange range) {
    Stream<List<int>> chunks() async* {
      yield List.filled(256 * 1024, 42);
      waiting.complete();
      await release.future;
      throw const SparseSourceDisposed();
    }

    late StreamSubscription<List<int>> subscription;
    late StreamController<List<int>> controller;
    controller = StreamController<List<int>>(
      onListen: () {
        subscription = chunks().listen(
          controller.add,
          onError: controller.addError,
          onDone: controller.close,
        );
      },
      onPause: () => subscription.pause(),
      onResume: () => subscription.resume(),
      onCancel: () {
        cancelled.complete();
        return subscription.cancel();
      },
    );
    return controller.stream;
  }
}

class _ErrorThenCancelSource extends FakeSparseSource {
  _ErrorThenCancelSource() : super(List.filled(1024 * 1024, 42));
  final failure = const SocketException(
    'origin read failed /s/FAKE_TOKEN/SECRET_FILENAME',
  );
  final chunks = StreamController<List<int>>(sync: true);

  @override
  Stream<List<int>> read(ByteRange range) {
    chunks
      ..onListen = () {
        chunks.add(List.filled(256 * 1024, 42));
      }
      ..onCancel = () => Future<void>.error(const SparseSourceDisposed());
    return chunks.stream;
  }
}

void main() {
  test('unknown and closed requests never log stream credentials', () async {
    final logger = MemoryLogger();
    final server = await RangeServer.start(logger: logger);
    addTearDown(server.close);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final uri = server.register(
      FakeSparseSource([1]),
      filename: 'SECRET_FILENAME.mkv',
    );
    server.unregister(uri);
    for (final target in [
      uri,
      uri.replace(path: '/s/FAKE_TOKEN/SECRET_FILENAME.mkv'),
    ]) {
      final response = await (await client.getUrl(target)).close();
      expect(response.statusCode, 404);
      await response.drain<void>();
    }
    await server.close();
    final logs = logger.records.join();
    for (final secret in [
      'FAKE_TOKEN',
      'SECRET_FILENAME',
      uri.pathSegments[1],
    ]) {
      expect(logs.contains(secret), isFalse);
    }
  });

  test(
    'a genuine read failure survives a later cancellation disposal',
    () async {
      final errors = <Object>[];
      final logger = MemoryLogger();
      final source = _ErrorThenCancelSource();
      await captureAsyncErrors(() async {
        final server = await RangeServer.start(logger: logger);
        final uri = server.register(source);
        final socket = await Socket.connect(uri.host, uri.port);
        final received = Completer<void>();
        final subscription = socket.listen((_) {
          if (!received.isCompleted) received.complete();
        });
        try {
          socket.write(
            'GET ${uri.path} HTTP/1.1\r\nHost: x\r\nRange: bytes=0-\r\n\r\n',
          );
          await received.future;
          source.chunks.addError(source.failure);
          await server.close();
        } finally {
          socket.destroy();
          await subscription.cancel();
          await server.close();
          await source.dispose();
        }
      }, (error, stack) => errors.add(error));
      expect(errors, isEmpty);
      final failure = logger.records.singleWhere(
        (r) => r.message == 'Transport range response failed',
      );
      expect(failure.level, LogLevel.error);
      expect(failure.error.toString(), contains('SocketException'));
      expect(failure.error.toString(), contains('upstream'));
      expect(logger.records.join(), isNot(contains('FAKE_TOKEN')));
      expect(source.released, hasLength(1));
    },
  );
  test(
    'client cancellation observes a later parked-read disposal error',
    () async {
      final errors = <Object>[];
      final logger = MemoryLogger();
      await captureAsyncErrors(() async {
        final source = _CancelledWaitingSource();
        final server = await RangeServer.start(logger: logger);
        final uri = server.register(source);
        final socket = await Socket.connect(uri.host, uri.port);
        final received = Completer<void>();
        final subscription = socket.listen((_) {
          if (!received.isCompleted) received.complete();
        });
        try {
          socket.write(
            'GET ${uri.path} HTTP/1.1\r\nHost: x\r\nRange: bytes=0-\r\n\r\n',
          );
          await received.future;
          await source.waiting.future;
          socket.destroy();
          final closing = server.close();
          await source.cancelled.future;
          source.release.complete();
          await closing;
        } finally {
          if (!source.release.isCompleted) source.release.complete();
          socket.destroy();
          await subscription.cancel();
          await server.close();
          await source.dispose();
        }
      }, (error, stack) => errors.add(error));
      expect(errors, isEmpty);
      expect(logger.records.where((r) => r.level == LogLevel.error), isEmpty);
    },
  );
  test(
    'request cleanup failure is reported without an uncaught completion error',
    () async {
      final errors = <Object>[];
      HttpClient? activeClient;
      var reported = false;
      await captureAsyncErrors(
        () async {
          final logger = MemoryLogger();
          final source = _ClosingDemandSource();
          final server = await RangeServer.start(logger: logger);
          final client = activeClient = HttpClient();
          try {
            final response = await (await client.getUrl(
              server.register(source),
            )).close();
            final ended = Completer<void>();
            final subscription = response.listen(
              (chunk) {
                if (!source.closeRead.isCompleted) source.closeRead.complete();
              },
              onError: (Object error) {
                if (!ended.isCompleted) ended.complete();
              },
              onDone: () {
                if (!ended.isCompleted) ended.complete();
              },
            );
            await ended.future;
            await subscription.cancel();
            await server.close();
            reported = logger.records.any(
              (r) => r.message == 'Transport request failed',
            );
          } finally {
            client.close(force: true);
            await server.close();
            await source.dispose();
          }
        },
        (error, stack) {
          errors.add(error);
          activeClient?.close(force: true);
        },
      );
      expect(reported, isTrue);
      expect(errors, isEmpty);
    },
  );

  test(
    'a parked torrent waiter reports disposal, not a closed-stream error',
    () async {
      final source = TorrentSparseSource(
        file: File('/unused-waiter'),
        mapper: PieceMapper(
          pieceLength: 4096,
          fileOffsetInTorrent: 0,
          fileLength: 4096,
        ),
      );
      final waiting = expectLater(
        source.waitFor(const ByteRange(0, 4095)),
        throwsA(isA<SparseSourceDisposed>()),
      );
      await Future<void>.value();
      await source.dispose();
      await waiting;
    },
  );

  test(
    'disposing an active response releases demand without an uncaught error',
    () async {
      final errors = <Object>[];
      await captureAsyncErrors(() async {
        final logger = MemoryLogger();
        final source = _ClosingSource();
        final server = await RangeServer.start(logger: logger);
        final client = HttpClient();
        try {
          final uri = server.register(source);
          final response = await (await client.getUrl(uri)).close();
          final ended = Completer<void>();
          final subscription = response.listen(
            (chunk) {
              if (!source.closeRead.isCompleted) source.closeRead.complete();
            },
            onError: (Object error) {
              expect(error, isA<HttpException>());
              ended.complete();
            },
            onDone: () {
              if (!ended.isCompleted) ended.complete();
            },
          );
          await ended.future;
          await subscription.cancel();
          await server.close();
          expect(source.released, hasLength(1));
          expect(logger.records.join().contains(uri.pathSegments[1]), isFalse);
          expect(
            logger.records.any(
              (r) => r.message == 'Transport source disposed mid-response',
            ),
            isTrue,
          );
        } finally {
          client.close(force: true);
          await server.close();
          await source.dispose();
        }
      }, (error, stack) => errors.add(error));
      expect(errors, isEmpty);
    },
  );
}
