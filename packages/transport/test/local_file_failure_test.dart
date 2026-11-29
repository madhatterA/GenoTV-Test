import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';

void main() {
  test('each local file failure carries its own code', () async {
    final dir = Directory.systemTemp.createTempSync('local_failure_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final empty = File('${dir.path}/empty.mkv')..createSync();
    final codes = <String>[];
    for (final uri in [
      Uri.parse('content://media/1'),
      Uri.file('${dir.path}/missing.mkv'),
      dir.uri,
      empty.uri,
    ]) {
      try {
        await LocalFileHandle.open(uri);
        fail('opening $uri should have failed');
      } on LocalTransportFailure catch (failure) {
        codes.add(failure.code);
      }
    }
    expect(codes, [
      'transport.local.unsupported_uri',
      'transport.local.not_found',
      'transport.local.not_readable',
      'transport.local.empty',
    ]);
  });
}
