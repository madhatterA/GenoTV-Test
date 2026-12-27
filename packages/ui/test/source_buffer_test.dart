import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/src/player/source_buffer.dart';

SourceStatus _status(RangeSet ranges, int total) => SourceStatus(
  state: SourceState.ready,
  available: ranges,
  totalBytes: total,
  bytesPerSecond: 0,
  peersOrConnections: 1,
);

void main() {
  const duration = Duration(minutes: 100);

  test('half-downloaded file: rail ahead matches the 50 percent in Info', () {
    final ranges = RangeSet.empty().add(const ByteRange(0, 499));
    final ahead = bufferedAheadFromSource(
      position: const Duration(minutes: 1),
      duration: duration,
      status: _status(ranges, 1000),
      engineAhead: const Duration(seconds: 20),
    );
    expect(ahead, const Duration(minutes: 49));
  });

  test('engine buffer wins when the transport knows less', () {
    final ahead = bufferedAheadFromSource(
      position: const Duration(minutes: 10),
      duration: duration,
      status: _status(RangeSet.empty(), 1000),
      engineAhead: const Duration(seconds: 20),
    );
    expect(ahead, const Duration(seconds: 20));
  });

  test('no status falls back to the engine value', () {
    expect(
      bufferedAheadFromSource(
        position: Duration.zero,
        duration: duration,
        status: null,
        engineAhead: const Duration(seconds: 5),
      ),
      const Duration(seconds: 5),
    );
  });

  test('while buffering, a stale engine figure does not show cached time', () {
    final ahead = bufferedAheadFromSource(
      position: const Duration(minutes: 10),
      duration: duration,
      status: _status(RangeSet.empty().add(const ByteRange(0, 49)), 1000),
      engineAhead: const Duration(seconds: 30),
      buffering: true,
    );
    expect(ahead, Duration.zero);
  });

  group('S32: downloadedFractionsFromSource (RangeSet distinct from bufferedAhead)', () {
    test('normalizes multi-segment RangeSet over totalBytes into [0, 1] spans', () {
      final ranges = RangeSet.empty()
          .add(const ByteRange(0, 99))
          .add(const ByteRange(500, 749))
          .add(const ByteRange(900, 999));
      final spans = downloadedFractionsFromSource(_status(ranges, 1000));
      expect(spans, hasLength(3));
      expect(spans[0].start, closeTo(0.0, 1e-6));
      expect(spans[0].end, closeTo(0.1, 1e-6));
      expect(spans[1].start, closeTo(0.5, 1e-6));
      expect(spans[1].end, closeTo(0.75, 1e-6));
      expect(spans[2].start, closeTo(0.9, 1e-6));
      expect(spans[2].end, closeTo(1.0, 1e-6));
    });

    test('returns empty list when status or totalBytes is unavailable', () {
      expect(downloadedFractionsFromSource(null), isEmpty);
      expect(
        downloadedFractionsFromSource(
          SourceStatus(
            state: SourceState.ready,
            available: RangeSet.empty().add(const ByteRange(0, 99)),
            totalBytes: null,
            bytesPerSecond: 0,
            peersOrConnections: 0,
          ),
        ),
        isEmpty,
      );
    });
  });
}
