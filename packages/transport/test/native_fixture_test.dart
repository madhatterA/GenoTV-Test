import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'harness/native_fixture.dart';

void main() {
  test(
    'fixture teardown ends an orphan child before removing its files',
    () async {
      Directory? child;
      Process? process;
      // Registered first, so this checks the completed owner teardown.
      addTearDown(() async {
        if (child != null) expect(await child.parent.exists(), isFalse);
        if (process != null) expect(await process.exitCode, isNot(0));
      });
      process = await startNativeFixture([
        '-c',
        'import tempfile,sys; print(tempfile.mkdtemp(), flush=True); sys.stdin.read()',
      ]);
      final path = await process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first;
      child = Directory(path);
      expect(await child.exists(), isTrue);
    },
  );
}
