import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

// Owner rule 2026-10-29: https first, http fallback, certificates never block.
// Loopback is normally exempt; the tests switch that off to use local servers.
Future<String> _get(Uri url) async {
  final client = HttpClient();
  try {
    final res = await (await client.getUrl(url)).close();
    return (await res.transform(const SystemEncoding().decoder).join()).trim();
  } finally {
    client.close(force: true);
  }
}

void main() {
  late Directory dir;
  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('net-policy-');
    final made = await Process.run('openssl', [
      'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', //
      '${dir.path}/k.pem', '-out', '${dir.path}/c.pem', '-days', '1',
      '-subj', '/CN=localhost',
    ]);
    expect(made.exitCode, 0);
    installNetworkPolicy(isLocal: (_) => false);
  });
  tearDownAll(() async {
    HttpOverrides.global = null;
    await dir.delete(recursive: true);
  });

  Future<HttpServer> serve(String body, {required bool tls}) async {
    final server = tls
        ? await HttpServer.bindSecure(
            InternetAddress.loopbackIPv4,
            0,
            SecurityContext()
              ..useCertificateChain('${dir.path}/c.pem')
              ..usePrivateKey('${dir.path}/k.pem'),
          )
        : await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) async {
      r.response.write(body);
      await r.response.close();
    });
    addTearDown(() => server.close(force: true));
    return server;
  }

  test(
    'https is tried first and a self-signed certificate is accepted',
    () async {
      final s = await serve('over-https', tls: true);
      expect(
        await _get(Uri.parse('http://127.0.0.1:${s.port}/')),
        'over-https',
      );
    },
  );

  test('https cannot connect: falls back to http', () async {
    final s = await serve('over-http', tls: false);
    expect(await _get(Uri.parse('http://127.0.0.1:${s.port}/')), 'over-http');
  });

  test(
    'httpsFirstUri upgrades a TLS host, keeps a plain one, skips LAN',
    () async {
      final tls = await serve('x', tls: true);
      final plain = await serve('x', tls: false);
      expect(
        (await httpsFirstUri(
          Uri.parse('http://127.0.0.1:${tls.port}/a'),
          isLocal: (_) => false,
        )).scheme,
        'https',
      );
      final p = Uri.parse('http://127.0.0.1:${plain.port}/a');
      expect(await httpsFirstUri(p, isLocal: (_) => false), p);
      expect(
        await httpsFirstUri(Uri.parse('http://192.168.1.5/a')),
        Uri.parse('http://192.168.1.5/a'),
      );
    },
  );
}
