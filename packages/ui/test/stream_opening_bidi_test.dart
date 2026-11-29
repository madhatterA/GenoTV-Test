import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/src/l10n_gen/app_strings_fa.dart';
import 'package:ui/src/player/stream_opening.dart';

void main() {
  test('Persian opening label isolates the size and the speed as LTR runs', () {
    final status = StreamOpeningStatus.from(
      kind: SourceKind.torrentMagnet,
      strings: AppStringsFa(),
      source: SourceStatus(
        state: SourceState.buffering,
        available: RangeSet.empty().add(const ByteRange(0, 5 * 1024 * 1024)),
        totalBytes: 100 * 1024 * 1024,
        bytesPerSecond: 2 * 1024 * 1024,
        peersOrConnections: 3,
      ),
    );
    expect(status.label, contains('⁦'));
    expect(status.label, contains('⁦5.0 MB⁩'));
    expect(status.label, contains('⁦2.0 MB/s⁩'));
    expect(
      '⁦'.allMatches(status.label).length,
      '⁩'.allMatches(status.label).length,
    );
  });
}
