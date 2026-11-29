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
}
