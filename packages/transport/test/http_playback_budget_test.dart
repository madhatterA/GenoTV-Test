import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/http_playback_budget.dart';
import 'package:transport/transport.dart';

const mib = 1024 * 1024;

void main() {
  test('HTTP native hard cap charges full allocated chunks before writing', () {
    final patch = File('tool/aria2_ram_writer.patch').readAsStringSync();
    final guard = patch.indexOf('if (allocated + growth > cap_)');
    expect(guard, greaterThan(0));
    expect(guard, lessThan(patch.indexOf('new unsigned char[kChunkSize]')));
    expect(patch.substring(0, guard), contains('growth += kChunkSize'));
    expect(patch.substring(0, guard), contains('chunks_.size()) * kChunkSize'));
  });

  test('HTTP disk window shrinks to available volume headroom and honors pending promises', () {
    final ledger = PlaybackLedger();
    final first = HttpPlaybackBudget(
      ledger,
      totalRam: 4096 * mib,
      resident: () => 300 * mib,
    );
    final second = HttpPlaybackBudget(
      ledger,
      totalRam: 4096 * mib,
      resident: () => 300 * mib,
    );
    PlaybackGrant plan(HttpPlaybackBudget lease) => lease.plan(
      total: 0x7fffffffffffffff,
      free: 1600 * mib,
      retained: 0,
      speed: 20 * mib,
      cap: 1024 * mib,
    );
    first.beforeProbe();
    final grant = plan(first);
    expect(grant.disk, 64 * mib);
    expect(HttpPlaybackBudget.nativeRing(grant), 8 * mib);
    expect(2 * HttpPlaybackBudget.nativeRing(grant) + HttpPlaybackBudget.flight,
        lessThanOrEqualTo(grant.ram));
    expect(httpWindowAhead(grant.disk, 1024 * mib), 28 * mib);
    second.beforeProbe();
    expect(plan(second).disk, 0);
    expect(ledger.promisedRam, lessThanOrEqualTo(48 * mib));
    second.close();
    first.close();
    expect(ledger.promisedDisk, 0);
    expect(ledger.promisedRam, 0);
  });

  test(
    'HTTP slow or unmeasured disk, Minimal and pressure preserve engine space',
    () {
      for (final speed in [null, 100, 100 * mib]) {
        final ledger = PlaybackLedger();
        final transfer = HttpPlaybackBudget(
          ledger,
          totalRam: null,
          resident: () => 300 * mib,
        );
        transfer.beforeProbe();
        final grant = transfer.plan(
          total: 1024 * mib,
          free: 2048 * mib,
          retained: 0,
          speed: speed,
          cap: speed == 100 * mib ? 0 : null,
        );
        expect(grant.ram, 24 * mib);
        expect(HttpPlaybackBudget.nativeRing(grant), 10 * mib);
        expect(grant.disk, 0);
        ledger.reportPressure();
        final reduced = transfer.plan(
          total: 1024 * mib,
          free: 2048 * mib,
          retained: 0,
          speed: 100 * mib,
          cap: null,
        );
        expect(reduced.ram, 12 * mib);
        expect(HttpPlaybackBudget.nativeRing(reduced), 4 * mib);
        expect(reduced.disk, 0);
        transfer.close();
      }
    },
  );

  test('HTTP measured exhaustion is distinct from a missing probe', () {
    final ledger = PlaybackLedger();
    final lease = HttpPlaybackBudget(
      ledger,
      totalRam: 100 * mib,
      resident: () => 100 * mib,
    );
    expect(lease.beforeProbe, throwsA(isA<TransportFailure>()));
    lease.close();
    expect(ledger.promisedRam, 0);
  });
}
