import 'dart:convert';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/http/range_support_probe.dart';

/// A raw origin: [closeFirst] connections are dropped after the request is read
/// (what a server closing a kept-alive socket looks like to the client).
Future<(int, List<String>)> _origin(int closeFirst, {int? alwaysClose}) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final seen = <String>[];
  var n = 0;
  server.listen((socket) {
    final index = n++;
    socket.listen((data) {
      final request = utf8.decode(data, allowMalformed: true);
      seen.add(request.split('\r\n').first);
      if (index < closeFirst) return socket.destroy();
      socket.write('HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-0/100\r\n'
          'Content-Length: 1\r\nConnection: close\r\n\r\nx');
      socket.close();
    });
  });
  addTearDown(server.close);
  return (server.port, seen);
}

SourceSpec _spec(int port) => SourceSpec(
  kind: SourceKind.httpUrl,
  uri: Uri.parse('http://127.0.0.1:$port/a.mkv'),
);

void main() {
  test('one dropped connection is retried on a fresh one', () async {
    final (port, seen) = await _origin(1);
    final result = await RangeSupportProbe().probe(_spec(port));
    expect(result.supported, isTrue);
    expect(result.totalBytes, 100);
    expect(seen.length, 2);
  });

  test('a server that always closes says so plainly', () async {
    final (port, _) = await _origin(99);
    await expectLater(
      RangeSupportProbe().probe(_spec(port)),
      throwsA(
        isA<TransportFailure>().having(
          (e) => '${e.cause}',
          'cause',
          contains('the server closed the connection'),
        ),
      ),
    );
  });
}
