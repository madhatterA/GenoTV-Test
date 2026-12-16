import 'package:transport/transport.dart';

const _mib = 1024 * 1024;

/// Shadow reservations only. They never resize a live decoder or block an open.
/// Distinct controllers receive distinct queues. The transport shares by spec,
/// matching StreamSourceImpl's concurrent open key.
final class PlaybackBudgetObservation {
  PlaybackBudgetObservation(this.ledger, this.spec, {this.diskCap})
    : _engine = ledger.open(PlaybackWriter.engine);

  final PlaybackLedger ledger;
  final SourceSpec spec;
  final int? diskCap;
  final PlaybackLease _engine;
  PlaybackLease? _transport;

  void pressure([MemoryPressureLevel level = MemoryPressureLevel.warning]) =>
      ledger.reportPressure(level);

  String sample({
    required String route,
    required int rss,
    required Map<String, int?>? storage,
  }) {
    final backed = route == 'range' || route == 'hlsProxy';
    if (!backed) {
      _transport?.close();
      _transport = null;
    }
    final capacity = PlaybackCapacity(
      sampledAt: ledger.now,
      // All media writers share one root. Never add tempFree to free.
      volume: 'media',
      portableFallback: true,
      totalRam: storage?['totalRam'],
      rss: rss,
      ceiling: ledger.ceilingFor(96 * _mib),
      pressure: ledger.activePressureCap,
      free: storage?['free'],
      retained: storage?['retained'],
      writeSafe: storage?['writeSafe'] == 1,
      diskCap: diskCap,
    );
    final target = capacity.ramAllowance(ledger.promisedRam);
    final queue = backed ? target ~/ 4 : target;
    final engine = _engine.reserve(capacity, ram: queue);
    final transport = backed
        ? (_transport ??= ledger.open(
            PlaybackWriter.transport,
            shared: spec,
          )).reserve(
            capacity,
            ram: target - queue,
            disk: route == 'range' ? 256 * _mib : 0,
          )
        : null;
    return 'shadow ${_describe(engine)} ${transport == null ? '' : _describe(transport)} '
        'promisedRam=${ledger.promisedRam} promisedDisk=${ledger.promisedDisk} '
        'observedDisk=${storage?['allocated'] ?? 'na'} observedQueue=na';
  }

  String _describe(PlaybackGrant grant) =>
      'writer=${grant.writer.name} generation=${grant.generation} reason=${grant.reason} '
      'ram=${grant.ram} disk=${grant.disk} forward=${grant.forward} back=${grant.back} '
      'high=${grant.high} low=${grant.low}';

  void close() {
    _transport?.close();
    _engine.close();
  }
}
