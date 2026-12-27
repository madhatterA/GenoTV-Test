import 'package:flutter_test/flutter_test.dart';
import 'package:playback/src/controller/engine_cache_profile.dart';

const mib = 1024 * 1024;

void main() {
  test('direct, HLS, loopback and local reset every constrained option', () {
    for (final url in [
      'https://host/movie',
      'https://host/master.m3u8',
      'http://127.0.0.1:42/video',
      'file:///movie',
    ]) {
      final profile = EngineCacheProfile(Uri.parse(url), 16 * mib, const {
        'demuxer-max-bytes': '536870912',
        'demuxer-max-back-bytes': '52428800',
        'cache-secs': '3600000',
        'demuxer-readahead-secs': '120',
        'cache-on-disk': 'yes',
      });
      final values = profile.properties;
      expect(values['cache-on-disk'], 'no');
      expect(
        int.parse(values['demuxer-max-bytes']!) +
            int.parse(values['demuxer-max-back-bytes']!),
        lessThanOrEqualTo(16 * mib),
      );
      expect(double.parse(values['cache-secs']!), lessThanOrEqualTo(6));
      expect(
        double.parse(values['demuxer-readahead-secs']!),
        lessThanOrEqualTo(6),
      );
      expect(values['cache-pause'], url.startsWith('https') ? 'yes' : 'no');
      expect(values['cache'], url.startsWith('file') ? 'no' : 'yes');
      expect(profile.mismatch(values), isNull);
      expect(
        profile.mismatch({...values, 'cache-on-disk': 'yes'}),
        'cache-on-disk',
      );
      expect(profile.mismatch({}), isNotNull);
    }
  });

  test('manual lower limits survive updates and aliases cannot bypass disk protection', () {
    final profile =
        EngineCacheProfile(Uri.parse('https://host/movie'), 16 * mib, const {
          'demuxer-max-bytes': '8388608',
          'demuxer-readahead-secs': '1',
        }).update({
          'cache-on-disk': 'yes',
          'cache-secs': '4',
          'cache-pause-wait': '8',
        });
    expect(profile.properties['demuxer-max-bytes'], '8388608');
    expect(double.parse(profile.properties['cache-secs']!), 1);
    expect(
      double.parse(profile.properties['cache-pause-wait']!),
      lessThanOrEqualTo(1),
    );
    expect(EngineCacheProfile.managed('options/cache-on-disk'), isTrue);
    expect(
      EngineCacheProfile.managed('file-local-options/demuxer-max-bytes'),
      isTrue,
    );
    expect(EngineCacheProfile.managed('volume'), isFalse);
    expect(
      () => EngineCacheProfile(Uri.parse('https://host'), 0, const {}),
      throwsStateError,
    );
  });

  test('low-RAM devices (<= 2.5 GiB) cap transport demuxer RAM at <= 24 MiB with cache-on-disk=no', () {
    const gib = 1024 * mib;
    for (final totalRam in [
      2 * gib,
      (2.34 * gib).round(), // 2.34 GiB Android TV baseline
      2560 * mib, // exact 2.5 GiB boundary
    ]) {
      for (final url in [
        'http://127.0.0.1:43215/s/abc/movie.mkv',
        'http://localhost:43215/s/abc/movie.mkv',
        'http://[::1]:43215/s/abc/movie.mkv',
      ]) {
        final profile = EngineCacheProfile(
          Uri.parse(url),
          64 * mib,
          const {
            'demuxer-max-bytes': '536870912',
            'demuxer-max-back-bytes': '52428800',
            'cache-on-disk': 'yes',
          },
          totalRamBytes: totalRam,
        );
        final values = profile.properties;
        final totalDemuxer =
            int.parse(values['demuxer-max-bytes']!) +
            int.parse(values['demuxer-max-back-bytes']!);
        expect(totalDemuxer, lessThanOrEqualTo(24 * mib));
        expect(values['cache-on-disk'], 'no');
        expect(values['cache-pause'], 'no');
        expect(values['cache'], 'yes');

        // Updates preserve the low-RAM totalRamBytes cap.
        final updated = profile.update(const {'demuxer-max-bytes': '134217728'});
        final updatedTotal =
            int.parse(updated.properties['demuxer-max-bytes']!) +
            int.parse(updated.properties['demuxer-max-back-bytes']!);
        expect(updatedTotal, lessThanOrEqualTo(24 * mib));
        expect(updated.properties['cache-on-disk'], 'no');
      }
    }

    // Above 2.5 GiB RAM is not clamped to 24 MiB.
    final highRam = EngineCacheProfile(
      Uri.parse('http://127.0.0.1:43215/movie.mkv'),
      64 * mib,
      const {},
      totalRamBytes: 4 * gib,
    );
    expect(
      int.parse(highRam.properties['demuxer-max-bytes']!) +
          int.parse(highRam.properties['demuxer-max-back-bytes']!),
      64 * mib,
    );

    // Direct non-transport URLs are not clamped by the transport-only cap.
    final directLowRam = EngineCacheProfile(
      Uri.parse('https://cdn.example.net/movie.mkv'),
      48 * mib,
      const {},
      totalRamBytes: 2 * gib,
    );
    expect(
      int.parse(directLowRam.properties['demuxer-max-bytes']!) +
          int.parse(directLowRam.properties['demuxer-max-back-bytes']!),
      48 * mib,
    );
  });
}
