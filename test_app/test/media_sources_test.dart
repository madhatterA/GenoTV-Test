import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:genotv_test/journey/media_sources.dart';

Directory _repoRoot() {
  var dir = Directory.current;
  for (var i = 0; i < 4; i++) {
    if (File('${dir.path}/app/pubspec.yaml').existsSync() &&
        File('${dir.path}/test_app/pubspec.yaml').existsSync()) {
      return dir;
    }
    dir = dir.parent;
  }
  throw StateError('Could not locate repository root from ${Directory.current.path}');
}

final _b2Token = '${'backblaze'}b2';

void main() {
  test('empty or whitespace GENOTV_R2_PUBLIC_URL still resolves every clip to Cloudflare R2 HTTPS', () {
    addTearDown(() => r2PublicUrlOverride = null);
    expect(isCloudflareR2PublicUrl(defaultR2PublicUrl), isTrue);
    expect(bucketFiles.length, greaterThanOrEqualTo(35));

    for (final emptyOverride in [null, '', '   ', '\n\t']) {
      r2PublicUrlOverride = emptyOverride;
      for (final key in bucketFiles.keys) {
        final urls = sourcesOf(key);
        expect(urls, hasLength(1), reason: 'key "$key" must resolve when override is ${jsonEncode(emptyOverride)}');
        final url = urls.single;
        expect(
          isCloudflareR2PublicUrl(url),
          isTrue,
          reason: 'key "$key" resolved to non-R2 URL: $url',
        );
        expect(url, startsWith('$defaultR2PublicUrl/test_media/'));
        expect(url.toLowerCase(), isNot(contains(_b2Token)));
      }
    }
  });

  test('sourcesOf rejects B2, plain HTTP, and non-R2 external hosts', () {
    addTearDown(() => r2PublicUrlOverride = null);
    final disallowed = [
      'https://f005.$_b2Token.com/file/genotv-test',
      'https://s3.us-west-004.$_b2Token.com/genotv',
      'https://example.com/clips',
      'http://pub-4d78ad69207b4443a6e9f16ac3a9d381.r2.dev',
      'https://user:pass@pub-4d78ad69207b4443a6e9f16ac3a9d381.r2.dev',
      'https://pub-4d78ad69207b4443a6e9f16ac3a9d381.r2.dev?sig=123',
    ];
    for (final bad in disallowed) {
      r2PublicUrlOverride = bad;
      expect(sourcesOf('h264'), isEmpty, reason: 'disallowed URL should be rejected: $bad');
      expect(r2PublicUrlFor(bucketFiles['h264']!, baseUrl: bad), isNull);
    }
  });

  test('media_sources.dart and tool/test_clips/clips.json use Cloudflare R2 HTTPS URLs only (zero B2)', () {
    final root = _repoRoot();
    final mediaSourcesText =
        File('${root.path}/test_app/lib/journey/media_sources.dart').readAsStringSync();
    expect(mediaSourcesText.toLowerCase(), isNot(contains(_b2Token)));

    final clipsFile = File('${root.path}/tool/test_clips/clips.json');
    expect(clipsFile.existsSync(), isTrue);
    final clipsRaw = clipsFile.readAsStringSync();
    expect(clipsRaw.toLowerCase(), isNot(contains(_b2Token)));

    final clips = jsonDecode(clipsRaw) as Map<String, dynamic>;
    expect(clips.length, greaterThanOrEqualTo(35));
    for (final entry in clips.entries) {
      final source = (entry.value as Map<String, dynamic>)['source'] as String;
      expect(
        isCloudflareR2PublicUrl(source),
        isTrue,
        reason: 'clips.json key "${entry.key}" must use Cloudflare R2 HTTPS URL: $source',
      );
    }
  });
}
