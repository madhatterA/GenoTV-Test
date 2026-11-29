import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:genotv_test/journey/journey_core.dart' show StepNotRun;
import 'package:genotv_test/journey/link_check.dart';
import 'package:genotv_test/journey/media_sources.dart';

void main() {
  test('probeLink: start and end ranges pass; 404, web page, no ranges and dead host fail', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) {
      switch (r.uri.path) {
        case '/ok':
          r.response
            ..statusCode = 206
            ..headers.set('content-range', 'bytes 0-${probeBytes - 1}/${probeBytes * 10}')
            ..add(List.filled(probeBytes, 7));
        case '/small':
          r.response.add(List.filled(1000, 7));
        case '/norange':
          r.response.add(List.filled(probeBytes, 7));
        case '/html':
          r.response.headers.contentType = ContentType.html;
          r.response.write('<html>virus scan warning</html>');
        default:
          r.response.statusCode = 404;
      }
      r.response.close();
    });
    final base = 'http://127.0.0.1:${server.port}';
    expect(await probeLink('$base/ok'), isNull);
    expect(await probeLink('$base/missing'), 'HTTP 404');
    expect(await probeLink('$base/html'), contains('web page'));
    expect(await probeLink('$base/small'), isNull);
    expect(await probeLink('$base/norange'), contains('end of file: no file size'));
    await server.close(force: true);
    expect(await probeLink('$base/ok'), isNotNull);
  });

  test('sourcesOf / r2PublicUrlFor: public R2 URL normalization and empty override', () {
    addTearDown(() => r2PublicUrlOverride = null);
    r2PublicUrlOverride = 'https://fixtures.example.com';
    expect(
      sourcesOf('hevc'),
      ['https://fixtures.example.com/test_media/${bucketFiles['hevc']}'],
    );
    expect(
      r2PublicUrlFor('a b.mp4', baseUrl: 'https://cdn.example.com/'),
      'https://cdn.example.com/test_media/a%20b.mp4',
    );
    expect(
      r2PublicUrlFor('a b.mp4', baseUrl: 'https://cdn.example.com/test_media/'),
      'https://cdn.example.com/test_media/a%20b.mp4',
    );
    expect(
      r2PublicUrlFor('a b.mp4', baseUrl: 'https://cdn.example.com/test_media'),
      'https://cdn.example.com/test_media/a%20b.mp4',
    );
    expect(r2PublicUrlFor('a b.mp4', baseUrl: ''), isNull);

    r2PublicUrlOverride = 'https://cdn.example.com/test_media/';
    expect(sourcesOf('dv5'), ['https://cdn.example.com/test_media/${bucketFiles['dv5']}']);
  });

  test('working(): public URL priority, dedupe, failed links dropped, at most 10 at once', () async {
    addTearDown(() => r2PublicUrlOverride = null);
    r2PublicUrlOverride = 'https://r2.test';
    var running = 0, most = 0;
    final probed = <String>[];
    final check = LinkCheck(
      (_) {},
      sources: (key) => switch (key) {
        'hevc' => ['https://r2.test/${bucketFiles['hevc']}', 'https://backup.test/${bucketFiles['hevc']}'],
        'h264' => ['https://r2.test/fail_first.mp4', 'https://backup.test/${bucketFiles['h264']}'],
        _ => sourcesOf(key),
      },
      probe: (url) async {
        probed.add(url);
        most = (++running) > most ? running : most;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        running--;
        return url.contains('fail_first') ? 'HTTP 500' : null;
      },
    );
    unawaited(check.run());
    final hevc = await check.working('hevc');
    expect(hevc, ['https://r2.test/${bucketFiles['hevc']}', 'https://backup.test/${bucketFiles['hevc']}']);
    final h264 = await check.working('h264');
    expect(h264, ['https://backup.test/${bucketFiles['h264']}']);
    await expectLater(check.working('torrent'), throwsA(isA<StepNotRun>()));
    // Shared bucket files (e.g. ac3/mpeg2_1080i) are deduplicated across keys.
    expect(probed.length, probed.toSet().length);
    expect(probed.where((u) => u.endsWith('/${bucketFiles['ac3']}')).length, 1);
    expect(most, lessThanOrEqualTo(10));
    expect(check.summary(), allOf(contains('links work'), contains('failed: https://r2.test/fail_first.mp4')));
  });

  test('working(): every link failing is NOT RUN (network) naming the reasons', () async {
    addTearDown(() => r2PublicUrlOverride = null);
    r2PublicUrlOverride = 'https://r2.test';
    final check = LinkCheck(
      (_) {},
      probe: (_) async => 'HTTP 403',
    );
    unawaited(check.run());
    await expectLater(
      check.working('dv5'),
      throwsA(isA<StepNotRun>().having((e) => e.reason, 'reason', contains('HTTP 403'))),
    );
  });

  test('working(): empty R2 URL throws StepNotRun', () async {
    addTearDown(() => r2PublicUrlOverride = null);
    r2PublicUrlOverride = '';
    final check = LinkCheck((_) {}, sources: (key) => sourcesOf(key));
    unawaited(check.run());
    await expectLater(
      check.working('dv5'),
      throwsA(isA<StepNotRun>().having((e) => e.reason, 'reason', contains('has no link in this build'))),
    );
  });
}
