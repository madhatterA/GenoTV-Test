import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/torrent/lt_bindings.dart';
import 'package:transport/transport.dart';

void main() {
  late LtFfiSession session;
  late LtBindings bindings;
  late LtTorrent torrent;
  late Directory cache;
  setUp(() async {
    cache = await Directory.systemTemp.createTemp('lt-native-failure-');
    addTearDown(() async {
      if (await cache.exists()) await cache.delete(recursive: true);
    });
    final library = LtFfiSession.openLibrary();
    bindings = LtBindings(library);
    session = LtFfiSession(library: library);
    addTearDown(session.dispose);
    session.applySettings({'enable_dht': 'false', 'enable_lsd': 'false'});
    torrent = session.addMagnet(
      'magnet:?xt=urn:btih:0123456789012345678901234567890123456789',
      savePath: cache.path,
      payloadPaused: true,
    );
  });

  Matcher nativeFailure(String operation) => isA<LtNativeException>()
      .having((e) => e.operation, 'operation', operation)
      .having(
        (e) => e.message,
        'native message or explicit missing-message diagnostic',
        isNotEmpty,
      );

  test('negative piece count is a native error, never an allocation size', () {
    bindings.closeTorrent(torrent.nativeHandle);
    expect(
      () => torrent.pieceBitfield(),
      throwsA(nativeFailure('piece count')),
    );
    expect(
      () => torrent.metadataReady,
      throwsA(nativeFailure('metadata ready')),
    );
    expect(
      () => torrent.pieceAvailable(0),
      throwsA(nativeFailure('piece available')),
    );
  });

  test(
    'status error has a nonempty diagnostic even with an old silent ABI',
    () {
      bindings.closeTorrent(torrent.nativeHandle);
      expect(() => torrent.status, throwsA(nativeFailure('status')));
    },
  );

  test(
    'save resume round-trips through the size query and surfaces native errors',
    () {
      final bytes = torrent.saveResume();
      expect(bytes, isNotEmpty);
      expect(bytes.first, 0x64); // bencoded dictionary
      bindings.closeTorrent(torrent.nativeHandle);
      expect(
        () => torrent.saveResume(),
        throwsA(
          isA<LtNativeException>().having(
            (e) => e.message,
            'real native error, not a size',
            allOf(isNotEmpty, isNot(contains('needs'))),
          ),
        ),
      );
    },
  );

  for (final trigger in ['status', 'availability', 'seek']) {
    test(
      '$trigger native error becomes terminal source failure and wakes ranges',
      () async {
        final source = TorrentSparseSource.fromNative(
          torrent: torrent,
          fileIndex: 0,
          mapper: PieceMapper(
            pieceLength: 16 * 1024,
            fileOffsetInTorrent: 0,
            fileLength: 16 * 1024,
          ),
        );
        addTearDown(source.dispose);
        bindings.closeTorrent(torrent.nativeHandle);
        switch (trigger) {
          case 'status':
            source.currentStatus;
          case 'availability':
            expect(source.available.ranges, isEmpty);
          case 'seek':
            await source.seekHint(0);
        }
        final status = source.currentStatus;
        expect(status.state, SourceState.failed);
        expect(
          status.failure,
          isA<TransportFailure>().having(
            (e) => e.cause,
            'native cause',
            isA<LtNativeException>().having(
              (e) => e.message,
              'native message',
              isNotEmpty,
            ),
          ),
        );
        await expectLater(
          source.waitFor(const ByteRange(0, 3)),
          throwsA(same(status.failure)),
        );
        await expectLater(
          source.read(const ByteRange(0, 3)).drain<void>(),
          throwsA(same(status.failure)),
        );
      },
    );
  }
}
