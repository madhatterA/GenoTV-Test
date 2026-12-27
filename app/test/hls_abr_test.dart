// The hls.js ABR port (lib/hls_abr.dart) against values worked out by hand from hls.js 1.4.10's formulas.
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/hls_abr.dart';
import 'package:video_player/hls_start.dart';

void main() {
  group('EWMA and bandwidth estimator', () {
    test('one sample returns itself; two samples weigh by the half-life (3 s: 100 then 200 -> 155.75)', () {
      final one = Ewma(3)..sample(1, 100);
      expect(one.estimate, closeTo(100, 1e-9));
      final two = Ewma(3)
        ..sample(1, 100)
        ..sample(1, 200);
      expect(two.estimate, closeTo(155.7507, 1e-3));
    });

    test('default 500 kbit/s until a sample, then the lower of fast (3 s) and slow (9 s)', () {
      final e = BandwidthEstimator();
      expect(e.canEstimate, isFalse);
      expect(e.estimate, 5e5);
      expect(e.ttfbMs, 100);
      e.sample(1000, 125000); // 1 Mbit/s
      expect(e.estimate, closeTo(1e6, 1));
      e.sample(1000, 375000); // 3 Mbit/s: fast 2.115e6, slow 2.038e6 -> the slow one
      expect(e.estimate, closeTo(2038489, 1));
    });

    test('a load shorter than 50 ms counts as 50 ms; the first-byte wait has its own average', () {
      final e = BandwidthEstimator()..sample(10, 1000);
      expect(e.estimate, closeTo(160000, 1));
      e.sampleTtfb(100);
      expect(e.ttfbMs, closeTo(100, 1e-6));
    });
  });

  group('HlsAbr: switch only on real stalls', () {
    HlsVariant v(int bw, {String codecs = 'avc1.1,mp4a.40.2'}) => HlsVariant(uri: Uri.parse('https://x/$bw.m3u8'), bandwidth: bw, codecs: codecs);
    final levels = [v(3000000), v(500000), v(1000000), v(6000000)]; // unsorted on purpose
    Duration s(int sec) => Duration(seconds: sec);

    HlsAbr abr(int start, {double mbit = 8}) {
      final a = HlsAbr(levels, levels.firstWhere((l) => l.bandwidth == start));
      for (var i = 0; i < 4; i++) {
        a.onSample((mbit * 125000).round(), 1000, 50);
      }
      return a;
    }

    AbrMove? at(HlsAbr a, int sec, {double buffer = 10, bool buffering = false}) =>
        a.evaluate(now: s(sec), bufferSec: buffer, buffering: buffering);

    test('levels are sorted by bitrate and the start level is the given variant', () {
      final a = abr(1000000);
      expect(a.current, 1);
      expect(a.levels.map((l) => l.bandwidth), [500000, 1000000, 3000000, 6000000]);
    });

    test('a stall of 3 s (buffering, nothing buffered) switches one level down', () {
      final a = abr(3000000);
      expect(at(a, 10, buffer: 0, buffering: true), isNull);
      expect(at(a, 12, buffer: 0, buffering: true), isNull);
      final move = at(a, 13, buffer: 0, buffering: true)!;
      expect((move.kind, a.levels[move.to].bandwidth), ('stall-down', 1000000));
    });

    test('a short stall, or buffering with data still buffered, does not switch', () {
      final a = abr(3000000);
      expect(at(a, 10, buffer: 0, buffering: true), isNull);
      expect(at(a, 12, buffer: 0, buffering: true), isNull);
      expect(at(a, 13, buffer: 5), isNull); // data again: the stall is over
      expect(at(a, 14, buffer: 0, buffering: true), isNull); // a new stall starts from zero
      expect(at(a, 20, buffer: 4, buffering: true), isNull); // buffering but not empty
      expect(a.current, 2);
    });

    test('at most one down-switch per 30 s; the lowest level has nowhere to go', () {
      final a = abr(3000000);
      at(a, 10, buffer: 0, buffering: true);
      expect(at(a, 13, buffer: 0, buffering: true)?.kind, 'stall-down');
      expect(at(a, 14, buffer: 0, buffering: true), isNull);
      expect(at(a, 40, buffer: 0, buffering: true), isNull); // stall began at 14: 26 s
      expect(at(a, 44, buffer: 0, buffering: true)?.kind, 'stall-down'); // 31 s after the first
      expect(a.levels[a.current].bandwidth, 500000);
      at(a, 80, buffer: 0, buffering: true);
      expect(at(a, 90, buffer: 0, buffering: true), isNull);
    });

    test('up needs 60 s without a stall and the bandwidth: estimate x 0.7 above the next level', () {
      final a = abr(1000000); // 8 Mbit/s x 0.7 = 5.6 carries 3 Mbit/s
      expect(at(a, 0), isNull);
      expect(at(a, 59), isNull);
      final up = at(a, 60)!;
      expect((up.kind, a.levels[up.to].bandwidth), ('up', 3000000));
      expect(at(a, 119), isNull); // the stable timer restarted with the switch
      expect(at(a, 120)?.kind, isNull); // 5.6 Mbit/s does not carry 6 Mbit/s
      expect(a.levels[a.current].bandwidth, 3000000);
    });

    test('up is refused on a slow link, and a stall restarts the stable timer', () {
      final slow = abr(1000000, mbit: 1.2); // 0.84 Mbit/s: not even the next level up (3 Mbit/s)
      at(slow, 0);
      expect(at(slow, 100), isNull);
      final a = abr(1000000);
      at(a, 0);
      at(a, 50, buffer: 0, buffering: true);
      expect(at(a, 52, buffer: 0, buffering: true), isNull); // stalled 2 s: no switch
      expect(at(a, 60), isNull); // would be 60 s stable, but the stall at 50 restarted it
      expect(at(a, 120)?.kind, 'up');
    });

    test('a level of another codec set is no step', () {
      final all = [v(500000), v(1000000, codecs: 'ac-3,avc1.1'), v(3000000)];
      final a = HlsAbr(all, all[2])..onSample(1000000, 1000, 50);
      at(a, 0, buffer: 0, buffering: true);
      expect(at(a, 3, buffer: 0, buffering: true)?.to, 0);
    });

    test('S51: cold-start capped rendition upshifts smoothly to 4K once stable bandwidth is measured', () {
      final variants = [
        HlsVariant(
          uri: Uri.parse('https://x/720.m3u8'),
          bandwidth: 3000000,
          height: 720,
          codecs: 'avc1.64002a,mp4a.40.2',
        ),
        HlsVariant(
          uri: Uri.parse('https://x/1080.m3u8'),
          bandwidth: 5500000,
          height: 1080,
          codecs: 'avc1.64002a,mp4a.40.2',
        ),
        HlsVariant(
          uri: Uri.parse('https://x/2160.m3u8'),
          bandwidth: 20000000,
          height: 2160,
          codecs: 'avc1.64002a,mp4a.40.2',
        ),
      ];
      final coldStart = pickVariant(HlsMaster(variants, const {}, const {}));
      expect(coldStart.height, 720);
      final a = HlsAbr(variants, coldStart);
      a.estimator.seed(35e6);
      expect(a.estimator.canEstimate, isTrue);
      // Feed high-speed segment completions (~40 Mbps).
      for (var i = 0; i < 4; i++) {
        a.onSample(5000000, 1000, 40);
      }
      expect(at(a, 0), isNull);
      final up1 = at(a, 60)!;
      expect((up1.kind, a.levels[up1.to].height), ('up', 1080));
      final up2 = at(a, 120)!;
      expect((up2.kind, a.levels[up2.to].height), ('up', 2160));
    });
  });
}
