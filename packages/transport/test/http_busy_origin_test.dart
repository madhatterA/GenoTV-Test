import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';

/// Origin answering 429 + Retry-After to its first [busy] requests.
Future<(HttpServer, List<int>)> _origin(int busy, int retryAfter) async {
  final payload = List<int>.generate(4096, (i) => i % 251);
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  var seen = 0;
  server.listen((request) async {
    final response = request.response;
    if (seen++ < busy) {
      response.statusCode = HttpStatus.tooManyRequests;
      response.headers.set(HttpHeaders.retryAfterHeader, '$retryAfter');
      response.write('Too Many Requests');
      await response.close();
      return;
    }
    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    if (request.method == 'HEAD') {
      response.headers.contentLength = payload.length;
      await response.close();
      return;
    }
    final range = request.headers.value(HttpHeaders.rangeHeader);
    var start = 0, end = payload.length - 1;
    if (range != null) {
      final parts = range.substring(6).split('-');
      start = int.parse(parts.first);
      end = parts.last.isEmpty ? end : (int.parse(parts.last) < end ? int.parse(parts.last) : end);
      response.statusCode = HttpStatus.partialContent;
      response.headers.set('Content-Range', 'bytes $start-$end/${payload.length}');
    }
    response.headers.contentLength = end - start + 1;
    response.add(payload.sublist(start, end + 1));
    await response.close();
  });
  return (server, payload);
}

Future<StreamSourceImpl> _source() async {
  final cache = await Directory.systemTemp.createTemp('transport-busy-');
  final source = StreamSourceImpl(logger: MemoryLogger(), cacheDir: cache);
  addTearDown(() async {
    await source.dispose();
    if (await cache.exists()) await cache.delete(recursive: true);
  });
  return source;
}

void main() {
  test('open waits out a 429 Retry-After and then plays the real bytes', () async {
    final (origin, payload) = await _origin(2, 5);
    addTearDown(() => origin.close(force: true));
    final spec = SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('http://127.0.0.1:${origin.port}/m.bin'),
    );
    final clock = Stopwatch()..start();
    final handle = await (await _source()).open(spec);
    expect(clock.elapsed, greaterThanOrEqualTo(const Duration(seconds: 10)));
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.getUrl(handle.playbackUri)
      ..headers.set(HttpHeaders.rangeHeader, 'bytes=100-199');
    final body = await (await request.close()).fold<List<int>>([], (a, c) => a..addAll(c));
    expect(body, payload.sublist(100, 200));
    await handle.dispose();
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a origin that stays busy fails the open with the transport error', () async {
    final (origin, _) = await _origin(1 << 30, 1);
    addTearDown(() => origin.close(force: true));
    final spec = SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('http://127.0.0.1:${origin.port}/m.bin'),
    );
    await expectLater(
      (await _source()).open(spec),
      throwsA(
        isA<TransportFailure>().having((f) => f.message, 'message', 'The HTTP source is unreachable'),
      ),
    );
  }, timeout: const Timeout(Duration(seconds: 60)));
}
