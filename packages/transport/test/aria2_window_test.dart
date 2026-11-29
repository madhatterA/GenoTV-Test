import 'dart:io';
import 'dart:typed_data';

import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/http/aria2_window.dart';
import 'package:transport/src/http/origin_lane.dart';

void main() {
  test('merged availability never recopies punched staging segments', () async {
    const block = 64 * 1024;
    final directory = await Directory.systemTemp.createTemp('aria2-copy-test-');
    addTearDown(() async {
      if (await directory.exists()) await directory.delete(recursive: true);
    });
    final window = await Aria2Window.open(
      SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('http://127.0.0.1/media'),
      ),
      const ByteRange(0, 4 * block - 1),
      4 * block,
      directory,
    );
    final destination = File('${directory.path}/media.partial');
    final expected = Uint8List.fromList([
      for (var segment = 1; segment <= 4; segment++)
        ...List<int>.filled(block, segment),
    ]);
    try {
      await window.file.writeAsBytes(expected);
      await window.copyAvailable(
        RangeSet.empty()
            .add(const ByteRange(0, block - 1))
            .add(const ByteRange(2 * block, 3 * block - 1)),
        destination,
        releaseCopied: true,
      );
      await window.copyAvailable(
        RangeSet.empty().add(const ByteRange(0, 4 * block - 1)),
        destination,
        releaseCopied: true,
      );
      expect(await destination.readAsBytes(), expected);
    } finally {
      await window.close();
    }
  });

  test(
    'a copy told to stop yields mid-range and a later copy completes it',
    () async {
      const block = 256 * 1024;
      final directory = await Directory.systemTemp.createTemp(
        'aria2-stop-test-',
      );
      addTearDown(() async {
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      final window = await Aria2Window.open(
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('http://127.0.0.1/media'),
        ),
        const ByteRange(0, 4 * block - 1),
        4 * block,
        directory,
      );
      final destination = File('${directory.path}/media.partial');
      final expected = Uint8List.fromList([
        for (var segment = 1; segment <= 4; segment++)
          ...List<int>.filled(block, segment),
      ]);
      try {
        await window.file.writeAsBytes(expected);
        final everything = RangeSet.empty().add(
          const ByteRange(0, 4 * block - 1),
        );
        var chunks = 0;
        await window.copyAvailable(
          everything,
          destination,
          releaseCopied: true,
          onCopied: (_) => chunks++,
          shouldStop: () => chunks >= 2,
        );
        expect(chunks, 2);
        await window.copyAvailable(
          everything,
          destination,
          releaseCopied: true,
        );
        expect(await destination.readAsBytes(), expected);
      } finally {
        await window.close();
      }
    },
  );

  test('a 429 from the origin is a retryable network failure, not "no range support"', () async {
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin.listen((request) async {
      request.response.statusCode = 429;
      request.response.headers.set(HttpHeaders.retryAfterHeader, '90');
      await request.response.close();
    });
    final directory = await Directory.systemTemp.createTemp('aria2-429-test-');
    final window = await Aria2Window.open(
      SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('http://127.0.0.1:${origin.port}/media'),
      ),
      const ByteRange(0, 1023),
      1024,
      directory,
    );
    final client = HttpClient();
    try {
      try {
        final request = await client.getUrl(window.uri);
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1023');
        await (await request.close()).drain<void>();
      } on HttpException {
        // The window drops the connection like a failed origin; aria2 sees the same.
      }
      expect(window.failure, isA<HttpException>());
      expect(window.failure, isNot(isA<TransportFailure>()));
      // Retry-After 90 s is honored up to the 60 s cap.
      expect(
        (window.failure as OriginRateLimited).retryAfter,
        OriginRateLimited.maxRetryAfter,
      );
    } finally {
      client.close(force: true);
      await window.close();
      await origin.close(force: true);
    }
  });

  test(
    'ten loopback requests reach the origin one at a time, on one connection',
    () async {
      var active = 0;
      var peak = 0;
      var connections = 0;
      var lastPort = 0;
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      origin.listen((request) async {
        if (request.connectionInfo!.remotePort != lastPort) {
          lastPort = request.connectionInfo!.remotePort;
          connections++;
        }
        peak = ++active > peak ? active : peak;
        await Future<void>.delayed(const Duration(milliseconds: 100));
        request.response.statusCode = HttpStatus.partialContent;
        request.response.headers.set('Content-Range', 'bytes 0-3/4');
        request.response.add([1, 2, 3, 4]);
        await request.response.close();
        active--;
      });
      final directory = await Directory.systemTemp.createTemp(
        'aria2-cap-test-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final window = await Aria2Window.open(
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('http://127.0.0.1:${origin.port}/media'),
        ),
        const ByteRange(0, 3),
        4,
        directory,
      );
      final client = HttpClient();
      try {
        await Future.wait([
          for (var i = 0; i < 10; i++)
            client.getUrl(window.uri).then((request) async {
              request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-3');
              await (await request.close()).drain<void>();
            }),
        ]);
        expect(peak, 1);
        expect(connections, 1);
      } finally {
        client.close(force: true);
        await window.close();
        await origin.close(force: true);
        OriginLane.closeAll();
      }
    },
  );
}
