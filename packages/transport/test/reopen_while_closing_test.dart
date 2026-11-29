import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';

void main() {
  test('open while the previous open of the same source is closing waits and succeeds', () async {
    final payload = List<int>.generate(4096, (i) => i % 251);
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => origin.close(force: true));
    origin.listen((request) async {
      final response = request.response;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      final range = request.headers.value(HttpHeaders.rangeHeader);
      var start = 0, end = payload.length - 1;
      if (range != null) {
        final parts = range.substring(6).split('-');
        start = int.parse(parts.first);
        end = int.parse(parts.last).clamp(start, payload.length - 1);
        response.statusCode = HttpStatus.partialContent;
        response.headers.set('Content-Range', 'bytes $start-$end/${payload.length}');
      }
      response.headers.contentLength = end - start + 1;
      if (request.method != 'HEAD') response.add(payload.sublist(start, end + 1));
      await response.close();
    });
    final cache = await Directory.systemTemp.createTemp('transport-reopen-');
    final source = StreamSourceImpl(logger: MemoryLogger(), cacheDir: cache);
    addTearDown(() async {
      await source.dispose();
      if (await cache.exists()) await cache.delete(recursive: true);
    });
    final spec = SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('http://127.0.0.1:${origin.port}/m.bin'),
    );
    final first = await source.open(spec);
    final closing = first.dispose();
    final second = await source.open(spec);
    await closing;
    expect(second.playbackUri, isNotNull);
    await second.dispose();
  });
}
