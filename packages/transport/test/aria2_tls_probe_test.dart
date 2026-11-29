import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/http/ffi/aria2_ffi_session.dart';
import 'package:transport/src/http/ffi/aria2_ffi_backend.dart';

// Part 02 p04b: a session created with verifyCertificate:false downloads from
// an HTTPS origin with a self-signed certificate; a default session refuses it.
// Writes PROBE_OUT.
Future<T> _retry<T>(T Function() op) async {
  for (var i = 0; i < 2000; i++) {
    try {
      return op();
    } on Aria2FfiException catch (e) {
      if (e.code != -3) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }
  throw TimeoutException('aria2 busy');
}

/// 'ok' when the download completes, else the failure.
Future<String> _download(
  Aria2FfiSession session,
  Uri uri,
  Directory dir,
  String name,
  Map<String, String> options,
) async {
  final gid = await _retry(
    () => session.addUri(
      uri,
      directory: dir.path,
      output: name,
      options: options,
    ),
  );
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (DateTime.now().isBefore(deadline)) {
    final s = await _retry(() => session.status(gid));
    if (s.failure != null) return 'failed: ${s.failure}';
    if (s.state == 3 ||
        (s.totalLength > 0 && s.completedLength == s.totalLength)) {
      return 'ok ${s.completedLength} bytes';
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  return 'timeout';
}

void main() {
  test('aria2 session-level check-certificate on a self-signed origin', () async {
    final dir = await Directory.systemTemp.createTemp('tls-probe-');
    addTearDown(() => dir.delete(recursive: true));
    final made = await Process.run('openssl', [
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-keyout',
      '${dir.path}/k.pem',
      '-out',
      '${dir.path}/c.pem',
      '-days',
      '1',
      '-subj',
      '/CN=localhost',
    ]);
    expect(made.exitCode, 0, reason: '${made.stderr}');
    final context = SecurityContext()
      ..useCertificateChain('${dir.path}/c.pem')
      ..usePrivateKey('${dir.path}/k.pem');
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      context,
    );
    addTearDown(() => server.close(force: true));
    final payload = List<int>.generate(100000, (i) => i % 251);
    server.listen((r) async {
      r.response
        ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..contentLength = payload.length
        ..add(payload);
      await r.response.close();
    });
    final uri = Uri.parse('https://127.0.0.1:${server.port}/p.bin');
    // Control: the same bytes over plain HTTP download fine in this harness.
    final plain = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => plain.close(force: true));
    plain.listen((r) async {
      r.response
        ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..contentLength = payload.length
        ..add(payload);
      await r.response.close();
    });
    final lines = <String>[];
    final c = Aria2FfiSession(openAria2Library());
    addTearDown(c.dispose);
    lines.add(
      'control plain HTTP: ${await _download(c, Uri.parse('http://127.0.0.1:${plain.port}/p.bin'), dir, 'c.bin', const {})}',
    );
    final a = Aria2FfiSession(openAria2Library(), verifyCertificate: false);
    addTearDown(a.dispose);
    lines.add(
      'session verifyCertificate=false: ${await _download(a, uri, dir, 'a.bin', const {})}',
    );
    final b = Aria2FfiSession(openAria2Library());
    addTearDown(b.dispose);
    lines.add(
      'default (strict) session: ${await _download(b, uri, dir, 'b.bin', const {})}',
    );
    File(Platform.environment['PROBE_OUT'] ?? '${dir.path}/out.txt')
        .writeAsStringSync('${lines.join('\n')}\n');
    expect(lines[0], contains('ok'));
    expect(lines[1], contains('ok 100000'));
    expect(lines[2], contains('failed'));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
