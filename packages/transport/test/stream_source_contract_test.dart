import 'dart:io';

import 'package:contracts/testing.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';

void main() {
  late HttpServer upstream;
  final cache = Directory.systemTemp.createTempSync('contract-cache-');
  tearDownAll(() => cache.delete(recursive: true));
  final payload = List<int>.generate(64 * 1024, (index) => index % 251);
  setUpAll(() async {
    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      if (request.method == 'HEAD') {
        request.response.headers
          ..set(HttpHeaders.acceptRangesHeader, 'bytes')
          ..contentLength = payload.length;
      } else {
        final raw = request.headers.value(HttpHeaders.rangeHeader);
        var start = 0;
        var end = payload.length - 1;
        if (raw != null && raw.startsWith('bytes=')) {
          final bounds = raw.substring(6).split('-');
          start = int.parse(bounds.first);
          end = bounds.length > 1 && bounds.last.isNotEmpty
              ? int.parse(bounds.last).clamp(start, payload.length - 1)
              : end;
          request.response.statusCode = HttpStatus.partialContent;
          request.response.headers.set(
            'Content-Range',
            'bytes $start-$end/${payload.length}',
          );
        }
        request.response.headers
          ..set(HttpHeaders.acceptRangesHeader, 'bytes')
          ..contentLength = end - start + 1;
        request.response.add(payload.sublist(start, end + 1));
      }
      await request.response.close();
    });
  });
  tearDownAll(() => upstream.close(force: true));
  runStreamSourceContractTests(
    () {
      final source = createStreamSource(
        logger: MemoryLogger(),
        cacheDir: cache,
      );
      addTearDown((source as StreamSourceImpl).dispose);
      return source;
    },
    spec: () => SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('http://127.0.0.1:${upstream.port}/fixture.bin'),
    ),
    readRange: _readRange,
    unreachableSpec: () => SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('http://127.0.0.1:1/unreachable.bin'),
    ),
  );

  test('a signed URL far longer than a file name still downloads', () async {
    final directory = await Directory.systemTemp.createTemp('long-url-');
    addTearDown(() => directory.delete(recursive: true));
    final source = createStreamSource(
      logger: MemoryLogger(),
      cacheDir: directory,
    );
    addTearDown((source as StreamSourceImpl).dispose);
    final handle = await source.open(
      SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse(
          'http://127.0.0.1:${upstream.port}/${'a' * 400}/fixture.bin',
        ),
      ),
    );
    try {
      final bytes = await _readRange(handle.playbackUri, ByteRange(0, 99));
      expect(bytes, payload.sublist(0, 100));
    } finally {
      await handle.dispose();
    }
  });

  test('HTTP 404/403/410 terminal failures rethrow instead of returning a fallback handle', () async {
    for (final statusCode in [
      HttpStatus.notFound,
      HttpStatus.forbidden,
      HttpStatus.gone,
    ]) {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        request.response.statusCode = statusCode;
        await request.response.close();
      });
      final directory = await Directory.systemTemp.createTemp('http-terminal-');
      addTearDown(() => directory.delete(recursive: true));
      final source = createStreamSource(
        logger: MemoryLogger(),
        cacheDir: directory,
      );
      addTearDown((source as StreamSourceImpl).dispose);
      await expectLater(
        source.open(
          SourceSpec(
            kind: SourceKind.httpUrl,
            uri: Uri.parse('http://127.0.0.1:${server.port}/missing.mp4'),
          ),
        ),
        throwsA(
          isA<TransportFailure>().having(
            (e) => e.code,
            'code',
            'transport.http.unreachable',
          ),
        ),
        reason: 'HTTP $statusCode must fail fast',
      );
    }
  });

  test('HTTP origin without Range support still returns a direct-mpv fallback handle', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response
        ..statusCode = HttpStatus.ok
        ..contentLength = payload.length
        ..add(payload);
      await request.response.close();
    });
    final directory = await Directory.systemTemp.createTemp('http-no-range-');
    addTearDown(() => directory.delete(recursive: true));
    final source = createStreamSource(
      logger: MemoryLogger(),
      cacheDir: directory,
    );
    addTearDown((source as StreamSourceImpl).dispose);
    final uri = Uri.parse('http://127.0.0.1:${server.port}/no-range.mp4');
    final handle = await source.open(
      SourceSpec(kind: SourceKind.httpUrl, uri: uri),
    );
    try {
      expect(handle.playbackUri, uri);
      final status = await handle.status.first;
      expect(status.state, SourceState.failed);
      expect(status.failure?.code, 'transport.http.no_range_support');
    } finally {
      await handle.dispose();
    }
  });
}

Future<List<int>> _readRange(Uri uri, ByteRange range) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(uri);
    request.headers.set(
      HttpHeaders.rangeHeader,
      'bytes=${range.start}-${range.endInclusive}',
    );
    final response = await request.close();
    return await response.fold<List<int>>(
      <int>[],
      (all, chunk) => all..addAll(chunk),
    );
  } finally {
    client.close(force: true);
  }
}
