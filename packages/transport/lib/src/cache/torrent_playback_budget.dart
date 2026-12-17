import 'dart:math' as math;

import 'package:contracts/contracts.dart';

import 'playback_budget.dart';

const _mib = 1024 * 1024;

/// HybridDiskIo allocates a complete piece on the first partial write.
/// Its hard ceiling is twice the ring, including writes still in progress.
/// Leave space for metadata and read-copy buffers outside the ring.
final class TorrentPlaybackBudget {
  TorrentPlaybackBudget(this.ledger)
    : _lease = ledger.open(PlaybackWriter.transport);

  final PlaybackLedger ledger;
  final PlaybackLease _lease;
  static const metadata = 4 * _mib;
  static const readBuffer = 4 * _mib;
  static const minRingPieces = 2;
  static const minimum = 12 * _mib;
  static const diskWindowRamMin = 8 * _mib;
  static const diskWindowRamMax = 16 * _mib;
  static const lowRamThreshold = 2560 * _mib;
  int _grant = 0;

  /// Current RAM bytes granted to this torrent lease.
  int get grant => _grant;

  /// Minimum RAM grant required to run a sliding RAM ring for [pieceLength].
  static int requiredBytesFor(int pieceLength) =>
      metadata + readBuffer + 2 * minRingPieces * pieceLength;

  PlaybackCapacity _capacity({
    required int? totalRam,
    required int? resident,
    int? processAvailable,
    int? systemAvailable,
  }) => PlaybackCapacity(
    sampledAt: ledger.now,
    volume: 'media',
    processAvailable: processAvailable,
    systemAvailable: systemAvailable,
    totalRam: totalRam,
    rss: resident,
    portableFallback: true,
    ceiling: ledger.ceilingFor(96 * _mib),
    pressure: ledger.activePressureCap,
  );

  /// Reserves a RAM-only sliding ring budget (used in Minimal mode or when
  /// free disk storage cannot support a bounded sparse disk window).
  int reserve({
    required int? totalRam,
    required int? resident,
    int? processAvailable,
    int? systemAvailable,
  }) {
    final sample = _capacity(
      totalRam: totalRam,
      resident: resident,
      processAvailable: processAvailable,
      systemAvailable: systemAvailable,
    );
    final target = sample.ramAllowance(ledger.promisedRam) * 3 ~/ 4;
    final other = ledger.promisedRam - _grant;
    _grant = _lease
        .reserve(
          sample,
          ram: math.max(0, target - other),
          minimumRam: minimum,
        )
        .ram;
    if (_grant < minimum) _insufficient(minimum);
    return ringFor(_mib);
  }

  /// Reserves a flat 8–16 MiB partial-piece RAM budget for a disk-window
  /// torrent so a 30 GiB movie keeps transport RAM flat on a 2 GiB device.
  int reserveDiskWindow({
    required int? totalRam,
    required int? resident,
    int? processAvailable,
    int? systemAvailable,
  }) {
    final sample = _capacity(
      totalRam: totalRam,
      resident: resident,
      processAvailable: processAvailable,
      systemAvailable: systemAvailable,
    );
    final lowRam =
        totalRam != null && totalRam > 0 && totalRam <= lowRamThreshold;
    final desired =
        lowRam || ledger.underPressure ? diskWindowRamMin : diskWindowRamMax;
    final target = sample.ramAllowance(ledger.promisedRam) * 3 ~/ 4;
    final other = ledger.promisedRam - _grant;
    final available = math.max(0, target - other);
    _grant = _lease
        .reserve(
          sample,
          ram: math.min(desired, available),
          minimumRam: diskWindowRamMin,
        )
        .ram;
    if (_grant < diskWindowRamMin) _insufficient(diskWindowRamMin);
    return _grant;
  }

  /// True when [pieceLength] fits in the current RAM grant with at least
  /// [minRingPieces] pieces in the sliding ring.
  bool canFitInRam(int pieceLength) =>
      pieceLength > 0 && requiredBytesFor(pieceLength) <= _grant;

  /// Minimal 2–4+ piece sliding ring sized within the granted RAM budget.
  int ringFor(int pieceLength) {
    if (pieceLength <= 0) throw const TransportFailure.torrentNoMetadata();
    final needed = requiredBytesFor(pieceLength);
    if (needed > _grant) _insufficient(needed);
    return ((_grant - metadata - readBuffer) ~/ (2 * pieceLength)) *
        pieceLength;
  }

  /// Compact bounded RAM ring for disk-full recovery (`transport_lt_torrent_to_ram`).
  int fallbackRingFor(int pieceLength) {
    if (pieceLength <= 0) return diskWindowRamMin;
    return math.max(
      minRingPieces * pieceLength,
      math.min(diskWindowRamMax, 4 * pieceLength),
    );
  }

  Never _insufficient(int bytes) => throw TransportFailure.memoryInsufficient(
    cause:
        'Torrent playback requires at least ${(bytes / _mib).ceil()} MiB '
        'of available cache memory. Close other streams and try again.',
  );

  void close() {
    _grant = 0;
    _lease.close();
  }
}
