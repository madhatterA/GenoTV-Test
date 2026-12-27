import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/hls_start.dart';

const _master = '''
#EXTM3U
#EXT-X-VERSION:6
#EXT-X-INDEPENDENT-SEGMENTS
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud1",LANGUAGE="en",NAME="English",AUTOSELECT=YES,DEFAULT=NO,CHANNELS="2",URI="a1/prog_index.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud1",LANGUAGE="fa",NAME="Farsi, dubbed",AUTOSELECT=YES,DEFAULT=YES,CHANNELS="2",URI="a1/fa.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud2",LANGUAGE="en",NAME="English 5.1",DEFAULT=YES,CHANNELS="6",URI="a2/prog_index.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud3",LANGUAGE="en",NAME="Muxed",DEFAULT=YES
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="sub1",LANGUAGE="en",NAME="English",DEFAULT=YES,URI="s1/en/prog_index.m3u8"
#EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=2168183,BANDWIDTH=2177116,CODECS="avc1.640020,mp4a.40.2",RESOLUTION=960x540,AUDIO="aud1",SUBTITLES="sub1"
v5/prog_index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=8001851,CODECS="avc1.64002a,mp4a.40.2",RESOLUTION=1920x1080,AUDIO="aud1",SUBTITLES="sub1"
v9/prog_index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=8500000,CODECS="avc1.64002a,ac-3",RESOLUTION=1920x1080,AUDIO="aud2",SUBTITLES="sub1"
https://cdn.example/v9b/prog_index.m3u8
#EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=187492,URI="v9/iframe_index.m3u8"
''';

void main() {
  final base = Uri.parse('https://media.example/hls/master.m3u8');

  test('a master playlist parses into variants and URI renditions', () {
    final m = parseHlsMaster(_master, base)!;
    expect(m.variants.map((v) => v.uri.toString()), [
      'https://media.example/hls/v5/prog_index.m3u8',
      'https://media.example/hls/v9/prog_index.m3u8',
      'https://cdn.example/v9b/prog_index.m3u8',
    ]);
    expect(m.audio['aud1']!.map((a) => a.name), ['English', 'Farsi, dubbed']);
    expect(m.audio.containsKey('aud3'), isFalse, reason: 'muxed rendition has no URI');
    expect(m.subtitles['sub1']!.single.uri.toString(), 'https://media.example/hls/s1/en/prog_index.m3u8');
  });

  test('a media playlist is not a master', () {
    expect(parseHlsMaster('#EXTM3U\n#EXTINF:6,\nseg0.ts\n#EXT-X-ENDLIST\n', base), isNull);
  });

  test('the start variant is the one closest to 720p, its audio group default first', () {
    final m = parseHlsMaster(_master, base)!;
    // 540p is 180 away, both 1080p are 360 away.
    final v = pickVariant(m);
    expect(v.height, 540);
    expect(audioFor(m, v).map((a) => a.name), ['Farsi, dubbed', 'English']);
    expect(audioFor(m, m.variants[2]).map((a) => a.name), ['English 5.1']);
  });

  test('the pick prefers the lower height on a tie and the higher bandwidth among equals', () {
    HlsVariant v(int h, int bw) => HlsVariant(uri: base, bandwidth: bw, height: h);
    HlsMaster m(List<HlsVariant> vs) => HlsMaster(vs, const {}, const {});
    expect(pickVariant(m([v(1080, 5), v(720, 3), v(480, 1)])).height, 720);
    expect(pickVariant(m([v(1080, 5), v(360, 1)])).height, 360); // 360 vs 360 away, the lower
    final pick = pickVariant(m([v(720, 3), v(720, 6), v(1080, 8)]));
    expect(pick.bandwidth, 6);
  });

  test('without RESOLUTION the middle bandwidth is picked; a single variant is that variant', () {
    HlsVariant v(int bw) => HlsVariant(uri: base, bandwidth: bw);
    HlsMaster m(List<HlsVariant> vs) => HlsMaster(vs, const {}, const {});
    expect(pickVariant(m([v(8), v(1), v(3), v(5), v(2)])).bandwidth, 3);
    expect(pickVariant(m([v(8)])).bandwidth, 8);
    expect(parseHlsMaster('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900\nlow.m3u8\n', base)!.variants.single.height, isNull);
  });

  test('the playlist handed to mpv holds only the start variant and its audio, default first, URIs absolute', () {
    final m = parseHlsMaster(_master, base)!;
    final text = buildHlsMaster(m.variants[0], audioFor(m, m.variants[0]));
    expect(text.split('\n'), [
      '#EXTM3U',
      '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud1",LANGUAGE="fa",NAME="Farsi, dubbed",DEFAULT=YES,AUTOSELECT=YES,URI="https://media.example/hls/a1/fa.m3u8"',
      '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud1",LANGUAGE="en",NAME="English",DEFAULT=NO,AUTOSELECT=YES,URI="https://media.example/hls/a1/prog_index.m3u8"',
      '#EXT-X-STREAM-INF:BANDWIDTH=2177116,AUDIO="aud1"',
      'https://media.example/hls/v5/prog_index.m3u8',
      '',
    ]);
    // The result is itself a master playlist FFmpeg and this parser read back.
    final back = parseHlsMaster(text, base)!;
    expect(back.variants.single.uri, m.variants[0].uri);
    expect(back.audio['aud1']!.map((a) => a.name), ['Farsi, dubbed', 'English']);
  });

  test('the codec set is the codec families, in order-free form', () {
    final m = parseHlsMaster(_master, base)!;
    expect(m.variants.map((v) => v.codecSet), ['avc1,mp4a', 'avc1,mp4a', 'ac-3,avc1']);
  });

  group('resolveHlsStart', () {
    late HttpServer server;
    late Directory dir;
    final paths = <String>[];

    setUp(() async {
      paths.clear();
      dir = await Directory.systemTemp.createTemp('hls-start-test');
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        paths.add(req.uri.path);
        final muxed = req.uri.path == '/muxed.m3u8';
        req.response.write(muxed
            ? '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900,RESOLUTION=1280x720\nv.m3u8\n'
            : _master);
        await req.response.close();
      });
    });
    tearDown(() async {
      await server.close(force: true);
    });

    test('reads only the master (no variant playlist) and writes the one-variant master', () async {
      final url = Uri.parse('http://127.0.0.1:${server.port}/hls/master.m3u8');
      final start = (await resolveHlsStart(url, tempDir: dir))!;
      expect(paths, ['/hls/master.m3u8']);
      expect(start.playUri.isScheme('file'), isTrue);
      expect(start.note, contains('(540p) of 3'));
      expect(start.subtitles.single.name, 'English');
      expect(start.variant.bandwidth, 2177116);
      final text = File.fromUri(start.playUri).readAsStringSync();
      // Subtitle renditions are downloaded by the app (hls_subtitles.dart), never opened by FFmpeg.
      expect(text, contains('#EXT-X-STREAM-INF:BANDWIDTH=2177116,AUDIO="aud1"\n'));
      expect(text, isNot(contains('SUBTITLES')));
      expect('#EXT-X-STREAM-INF'.allMatches(text), hasLength(1));
    });

    test('a variant with its audio muxed in plays by its own URL', () async {
      final url = Uri.parse('http://127.0.0.1:${server.port}/muxed.m3u8');
      final start = (await resolveHlsStart(url, tempDir: dir))!;
      expect(start.playUri.toString(), 'http://127.0.0.1:${server.port}/v.m3u8');
    });
  });

  test('H5: with a measured speed the start variant is the best that fits 0.7 of it; 720p stays the unknown default', () {
    HlsVariant v(int h, int bw) => HlsVariant(uri: Uri.parse('http://h/$h.m3u8'), bandwidth: bw, height: h);
    final master = HlsMaster([v(360, 1000000), v(720, 3000000), v(1080, 8000000)], const {}, const {});
    expect(pickVariant(master, speed: 20e6).height, 1080);
    expect(pickVariant(master, speed: 5e6).height, 720); // 0.7 x 5 = 3.5 Mbit/s
    expect(pickVariant(master, speed: 4e6).height, 360); // 0.7 x 4 = 2.8 Mbit/s: 720p does not fit
    expect(pickVariant(master, speed: 100e3).height, 360, reason: 'nothing fits: the lowest');
    expect(pickVariant(master).height, 720);
    rememberHlsSpeed('cdn.example', 9e6);
    expect(knownHlsSpeed('cdn.example'), 9e6);
    expect(knownHlsSpeed('other.example'), isNull);
  });

  test('H6: the master playlist read is retried once before it fails', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var reads = 0;
    var failures = 1;
    server.listen((req) async {
      reads++;
      if (failures > 0) {
        failures--;
        req.response.statusCode = HttpStatus.serviceUnavailable;
      } else {
        req.response.write('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000,RESOLUTION=1280x720\nv.m3u8\n');
      }
      await req.response.close();
    });
    final dir = await Directory.systemTemp.createTemp('hls-retry');
    final uri = Uri.parse('http://127.0.0.1:${server.port}/m.m3u8');
    final start = await resolveHlsStart(uri, tempDir: dir, retryAfter: Duration.zero);
    expect(start, isNotNull);
    expect(reads, 2);
    failures = 2;
    reads = 0;
    await expectLater(resolveHlsStart(uri, tempDir: dir, retryAfter: Duration.zero), throwsA(isA<HttpException>()));
    expect(reads, 2, reason: 'one retry, then the error');
  });

  group('S51: persisted HLS bandwidth with 7-day decay and cold-start 4K cap', () {
    tearDown(() {
      configureHlsBandwidthStore(null);
      clearKnownHlsSpeeds();
    });

    test('persists bandwidth across simulated restart and decays/expires after 7 days', () async {
      final dir = await Directory.systemTemp.createTemp('hls-bw-store-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/hls_bandwidth.json');
      final t0 = DateTime.utc(2026, 12, 1, 12, 0, 0);

      final store1 = HlsBandwidthStore(file);
      configureHlsBandwidthStore(store1);
      rememberHlsSpeed('cdn.persisted.example', 20e6, now: t0);
      await store1.save();

      // Simulate cold process restart with fresh store & cleared memory cache.
      configureHlsBandwidthStore(null);
      clearKnownHlsSpeeds();
      final store2 = HlsBandwidthStore(file);
      await store2.load(now: t0.add(const Duration(hours: 6)));
      configureHlsBandwidthStore(store2);

      // Fresh (< 1 day): exact reading restored.
      expect(
        knownHlsSpeed('cdn.persisted.example', now: t0.add(const Duration(hours: 6))),
        closeTo(20e6, 1),
      );
      // Mid-window (4 days): decayed smoothly between 50% and 100%.
      final decayed = knownHlsSpeed(
        'cdn.persisted.example',
        now: t0.add(const Duration(days: 4)),
      )!;
      expect(decayed, lessThan(20e6));
      expect(decayed, greaterThan(10e6));
      // Expired (>= 7 days): returns null (falls back to cold-start cap).
      expect(
        knownHlsSpeed('cdn.persisted.example', now: t0.add(const Duration(days: 7))),
        isNull,
      );
    });

    test('cold start without fresh estimate caps below heavy 4K streams; warm start allows 4K', () {
      HlsVariant v(int h, int bw) =>
          HlsVariant(uri: Uri.parse('http://h/${h}p_$bw.m3u8'), bandwidth: bw, height: h);
      final master = HlsMaster(
        [
          v(1080, 5000000),
          v(1080, 12000000),
          v(2160, 25000000),
        ],
        const {},
        const {},
      );
      final cold = pickVariant(master);
      expect(cold.height, lessThanOrEqualTo(1080));
      expect(cold.bandwidth, lessThanOrEqualTo(coldStartMaxBandwidth));
      expect(cold.bandwidth, 5000000);

      // With a fresh persisted 45 Mbps reading, warm start jumps straight to 4K.
      final warm = pickVariant(master, speed: 45e6);
      expect(warm.height, 2160);
    });
  });
}
