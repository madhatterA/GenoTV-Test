import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';

import 'support/settings_proof.dart';

void main() {
  test(
    'the last 16 MiB are on disk before the slow head download finishes',
    () async {
      final origin = await ProofOrigin.start(
        size: 64 * 1024 * 1024,
        chunkDelay: const Duration(milliseconds: 30),
      );
      final cache = await Directory.systemTemp.createTemp('tail-prefetch-');
      final backend = Aria2FfiBackend();
      addTearDown(() async {
        await backend.stop();
        await origin.close();
        await cache.delete(recursive: true);
      });
      final id = await backend.addDownload(
        SourceSpec(kind: SourceKind.httpUrl, uri: origin.uri),
        '${cache.path}/m.partial',
        totalBytes: origin.size,
        initialWindow: const ByteRange(0, 32 * 1024 * 1024 - 1),
      );
      final tail = ByteRange(origin.size - 16 * 1024 * 1024, origin.size - 1);
      final end = DateTime.now().add(const Duration(seconds: 25));
      var status = await backend.status(id);
      while (!status.available.containsRange(tail) &&
          DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        status = await backend.status(id);
      }
      expect(status.available.containsRange(tail), isTrue);
      expect(
        status.available.containsRange(const ByteRange(0, 32 * 1024 * 1024 - 1)),
        isFalse,
      );
    },
  );
}
