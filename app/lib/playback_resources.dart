import 'dart:async';
import 'dart:collection';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:platform_services/platform_services.dart' show PlaybackMemory;
import 'package:transport/transport.dart' show PlaybackLedger, StreamSourceImpl;

import 'playback_budget_observation.dart';

/// Lazily warms the transport/torrent/aria2 session after the first
/// interactive frame (`S34`), never ahead of `runApp`.
StreamSourceImpl warmTransportSession(
  StreamSourceImpl Function() ensureStreamSource,
) => ensureStreamSource();

/// One attempt, including failed opens. Only numeric measurements and known
/// labels cross this boundary. Raw errors, media metadata and paths stay out.
final class PlaybackResources {
  PlaybackResources(
    this.log,
    this.source,
    this.spec, {
    PlaybackLedger? ledger,
    int? diskCap,
    void Function(MemoryPressureLevel level)? onPressureLevel,
  }) : _budget = ledger == null
           ? null
           : PlaybackBudgetObservation(ledger, spec, diskCap: diskCap) {
    _memory = PlaybackMemory(
      onPressureLevel: (level) {
        _budget?.pressure(level);
        onPressureLevel?.call(level);
        mark('pressure level=${level.name}');
      },
      onLifecycle: (state) => mark('lifecycle state=$state'),
    );
    mark(
      'start app=$genotvAppVersion os=${_memory.os} source=${spec.kind.name} '
      'model=na pss=na managed=na native=na graphics=na retries=na httpStatus=na '
      'rangeConsistency=na cacheHits=na writes=na openTempFiles=na',
    );
    _timer = Timer.periodic(const Duration(seconds: 5), (_) {
      mark('sample');
      unawaited(_probe());
    });
  }

  final AppLogger log;
  final StreamSource source;
  final SourceSpec spec;
  final _clock = Stopwatch()..start();
  static int _next = 0;
  late final _id = '${_memory.processId}-${++_next}';
  final _history = Queue<String>();
  late final PlaybackMemory _memory;
  final PlaybackBudgetObservation? _budget;
  Timer? _timer;
  PlaybackController? _engine;
  StreamHandle? _handle;
  SourceStatus? status;
  String _route = 'opening';
  String? _firstCode;
  bool _closed = false;
  bool _probing = false;
  int _revision = 0;
  String _video = '';
  String _limits = 'cache=na';
  String _transport = 'downloaded=na';

  void route(Uri uri) {
    _route = uri.isScheme('file')
        ? 'local'
        : !const {'127.0.0.1', '::1', 'localhost'}.contains(uri.host)
        ? 'direct'
        : spec.kind == SourceKind.hlsUrl
        ? 'hlsProxy'
        : 'range';
    mark('routeSelected');
  }

  void opened(
    PlaybackController controller,
    StreamHandle handle,
    Uri uri, {
    required bool reused,
  }) {
    if (_closed) return;
    _engine = controller;
    _handle = handle;
    _revision++;
    _limits = 'cache=na';
    if (_route == 'opening') route(uri);
    mark('opened reused=$reused');
    unawaited(_probe());
  }

  static const _properties = [
    'cache',
    'cache-on-disk',
    'demuxer-max-bytes',
    'demuxer-max-back-bytes',
    'demuxer-readahead-secs',
    'cache-secs',
    'file-pos',
    'estimated-frame-number',
    'frame-drop-count',
    'video-params/w',
    'video-params/h',
    'video-codec',
    'eof-reached',
  ];

  static String _number(String? raw) =>
      int.tryParse(raw ?? '')?.toString() ?? 'na';

  void video(Map<String, String> raw) {
    if (!raw.containsKey('video-params/w') && !raw.containsKey('video-codec')) {
      return;
    }
    final codec = raw['video-codec']?.split(' ').first.toLowerCase();
    final known = const {
      'h264',
      'hevc',
      'av1',
      'vp8',
      'vp9',
      'mpeg2video',
      'mpeg4',
    }.contains(codec);
    _video =
        'video=${_number(raw['video-params/w'])}x${_number(raw['video-params/h'])} codec=${known ? codec : 'na'}';
  }

  Future<void> _probe() async {
    final engine = _engine;
    if (_probing || engine == null || _closed) return;
    _probing = true;
    final revision = _revision;
    try {
      if (engine is EngineProperties) {
        final raw = await (engine as EngineProperties).readProperties(
          _properties,
        );
        if (_closed || revision != _revision) return;
        video(raw);
        _limits = _properties
            .where((k) => !k.startsWith('video-'))
            .map((k) {
              final value = raw[k];
              return '$k=${const {'yes', 'no', 'auto'}.contains(value) ? value : _number(value)}';
            })
            .join(' ');
        mark('effective');
      }
      final handle = _handle;
      if (handle is TransportStatsProvider) {
        final stats = await (handle as TransportStatsProvider).readStats();
        if (!_closed && revision == _revision) {
          _transport = 'downloaded=${stats.downloadedBytes}';
        }
      }
    } catch (_) {
      // Probes may race the engine or handle closing. Never retry a stale read.
      if (!_closed && revision == _revision) mark('probeUnavailable');
    } finally {
      _probing = false;
      if (!_closed && revision != _revision) unawaited(_probe());
    }
  }

  void failure(Object error) {
    if (_closed || _firstCode != null) return;
    final code = error is PlaybackFailure || error is TransportFailure
        ? (error as AppFailure).code
        : 'unknown';
    _firstCode = code;
    mark('firstFailure code=$code history=[${_history.join('|')}]');
  }

  void mark(String event) {
    if (_closed) return;
    try {
      final current = _engine?.currentState;
      final t = _clock.elapsedMilliseconds;
      final pos = current?.position.inMilliseconds;
      final rss = _memory.residentBytes;
      final at = status;
      final ranges = at?.available.ranges
          .take(3)
          .map((r) => '${r.start}-${r.endInclusive}')
          .join(',');
      final transport = source;
      final disk = transport is StreamSourceImpl
          ? transport.playbackStorage(spec)
          : null;
      final label = event.split(' ').first;
      final shadow = _route == 'opening'
          ? null
          : _budget?.sample(route: _route, rss: rss, storage: disk);
      if (_history.length == 16) _history.removeFirst();
      _history.add('$t/$label/$pos/$rss/${disk?['free']}');
      log.info(
        'playback-resource id=$_id tMs=$t $event route=$_route posMs=$pos '
        'durationMs=${current?.duration.inMilliseconds} aheadMs=${current?.bufferedAhead.inMilliseconds} '
        'rss=$rss state=${at?.state.name} ranges=$ranges Bps=${at?.bytesPerSecond} '
        'firstCode=${_firstCode ?? 'none'} storage=${disk ?? 'na'} $_transport $_video $_limits ${shadow ?? ''}',
      );
    } catch (_) {
      // A failed probe or full log volume must never interrupt the player.
    }
  }

  void closing() {
    _timer?.cancel();
    _memory.dispose();
    _engine = null;
    _handle = null;
    _revision++;
  }

  void finish() {
    closing();
    _budget?.close();
    _closed = true;
    _history.clear();
  }
}
