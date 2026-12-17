import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/playback_budget.dart';
import 'package:transport/src/cache/torrent_playback_budget.dart';

const int _mib = 1024 * 1024;
const int _gib = 1024 * _mib;

void main() {
  late PlaybackLedger ledger;

  setUp(() {
    ledger = PlaybackLedger();
  });

  test('2.34 GiB Android TV fallback fits 1.84 MiB, 2.45 MiB and 4 MiB pieces in minimal sliding ring', () {
    final budget = TorrentPlaybackBudget(ledger);
    addTearDown(budget.close);
    budget.reserve(
      totalRam: 2510110720, // 2.34 GiB Android TV from logcat
      resident: 484757504,
    );
    expect(ledger.promisedRam, inInclusiveRange(24 * _mib, 48 * _mib));

    for (final piece in [
      1 * _mib,
      1927168, // 1.84 MiB piece from F6d log
      2569011, // 2.45 MiB piece that caused the 53 MiB refusal
      4 * _mib, // 30 GiB movie piece size
    ]) {
      expect(budget.canFitInRam(piece), isTrue, reason: 'piece=$piece');
      final ring = budget.ringFor(piece);
      expect(ring, greaterThanOrEqualTo(2 * piece));
      expect(ring % piece, 0);
      expect(
        2 * ring + TorrentPlaybackBudget.metadata + TorrentPlaybackBudget.readBuffer,
        lessThanOrEqualTo(budget.grant),
      );
    }
  });

  test('real OS systemAvailable / processAvailable unlocks full 72 MiB grant on 2.34 GiB TV', () {
    final budget = TorrentPlaybackBudget(ledger);
    addTearDown(budget.close);
    budget.reserve(
      totalRam: 2510110720,
      resident: 484757504,
      systemAvailable: 900 * _mib,
    );
    // 3/4 of 96 MiB ceiling = 72 MiB (not capped by 64 MiB fallback).
    expect(budget.grant, 72 * _mib);
    expect(budget.canFitInRam(16 * _mib), isTrue);
    expect(budget.ringFor(16 * _mib), 32 * _mib);
  });

  test('RAM shortfall throws transport.memory.insufficient, never engine.unavailable', () {
    final exhausted = TorrentPlaybackBudget(ledger);
    addTearDown(exhausted.close);
    expect(
      () => exhausted.reserve(totalRam: 2 * _gib, resident: 2 * _gib),
      throwsA(
        isA<TransportFailure>().having(
          (f) => f.code,
          'code',
          'transport.memory.insufficient',
        ),
      ),
    );
    expect(ledger.promisedRam, 0);

    final tight = TorrentPlaybackBudget(ledger);
    addTearDown(tight.close);
    tight.reserve(totalRam: null, resident: null);
    expect(tight.grant, 24 * _mib);
    expect(tight.canFitInRam(16 * _mib), isFalse);
    expect(
      () => tight.ringFor(16 * _mib),
      throwsA(
        isA<TransportFailure>().having(
          (f) => f.code,
          'code',
          'transport.memory.insufficient',
        ),
      ),
    );
  });

  test('reserveDiskWindow keeps partial-piece RAM flat at 8 MiB on low-RAM and 16 MiB on high-RAM', () {
    final lowRam = TorrentPlaybackBudget(ledger);
    expect(
      lowRam.reserveDiskWindow(
        totalRam: 2510110720,
        resident: 484757504,
        systemAvailable: 700 * _mib,
      ),
      8 * _mib,
    );
    expect(ledger.promisedRam, 8 * _mib);
    lowRam.close();
    expect(ledger.promisedRam, 0);

    final highRam = TorrentPlaybackBudget(ledger);
    expect(
      highRam.reserveDiskWindow(
        totalRam: 8 * _gib,
        resident: 400 * _mib,
        systemAvailable: 4 * _gib,
      ),
      16 * _mib,
    );
    expect(ledger.promisedRam, 16 * _mib);
    highRam.close();
    expect(ledger.promisedRam, 0);
  });

  test('reserveDiskWindow rejects measured RAM exhaustion with transport.memory.insufficient', () {
    final exhausted = TorrentPlaybackBudget(ledger);
    addTearDown(exhausted.close);
    expect(
      () => exhausted.reserveDiskWindow(totalRam: 2 * _gib, resident: 2 * _gib),
      throwsA(
        isA<TransportFailure>().having(
          (f) => f.code,
          'code',
          'transport.memory.insufficient',
        ),
      ),
    );
    expect(ledger.promisedRam, 0);
  });
}
