import 'dart:math' as math;

import 'package:contracts/contracts.dart';

import 'playback_budget.dart';

const _mib = 1024 * 1024;

/// HybridDiskIo allocates a complete piece on the first partial write.
/// Its hard ceiling is twice the ring, including writes still in progress.
/// Leave space for metadata and for copies of two pieces across a read.
final class TorrentPlaybackBudget {
  TorrentPlaybackBudget(this.ledger)
    : _lease = ledger.open(PlaybackWriter.transport);

  final PlaybackLedger ledger;
  final PlaybackLease _lease;
  static const metadata = 4 * _mib;
  static const minimum = 24 * _mib;
  late final int _grant;

  int reserve({required int? totalRam, required int? resident}) {
    final sample = PlaybackCapacity(
      sampledAt: ledger.now,
      volume: 'media',
      totalRam: totalRam,
      rss: resident,
      portableFallback: true,
      ceiling: ledger.ceilingFor(96 * _mib),
      pressure: ledger.activePressureCap,
    );
    final target = sample.ramAllowance(ledger.promisedRam) * 3 ~/ 4;
    _grant = _lease
        .reserve(
          sample,
          ram: math.max(0, target - ledger.promisedRam),
          minimumRam: minimum,
        )
        .ram;
    if (_grant < minimum) _insufficient(minimum);
    return ringFor(_mib);
  }

  /// Eight pieces must fit without increasing the provisional reservation.
  int ringFor(int pieceLength) {
    if (pieceLength <= 0) throw const TransportFailure.torrentNoMetadata();
    final copies = 4 * math.max<int>(_mib, pieceLength);
    final needed = metadata + copies + 16 * pieceLength;
    if (needed > _grant) _insufficient(needed);
    return ((_grant - metadata - copies) ~/ (2 * pieceLength)) * pieceLength;
  }

  Never _insufficient(int bytes) => throw TransportFailure.engineUnavailable(
    cause:
        'Torrent playback requires at least ${(bytes / _mib).ceil()} MiB '
        'of available cache memory. Close other streams and try again.',
  );

  void close() => _lease.close();
}
