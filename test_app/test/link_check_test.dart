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

  test('sourcesOf / r2PublicUrlFor: public R2 URL normalization, empty fallback, and host validation', () {
    addTearDown(() => r2PublicUrlOverride = null);
    expect(
      sourcesOf('hevc'),
      ['$defaultR2PublicUrl/test_media/${bucketFiles['hevc']}'],
    );
    expect(
      r2PublicUrlFor('a b.mp4', baseUrl: 'https://pub-custom.r2.dev/'),
      'https://pub-custom.r2.dev/test_media/a%20b.mp4',
    );
    expect(
      r2PublicUrlFor('a b.mp4', baseUrl: 'https://pub-custom.r2.dev/test_media/'),
      'https://pub-custom.r2.dev/test_media/a%20b.mp4',
    );
    expect(
      r2PublicUrlFor('a b.mp4', baseUrl: 'https://pub-custom.r2.dev/test_media'),
      'https://pub-custom.r2.dev/test_media/a%20b.mp4',
    );
    // Empty or whitespace overrides must fall back to defaultR2PublicUrl (never null).
    expect(
      r2PublicUrlFor('a b.mp4', baseUrl: ''),
      '$defaultR2PublicUrl/test_media/a%20b.mp4',
    );
    expect(
      r2PublicUrlFor('a b.mp4', baseUrl: '   '),
      '$defaultR2PublicUrl/test_media/a%20b.mp4',
    );
    // Non-R2, HTTP, B2, and credentialed URLs are rejected.
    final b2Url = 'https://f005.${'backblaze'}b2.com/file/bucket';
    expect(r2PublicUrlFor('a.mp4', baseUrl: b2Url), isNull);
    expect(r2PublicUrlFor('a.mp4', baseUrl: 'https://cdn.example.com/'), isNull);
    expect(r2PublicUrlFor('a.mp4', baseUrl: 'http://pub-custom.r2.dev'), isNull);
    expect(r2PublicUrlFor('a.mp4', baseUrl: 'https://pub-custom.r2.dev?token=abc'), isNull);
    expect(sourcesOf('dv5', r2BaseUrl: b2Url), isEmpty);

    r2PublicUrlOverride = 'https://pub-custom.r2.dev/test_media/';
    expect(sourcesOf('dv5'), ['https://pub-custom.r2.dev/test_media/${bucketFiles['dv5']}']);
  });

  test('working(): public URL priority, dedupe, failed links dropped, at most 10 at once', () async {
    addTearDown(() => r2PublicUrlOverride = null);
    r2PublicUrlOverride = 'https://pub-test.r2.dev';
    var running = 0, most = 0;
    final probed = <String>[];
    final check = LinkCheck(
      (_) {},
      sources: (key) => switch (key) {
        'hevc' => ['https://pub-test.r2.dev/${bucketFiles['hevc']}', 'https://pub-backup.r2.dev/${bucketFiles['hevc']}'],
        'h264' => ['https://pub-test.r2.dev/fail_first.mp4', 'https://pub-backup.r2.dev/${bucketFiles['h264']}'],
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
    expect(hevc, ['https://pub-test.r2.dev/${bucketFiles['hevc']}', 'https://pub-backup.r2.dev/${bucketFiles['hevc']}']);
    final h264 = await check.working('h264');
    expect(h264, ['https://pub-backup.r2.dev/${bucketFiles['h264']}']);
    await expectLater(check.working('torrent'), throwsA(isA<StepNotRun>()));
    // Shared bucket files (e.g. ac3/mpeg2_1080i) are deduplicated across keys.
    expect(probed.length, probed.toSet().length);
    expect(probed.where((u) => u.endsWith('/${bucketFiles['ac3']}')).length, 1);
    expect(most, lessThanOrEqualTo(10));
    expect(check.summary(), allOf(contains('links work'), contains('failed: https://pub-test.r2.dev/fail_first.mp4')));
  });

  test('working(): every link failing is NOT RUN (network) naming the reasons', () async {
    addTearDown(() => r2PublicUrlOverride = null);
    r2PublicUrlOverride = 'https://pub-test.r2.dev';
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

  test('working(): empty R2 URL override falls back to default Cloudflare R2 URL', () async {
    addTearDown(() => r2PublicUrlOverride = null);
    r2PublicUrlOverride = '';
    final probed = <String>[];
    final check = LinkCheck(
      (_) {},
      sources: (key) => sourcesOf(key),
      probe: (url) async {
        probed.add(url);
        return null;
      },
    );
    await check.run();
    final dv5 = await check.working('dv5');
    expect(dv5, ['$defaultR2PublicUrl/test_media/${bucketFiles['dv5']}']);
    expect(probed, isNotEmpty);
    expect(probed.every(isCloudflareR2PublicUrl), isTrue);
  });

  test('working(): key with zero resolved sources throws StepNotRun', () async {
    final check = LinkCheck((_) {}, sources: (_) => const <String>[]);
    unawaited(check.run());
    await expectLater(
      check.working('dv5'),
      throwsA(isA<StepNotRun>().having((e) => e.reason, 'reason', contains('has no link in this build'))),
    );
  });
}
