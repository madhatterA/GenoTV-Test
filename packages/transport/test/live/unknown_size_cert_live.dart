import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/http/ffi/aria2_ffi_backend.dart';
import 'package:transport/src/http/ffi/aria2_ffi_session.dart';
import 'package:transport/transport.dart';

// Part 02 p04b: unknown-size HTTP download through Aria2FfiBackend with
// verifyTls false (insecure session) and true. Run by hand:
// flutter test test/live/unknown_size_cert_live.dart
Future<String> _run(SourceSpec spec, String out, bool verify) async {
  final backend = Aria2FfiBackend(library: openAria2Library());
  try {
    final id = await backend.addDownload(
      spec,
      out,
      options: TransportOptions(verifyTls: verify),
    );
    final end = DateTime.now().add(const Duration(seconds: 20));
    while (DateTime.now().isBefore(end)) {
      final s = await backend.status(id);
      if (s.error != null) return 'failed: ${s.error}';
      final got = s.available.ranges.fold<int>(0, (a, r) => a + r.length);
      if (got >= 1000000) return 'ok $got bytes';
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    return 'timeout';
  } finally {
    await backend.stop();
  }
}

void main() {
  test('self-signed origin, unknown size: Don\'t verify ok, Verify fails', () async {
    final dir = await Directory.systemTemp.createTemp('cert-live-');
    addTearDown(() => dir.delete(recursive: true));
    final made = await Process.run('openssl', [
      'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', //
      '${dir.path}/k.pem', '-out', '${dir.path}/c.pem', '-days', '1',
      '-subj', '/CN=localhost',
    ]);
    expect(made.exitCode, 0);
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      SecurityContext()
        ..useCertificateChain('${dir.path}/c.pem')
        ..usePrivateKey('${dir.path}/k.pem'),
    );
    addTearDown(() => server.close(force: true));
    final payload = List<int>.generate(2000000, (i) => i % 251);
    server.listen((r) async {
      // No Content-Length: unknown size, chunked.
      r.response.add(payload);
      await r.response.close();
    });
    final spec = SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('https://127.0.0.1:${server.port}/p.bin'),
    );
    final lax = await _run(spec, '${dir.path}/lax.bin', false);
    final strict = await _run(spec, '${dir.path}/strict.bin', true);
    // ignore: avoid_print
    print('LOCAL unknown-size verify=false: $lax\nLOCAL unknown-size verify=true: $strict');
    expect(lax, startsWith('ok'));
    expect(strict, startsWith('failed'));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
