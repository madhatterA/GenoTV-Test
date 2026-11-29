import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Future<String>? _python;

/// A Python that can `import libtorrent` (the seeders need it):
/// `GENOTV_FIXTURE_PYTHON` if set, else the first of python3, python3.14,
/// python3.13, python3.12. None → the test fails at once (never a skip).
Future<String> fixturePython() => _python ??= _findPython();

Future<String> _findPython() async {
  final pinned = Platform.environment['GENOTV_FIXTURE_PYTHON'];
  final candidates = pinned != null && pinned.isNotEmpty
      ? [pinned]
      : ['python3', 'python3.14', 'python3.13', 'python3.12'];
  for (final py in candidates) {
    try {
      final r = await Process.run(py, ['-c', 'import libtorrent']);
      if (r.exitCode == 0) return py;
    } on ProcessException {
      // Not installed: try the next one.
    }
  }
  throw TestFailure(
    'no Python with the libtorrent module (tried: ${candidates.join(', ')}); '
    'install libtorrent for one of them or set GENOTV_FIXTURE_PYTHON',
  );
}

/// Owns child-created caches even when fixture startup or native shutdown fails.
Future<Process> startNativeFixture(
  List<String> arguments, {
  String? workingDirectory,
}) async {
  final root = await Directory.systemTemp.createTemp('transport-fixture-');
  addTearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });
  final process = await Process.start(
    await fixturePython(),
    arguments,
    workingDirectory: workingDirectory,
    environment: {'TMPDIR': root.path, 'TMP': root.path, 'TEMP': root.path},
  );
  addTearDown(() async {
    process.kill(ProcessSignal.sigkill);
    await process.exitCode;
  });
  return process;
}
