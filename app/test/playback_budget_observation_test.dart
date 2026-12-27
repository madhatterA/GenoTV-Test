import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';
import 'package:video_player/playback_budget_observation.dart';

const mib = 1024 * 1024;

void main() {
  test('two sessions share one transport charge but keep independent engine reservations', () {
    var elapsed = Duration.zero;
    final ledger = PlaybackLedger(elapsed: () => elapsed);
    final spec = SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('https://secret-host/video'),
    );
    final one = PlaybackBudgetObservation(ledger, spec, diskCap: 20 * mib);
    final two = PlaybackBudgetObservation(ledger, spec, diskCap: 20 * mib);
    const measured = {
      'totalRam': 4096 * mib,
      'free': 3000 * mib,
      'retained': 2 * mib,
      'writeSafe': 1,
      'allocated': 3 * mib,
    };
    String sample(
      PlaybackBudgetObservation observer, {
      String route = 'range',
    }) => observer.sample(route: route, rss: 256 * mib, storage: measured);
    expect(sample(one), contains('writer=transport'));
    expect(ledger.promisedDisk, 18 * mib);
    expect(ledger.promisedRam, 64 * mib);
    expect(sample(two), isNot(contains('secret-host')));
    expect(ledger.promisedRam, 64 * mib);
    expect(ledger.promisedDisk, 18 * mib);
    one.close();
    expect(ledger.promisedDisk, 18 * mib);
    expect(sample(two), contains('observedDisk=3145728'));
    two.pressure();
    expect(sample(two), contains('pressure'));
    expect(ledger.promisedRam, lessThanOrEqualTo(48 * mib));
    expect(ledger.promisedDisk, 0);
    elapsed = const Duration(minutes: 1);
    expect(sample(two), contains('fallback'));
    expect(ledger.promisedDisk, 18 * mib);
    expect(sample(two, route: 'direct'), isNot(contains('writer=transport')));
    expect(ledger.promisedDisk, 0);
    two.close();
    expect(ledger.promisedRam, 0);
  });

  test(
    'missing measurements, local sources and Minimal never promise disk',
    () {
      final ledger = PlaybackLedger();
      final spec = SourceSpec(
        kind: SourceKind.localFile,
        uri: Uri.file('/private/file'),
      );
      final budget = PlaybackBudgetObservation(ledger, spec, diskCap: 0);
      expect(
        budget.sample(route: 'local', rss: 1, storage: null),
        contains('ram=33554432'),
      );
      expect(ledger.promisedDisk, 0);
      budget.close();
    },
  );
}
