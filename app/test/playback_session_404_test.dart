import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:contracts/fakes.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart' show StreamSourceImpl;
import 'package:video_player/playback_session.dart';

const _media = MediaItem(
  id: 'http-404-media',
  title: 'Missing clip',
  kind: MediaKind.movie,
);

final class _PreFailedHandle extends FakeStreamHandle {
  _PreFailedHandle(this._uri, TransportFailure failure) {
    failWith(failure);
  }

  final Uri _uri;
  bool disposed = false;

  @override
  Uri get playbackUri => _uri;

  @override
  Future<void> dispose() async {
    disposed = true;
    await super.dispose();
  }
}

final class _FixedHandleSource implements StreamSource {
  _FixedHandleSource(this.handle);
  final StreamHandle handle;

  @override
  Future<StreamHandle> open(
    SourceSpec spec, {
    TransportOptions options = const TransportOptions(),
  }) async => handle;

  @override
  Future<int> clearCache() async => 0;

  @override
  Future<({int have, int? total})> cachedBytes(String sourceKey) async =>
      (have: 0, total: null);

  @override
  Future<int?> deleteCached(String sourceKey) async => 0;

  @override
  Future<bool> keepDownloading(SourceSpec spec) async => false;

  @override
  Future<void> stopKeeping(String sourceKey) async {}

  @override
  Map<String, KeepStatus> get keeping => const <String, KeepStatus>{};
}

void main() {
  test(
    'terminal failed StreamHandle (HTTP 404) fails fast before controllerFactory() or _emit()',
    () async {
      final failedHandle = _PreFailedHandle(
        Uri.parse('https://cdn.example.invalid/missing.mp4'),
        const TransportFailure.httpUnreachable(
          cause: 'ranged probe returned 404',
        ),
      );
      var controllerCreations = 0;
      var emittedUpdates = 0;
      final session = PlaybackSession(
        media: _media,
        streamSource: _FixedHandleSource(failedHandle),
        source: SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('https://cdn.example.invalid/missing.mp4'),
        ),
        controllerFactory: () {
          controllerCreations++;
          return FakePlaybackController();
        },
      );
      addTearDown(session.dispose);
      final sub = session.updates.listen((_) => emittedUpdates++);
      addTearDown(sub.cancel);

      await expectLater(
        session.start(),
        throwsA(
          isA<TransportFailure>().having(
            (e) => e.code,
            'code',
            'transport.http.unreachable',
          ),
        ),
      );
      expect(controllerCreations, 0);
      expect(emittedUpdates, 0);
      expect(session.controller, isNull);
      expect(failedHandle.disposed, isTrue);
    },
  );

  test(
    'real StreamSourceImpl HTTP 404 rethrows and never instantiates controllerFactory()',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });
      final cache = await Directory.systemTemp.createTemp('session-404-');
      addTearDown(() => cache.delete(recursive: true));
      final source = StreamSourceImpl(
        logger: MemoryLogger(),
        cacheDir: cache,
        measureDiskSpeed: false,
      );
      addTearDown(source.dispose);

      var controllerCreations = 0;
      final session = PlaybackSession(
        media: _media,
        streamSource: source,
        source: SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('http://127.0.0.1:${server.port}/missing.mp4'),
        ),
        controllerFactory: () {
          controllerCreations++;
          return FakePlaybackController();
        },
      );
      addTearDown(session.dispose);

      await expectLater(
        session.start(),
        throwsA(
          isA<TransportFailure>().having(
            (e) => e.code,
            'code',
            'transport.http.unreachable',
          ),
        ),
      );
      expect(controllerCreations, 0);
      expect(session.controller, isNull);
    },
  );

  test(
    'non-terminal transport.http.no_range_support still falls back to direct controller open',
    () async {
      final fallbackHandle = _PreFailedHandle(
        Uri.parse('https://cdn.example.invalid/no-range.mp4'),
        const TransportFailure.httpNoRangeSupport(
          cause: 'origin ignored Range header',
        ),
      );
      var controllerCreations = 0;
      final controller = FakePlaybackController();
      final session = PlaybackSession(
        media: _media,
        streamSource: _FixedHandleSource(fallbackHandle),
        source: SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('https://cdn.example.invalid/no-range.mp4'),
        ),
        controllerFactory: () {
          controllerCreations++;
          return controller;
        },
      );
      addTearDown(session.dispose);

      await session.start();
      expect(controllerCreations, 1);
      expect(
        controller.openedUris.single,
        Uri.parse('https://cdn.example.invalid/no-range.mp4'),
      );
    },
  );
}
