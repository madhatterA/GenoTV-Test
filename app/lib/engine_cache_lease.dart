import 'package:platform_services/platform_services.dart' show PlaybackMemory;
import 'package:playback/playback.dart'
    show EngineCacheOwner, EngineCacheProfile;
import 'package:transport/transport.dart';

/// One real reservation per controller, retained while audio keep-alive pauses
/// the player. A replacement recalculates only after the previous file stops.
final class EngineCacheLease implements EngineCacheOwner {
  EngineCacheLease(this.ledger, {required this.totalRam, this.rss})
    : _owner = ledger.open(PlaybackWriter.engine),
      _memory = PlaybackMemory(
        onPressureLevel: ledger.reportPressure,
        onLifecycle: (_) {},
      );

  final PlaybackLedger ledger;
  final PlaybackLease _owner;
  final int? totalRam;
  final int Function()? rss;
  final PlaybackMemory _memory;

  @override
  int reserve({required bool transport, required int requested}) {
    final capacity = PlaybackCapacity(
      sampledAt: ledger.now,
      volume: 'media',
      portableFallback: true,
      totalRam: totalRam,
      rss: rss?.call() ?? _memory.residentBytes,
      pressure: ledger.activePressureCap,
      ceiling: ledger.ceilingFor(requested),
    );
    final target = capacity.ramAllowance(ledger.promisedRam);
    return _owner
        .reserve(
          capacity,
          ram: transport ? target ~/ 4 : target,
          minimumRam: EngineCacheProfile.minimumBytes,
        )
        .ram;
  }

  @override
  void close() {
    _owner.close();
    _memory.dispose();
  }
}
