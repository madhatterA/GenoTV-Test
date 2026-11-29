import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/http/range_support_probe.dart';

void main() {
  test('an origin that accepts and never answers fails instead of hanging', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final held = <Socket>[];
    server.listen(held.add);
    addTearDown(() async {
      for (final s in held) {
        s.destroy();
      }
      await server.close();
    });
    final probe = RangeSupportProbe(
      options: const TransportOptions(connectTimeoutSeconds: 1),
    );
    final spec = SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('http://127.0.0.1:${server.port}/a.mkv'),
    );
    await expectLater(
      probe.probe(spec),
      throwsA(isA<TransportFailure>()),
    );
  }, timeout: const Timeout(Duration(seconds: 10)));

  test('a silent origin is tried twice, then fails with a clear message', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final held = <Socket>[];
    var connections = 0;
    server.listen((s) {
      connections++;
      held.add(s);
    });
    addTearDown(() async {
      for (final s in held) {
        s.destroy();
      }
      await server.close();
    });
    final probe = RangeSupportProbe(answerTimeout: const Duration(milliseconds: 500));
    final spec = SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('http://127.0.0.1:${server.port}/a.mkv'),
    );
    await expectLater(
      probe.probe(spec),
      throwsA(
        isA<TransportFailure>().having((e) => e.cause.toString(), 'cause', contains('did not answer within 1250 ms')),
      ),
    );
    expect(connections, 2);
  }, timeout: const Timeout(Duration(seconds: 15)));

  test('a slow origin that answers during the longer retry is not failed', () async {
    // Answers only on the second connection, 800 ms after it arrives: later
    // than the first wait (500 ms), within the retry's 1250 ms.
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var requests = 0;
    server.listen((req) async {
      requests++;
      if (requests == 1) return; // the first attempt never gets an answer
      await Future<void>.delayed(const Duration(milliseconds: 800));
      req.response
        ..statusCode = HttpStatus.partialContent
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-0/1000')
        ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..contentLength = 1
        ..add([0]);
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));
    final probe = RangeSupportProbe(answerTimeout: const Duration(milliseconds: 500));
    final spec = SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('http://127.0.0.1:${server.port}/a.mkv'),
    );
    await expectLater(probe.probe(spec), completes);
    expect(requests, 2);
  }, timeout: const Timeout(Duration(seconds: 15)));
}
