import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/http/range_support_probe.dart';

/// [handler] answers every request; the methods the origin saw are returned.
Future<(int, List<String>)> _origin(
  Future<void> Function(HttpRequest request) handler,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final methods = <String>[];
  server.listen((request) async {
    methods.add(request.method);
    try {
      await handler(request);
    } on Object {
      // the client hung up mid-body
    }
  });
  addTearDown(() => server.close(force: true));
  return (server.port, methods);
}

SourceSpec _spec(int port, [String path = '/a.mkv']) => SourceSpec(
  kind: SourceKind.httpUrl,
  uri: Uri.parse('http://127.0.0.1:$port$path'),
);

void main() {
  test(
    'probe is one ranged GET for 128 KiB (bytes=0-131071): a HEAD-403 (presigned) origin works',
    () async {
      String? seenRange;
      final (port, methods) = await _origin((request) async {
        final response = request.response;
        seenRange = request.headers.value(HttpHeaders.rangeHeader);
        if (request.method != 'GET') {
          response.statusCode = HttpStatus.forbidden;
        } else {
          response.statusCode = HttpStatus.partialContent;
          response.headers.set('Content-Range', 'bytes 0-0/12345');
          response.headers.set('ETag', '"abc"');
          response.add([0]);
        }
        await response.close();
      });
      final result = await RangeSupportProbe().probe(_spec(port));
      expect(result.supported, isTrue);
      expect(result.totalBytes, 12345);
      expect(result.validator, '"abc"');
      expect(methods, ['GET']);
      expect(seenRange, 'bytes=0-${RangeSupportProbe.defaultHeadBytes - 1}');
      expect(RangeSupportProbe.defaultHeadBytes, 131072);
    },
  );

  test('a 200 answer fails fast and the body is not downloaded', () async {
    var sent = 0;
    final (port, _) = await _origin((request) async {
      final response = request.response..contentLength = 50 * 1024 * 1024;
      final chunk = List<int>.filled(16 * 1024, 1);
      for (var i = 0; i < 3200; i++) {
        response.add(chunk);
        await response.flush();
        sent += chunk.length;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await response.close();
    });
    final watch = Stopwatch()..start();
    await expectLater(
      RangeSupportProbe().probe(_spec(port)),
      throwsA(
        isA<TransportFailure>().having(
          (e) => '${e.cause}',
          'cause',
          contains('no 206'),
        ),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
    expect(sent, lessThan(1024 * 1024));
  });

  test('a 403 on the ranged GET is unreachable with the status', () async {
    final (port, _) = await _origin((request) async {
      request.response.statusCode = HttpStatus.forbidden;
      await request.response.close();
    });
    await expectLater(
      RangeSupportProbe().probe(_spec(port)),
      throwsA(
        isA<TransportFailure>().having(
          (e) => '${e.cause}',
          'cause',
          contains('ranged probe returned 403'),
        ),
      ),
    );
  });

  test(
    'a redirect to an HTML page that supports Range fails the media probe',
    () async {
      const body = '<!doctype html><html><title>Unrelated site</title></html>';
      final (port, _) = await _origin((request) async {
        final response = request.response;
        if (request.uri.path == '/landing') {
          response.statusCode = HttpStatus.partialContent;
          response.headers.set(
            'Content-Range',
            'bytes 0-${body.length - 1}/${body.length}',
          );
          response.write(body);
        } else {
          response.statusCode = HttpStatus.found;
          response.headers.set('Location', '/landing');
        }
        await response.close();
      });
      await expectLater(
        RangeSupportProbe().probe(_spec(port), headBytes: 1024),
        throwsA(
          isA<TransportFailure>().having(
            (error) => error.cause,
            'cause',
            contains('HTML page'),
          ),
        ),
      );
    },
  );

  test('a redirect is followed and finalUri is the target', () async {
    late int port;
    (port, _) = await _origin((request) async {
      final response = request.response;
      if (request.uri.path == '/real.mkv') {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set('Content-Range', 'bytes 0-0/7');
        response.add([0]);
      } else {
        response.statusCode = HttpStatus.found;
        response.headers.set('Location', '/real.mkv');
      }
      await response.close();
    });
    final result = await RangeSupportProbe().probe(_spec(port, '/start'));
    expect(result.uri, Uri.parse('http://127.0.0.1:$port/real.mkv'));
    expect(result.totalBytes, 7);
  });
}
