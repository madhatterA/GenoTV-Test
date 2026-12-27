import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit/ffi/ffi.dart'
    show StringUtf8Pointer, Utf8Pointer, Utf8, calloc;
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart';
import 'package:video_surface/video_surface.dart' as native;

import '../surface/hdr_policy.dart';
import '../surface/surface_output.dart';

import '../engine/engine_bootstrap.dart';
import '../tracks/track_mapper.dart';
import '../tracks/chapter_mapper.dart';
import 'buffering_model.dart' as buffering;
import 'open_read_error_gate.dart';
import 'engine_cache_profile.dart';
import 'seek_coalescer.dart';
import 'state_mapper.dart' as mapper;

/// The media_kit-backed implementation of [PlaybackController].
/// Memory budget of mpv's own cache for a direct remote file: 80% ahead of the
/// play head, 20% behind it (150 MiB gives the former fixed 120 + 30 MiB).
const int defaultDirectCacheBytes = 150 * 1024 * 1024;

/// Classification of why playback stopped or ended.
enum PlaybackTermination {
  none,
  bufferingStarvation,
  userStop,
  trueEof,
  failure,
}

final class MediaKitPlaybackController
    implements PlaybackController, EngineProperties {
  /// Takes ownership of an injected [player], including its disposal.
  MediaKitPlaybackController({
    required AppLogger logger,
    this.resolveUri,
    this.failOnOpen,
    this.hdrPolicy = HdrPolicy.auto,
    this.directCacheBytes = defaultDirectCacheBytes,
    this.cacheOwner,
    mk.Player? player,
    SurfaceOutput? output,
    @visibleForTesting this.setPropertyOverride,
    @visibleForTesting this.recoverTransientRead,
    @visibleForTesting PlaybackReadErrorWatch? readErrorWatch,
    @visibleForTesting TransientReadRecovery? transientRecovery,
  }) : _logger = logger.scoped('playback'),
       _externalPlayer = player != null,
       _playReadErrors = readErrorWatch ?? PlaybackReadErrorWatch(),
       _transientRecovery = transientRecovery ?? TransientReadRecovery() {
    if (!_externalPlayer) {
      EngineBootstrap.ensureInitialised(logger: _logger);
    }
    // libass draws styled subtitles on GPU output with the bundled Android font.
    // Android's HDR decoder surface receives the same mpv instance's software OSD overlay.
    _player =
        player ??
        mk.Player(
          configuration: mk.PlayerConfiguration(
            libass: true,
            logLevel: debugLoggingOn ? mk.MPVLogLevel.v : mk.MPVLogLevel.error,
          ),
        );
    surfaceOutput =
        output ??
        SurfaceOutput(
          attach: () => native.NativeVideoSurface.create(
            handle: _player.handle,
            hdrSource: _player.stream.videoParams.map(
              _hdrOf,
            ),
            mpv: applySurfaceProperties,
            feed: native.AndroidPlayerFeed.of(_player),
          ),
          texture: _attachTextureOutput,
          resume: _resumeAfterTextureFallback,
          logger: _logger,
          onError: (error, stack) => _emitFailure(
            error is PlaybackFailure
                ? error
                : PlaybackFailure.engineCrashed(cause: error, stack: stack),
          ),
        );
    _seekCoalescer = SeekCoalescer(issue: _issueSeek);
    _bufferingDebouncer = buffering.BufferingDebouncer(
      onChanged: (value) => _emit(_current.copyWith(isBuffering: value)),
    );
    _subscriptions.addAll([
      _player.stream.position.listen(_onPosition),
      _player.stream.duration.listen(_onDuration),
      _player.stream.playing.listen(_onPlaying),
      _player.stream.buffering.listen(_onBuffering),
      _player.stream.buffer.listen(_onBuffer),
      _player.stream.completed.listen(_onCompleted),
      _player.stream.tracks.listen(_onTracks),
      _player.stream.track.listen(_onTrack),
      _player.stream.log.listen(_onEngineLog),
      _player.stream.error.listen(_onEngineError),
      _player.stream.videoParams.listen(_onVideoParams),
    ]);
  }

  late final mk.Player _player;

  /// Keeps a file HDR once its params said so (see [HdrLatch]); [open] resets it.
  final _hdrLatch = HdrLatch();

  bool _hdrOf(mk.VideoParams p) => _hdrLatch.observe(
    hdrPolicy.reportsHdr(
      p.gamma,
      primaries: p.primaries,
      colormatrix: p.colormatrix,
      decoderDropsTransfer: Platform.isAndroid,
    ),
    gamma: p.gamma,
    primaries: p.primaries,
  );

  /// Gamma and primaries that made this file HDR, or null. mpv reports no params on the HDR output path.
  ({String? gamma, String? primaries})? get latchedHdrParams => _hdrLatch.params;
  late final SeekCoalescer _seekCoalescer;
  late final buffering.BufferingDebouncer _bufferingDebouncer;

  /// Our own range server (HTTP and torrent sources): mpv's cache-pause is off and this gate pauses at the
  /// end of the buffered data and resumes when the pre-buffer amount is buffered again.
  buffering.CacheGate? _gate;

  /// mpv's demuxer has the file up to its end (see [buffering.demuxerReachedEof]).
  bool _demuxerEof = false;

  /// mpv's demuxer forward cache is full (see [buffering.demuxerCacheFull]).
  bool _demuxerCacheFull = false;
  int _demuxerMaxForwardBytes = 0;
  Timer? _gateTimer;
  final AppLogger _logger;
  final Uri Function(Uri uri)? resolveUri;
  final PlaybackFailure? failOnOpen;
  final HdrPolicy hdrPolicy;
  final _subscriptions = <StreamSubscription<dynamic>>[];
  final _stateController = StreamController<PlaybackState>.broadcast();
  final _eventController = StreamController<PlaybackEvent>.broadcast();
  final _mediaInfoController = StreamController<MediaInfo>.broadcast();

  /// The mpv properties [diagnostics] reports (mpv manual: video-params,
  /// frame-drop-count, video-bitrate, demuxer-cache-state, hwdec-current,
  /// current-ao, audio-out-params).
  static const diagnosticProperties = <String>[
    'video-codec',
    'hwdec-current',
    'video-params/w',
    'video-params/h',
    'video-params/pixelformat',
    'video-params/colormatrix',
    'video-params/gamma',
    'video-params/primaries',
    'video-params/sig-peak',
    'video-params/max-cll',
    'video-params/max-fall',
    'frame-drop-count',
    'decoder-frame-drop-count',
    'video-bitrate',
    'audio-bitrate',
    'demuxer-cache-duration',
    'demuxer-cache-state',
    'audio-codec',
    'audio-params/format',
    'audio-params/samplerate',
    'audio-params/channels',
    'current-ao',
    'audio-out-params/format',
    'audio-out-params/samplerate',
    'audio-out-params/channels',
  ];
  final _diagnosticsController =
      StreamController<Map<String, String>>.broadcast();
  final _diagnostics = <String, String>{};
  bool _diagnosticsObserved = false;
  bool _diagnosticsScheduled = false;
  MediaInfo? _latestMediaInfo;
  final _externalSubtitleUris = <String>{};
  PlaybackState _current = PlaybackState.initial();
  VideoController? _videoController;
  late final SurfaceOutput surfaceOutput;

  final bool _externalPlayer;
  @visibleForTesting
  final Future<void> Function(String name, String value, {bool skipRejected})?
      setPropertyOverride;
  @visibleForTesting
  final Future<void> Function()? recoverTransientRead;
  final PlaybackReadErrorWatch _playReadErrors;
  final TransientReadRecovery _transientRecovery;

  bool get hasTextureOutput => _videoController != null;
  bool _disposed = false;
  String _openedPath = '';
  bool _opened = false;
  bool _awaitingFreshPosition = false;
  bool _seeking = false;
  bool _engineSeeking = false;
  bool _seekingPropertySupported = false;
  bool _awaitingEngineSeek = false;
  Timer? _seekRestartGuard;
  int _sessionGeneration = 0;
  int _seekGeneration = 0;
  bool _userStopped = false;
  PlaybackTermination _termination = PlaybackTermination.none;

  /// Why playback stopped or ended for the current/latest item.
  PlaybackTermination get termination => _termination;

  /// Current session generation (incremented on open, stop, reuse, dispose).
  int get sessionGeneration => _sessionGeneration;

  /// Current seek generation (incremented on seek or session replacement).
  int get seekGeneration => _seekGeneration;

  /// True once [open] has loaded the media; false while it is still opening.
  bool get isOpen => _opened;
  bool _endedEmitted = false;
  bool _engineBuffering = false;
  Duration _engineBuffer = Duration.zero;
  Duration? _demuxerCacheDuration;
  double? _containerFps;
  String? _containerFormat;
  DateTime? _lastPositionEmission;
  Duration? _pendingPosition;
  Timer? _positionTimer;
  Future<void> _liveOptionTail = Future<void>.value();

  @override
  Stream<PlaybackState> get state => Stream.multi((multi) {
    multi.add(_current);
    if (_stateController.isClosed) {
      multi.close();
      return;
    }
    final subscription = _stateController.stream.listen(
      multi.add,
      onError: multi.addError,
      onDone: multi.close,
    );
    multi.onCancel = subscription.cancel;
  }, isBroadcast: true);

  @override
  Stream<PlaybackEvent> get events => _eventController.stream;

  @override
  Stream<MediaInfo> get mediaInfo => Stream.multi((multi) {
    if (_latestMediaInfo case final latest?) multi.add(latest);
    if (_mediaInfoController.isClosed) {
      multi.close();
      return;
    }
    final subscription = _mediaInfoController.stream.listen(
      multi.add,
      onError: multi.addError,
      onDone: multi.close,
    );
    multi.onCancel = subscription.cancel;
  }, isBroadcast: true);

  @override
  PlaybackState get currentState => _current;

  @visibleForTesting
  final EngineOptionBatcher optionBatcher = EngineOptionBatcher();

  /// Prepares the engine's native/texture output surface ahead of [open] so
  /// callers can overlap surface warm-up with transport startup. Idempotent.
  Future<void> warmUp() async {
    if (_disposed) return;
    if (!_externalPlayer) {
      EngineBootstrap.ensureInitialised(logger: _logger);
    }
    if (!_opened) {
      await _player.stop();
    }
    if (_disposed) return;
    await surfaceOutput.prepare();
  }

  @override
  void resetForReuse() {
    // The engine still holds the previous file until the next open() reads its own time-pos.
    _sessionGeneration++;
    _seekGeneration++;
    _seeking = false;
    _engineSeeking = false;
    _awaitingEngineSeek = false;
    _cancelSeekRestartGuard();
    _engineBuffer = Duration.zero;
    _demuxerCacheDuration = null;
    _seekCoalescer.reset();
    _playReadErrors.cancel();
    _transientRecovery.reset();
    _opened = false;
    _userStopped = false;
    _termination = PlaybackTermination.none;
    _cacheProfile = null;
    optionBatcher.clearTransient();
    _awaitingFreshPosition = true;
    _pendingPosition = null;
    _positionTimer?.cancel();
    _positionTimer = null;
    _hdrLatch.reset();
    _emit(PlaybackState.initial());
  }

  /// Explicitly stops playback on behalf of the viewer/caller, cancelling
  /// queued seeks and timers without emitting a spurious [PlaybackEnded].
  Future<void> stop() async {
    if (_disposed) return;
    _userStopped = true;
    _termination = PlaybackTermination.userStop;
    _opened = false;
    _sessionGeneration++;
    _seekGeneration++;
    _seeking = false;
    _engineSeeking = false;
    _awaitingEngineSeek = false;
    _cancelSeekRestartGuard();
    _engineBuffer = Duration.zero;
    _demuxerCacheDuration = null;
    _seekCoalescer.reset();
    _positionTimer?.cancel();
    _positionTimer = null;
    _pendingPosition = null;
    _playReadErrors.cancel();
    _stopCacheGate();
    _gate?.release();
    _emit(_current.copyWith(isPlaying: false, isBuffering: false));
    await _player.stop();
  }

  /// Codec names this engine build can decode (mpv `decoder-list`).
  Future<Set<String>> decoderCodecs() async {
    _checkUsable();
    markNative('mpv getProperty');
    final raw = await (_player.platform as mk.NativePlayer).getProperty(
      'decoder-list',
    );
    return {
      for (final d in jsonDecode(raw) as List) (d as Map)['codec'] as String,
    };
  }

  /// Current mpv `ao` driver name, or null when unavailable or disposed.
  Future<String?> audioOutputDriver() async {
    if (_disposed) return null;
    try {
      markNative('mpv getProperty');
      return (await (_player.platform as mk.NativePlayer).getProperty('ao'))
          .trim();
    } catch (_) {
      return null;
    }
  }

  /// Metadata needed by the settings picker which media_kit's Track omits.
  /// Kept within playback; the cross-Part Track contract is unchanged.
  Future<Map<String, Map<String, dynamic>>> trackMetadata() async {
    _checkUsable();
    _requireOpen();
    markNative('mpv getProperty');
    final raw = await (_player.platform as mk.NativePlayer).getProperty(
      'track-list',
    );
    final tracks = jsonDecode(raw) as List;
    return {
      for (final t in tracks.cast<Map<String, dynamic>>())
        '${t['type']}/${t['id']}': t,
    };
  }

  /// The texture controller used by [VideoSurface].
  VideoController get videoController {
    return _videoController ??
        (throw StateError('texture video output has not been prepared'));
  }

  /// Native output options (Android wid/vo); rejected options are logged and skipped.
  Future<void> applySurfaceProperties(
    List<(String, String)> properties, {
    required bool reseek,
  }) async {
    final backend = _player.platform as mk.NativePlayer;
    for (final (name, value) in properties) {
      await _setMpvProperty(backend, name, value);
    }
    // Before this controller's file is loaded (during open) the player's position is the previous file's.
    if (reseek && _opened && _player.state.playlist.medias.isNotEmpty) {
      markNative('mpv seek');
      await _player.seek(_player.state.position);
    }
  }

  final int directCacheBytes;
  final EngineCacheOwner Function()? cacheOwner;
  EngineCacheOwner? _cacheOwner;
  EngineCacheProfile? _cacheProfile;
  int? _detectedTotalRamBytes;
  bool _totalRamDetected = false;

  EngineCacheProfile _prepareCacheProfile(
    Uri uri,
    Map<String, String> options,
  ) {
    _checkUsable();
    final transport = EngineCacheProfile.viaTransport(uri);
    final owner = _cacheOwner ??= cacheOwner?.call();
    final bytes =
        owner?.reserve(transport: transport, requested: directCacheBytes) ??
        (transport ? directCacheBytes ~/ 4 : directCacheBytes);
    if (!_totalRamDetected) {
      _totalRamDetected = true;
      _detectedTotalRamBytes = EngineCacheProfile.detectTotalRamBytes();
    }
    return EngineCacheProfile(
      uri,
      bytes,
      options,
      totalRamBytes: _detectedTotalRamBytes,
    );
  }

  Future<void> _writeCache(EngineCacheProfile profile) async {
    final backend = _player.platform as mk.NativePlayer;
    await _applyBatchedProperties(backend, profile.properties);
    await _verifyCache(profile);
    _cacheProfile = profile;
  }

  Future<void> _verifyCache(EngineCacheProfile profile) async {
    final backend = _player.platform as mk.NativePlayer;
    final entries = await Future.wait([
      for (final key in profile.properties.keys)
        backend.getProperty(key).then((value) => MapEntry(key, value)),
    ]);
    final values = Map<String, String>.fromEntries(entries);
    final mismatch = profile.mismatch(values);
    if (mismatch != null) {
      throw StateError('Playback cache setting did not take effect: $mismatch');
    }
  }

  /// Native rendering must be released before this creates another mpv context.
  Future<void> _attachTextureOutput() async {
    // media_kit_video has no tvOS texture output: a native-surface failure ends here.
    if (Platform.operatingSystem == 'tvos') {
      throw PlaybackFailure.surfaceUnavailable(
        cause: StateError(
          'native video surface failed; tvOS has no texture fallback',
        ),
      );
    }
    final backend = _player.platform as mk.NativePlayer;
    for (final name in ['target-trc', 'target-prim', 'target-peak']) {
      await _setMpvProperty(backend, name, 'auto');
    }
    // The iOS GLES texture interop cannot map VideoToolbox's 10-bit p010 frames (HDR10 shows a solid blue
    // picture); 8-bit nv12 maps, and mpv still tone-maps PQ to SDR. The native path keeps 10-bit.
    if (Platform.isIOS) await _setMpvProperty(backend, 'hwdec-image-format', 'nv12');
    _videoController ??= VideoController(_player);
    WidgetsBinding.instance.ensureVisualUpdate();
    await _videoController!.platform.future;
    // A runtime fallback attaches after the original dimension event. Seed the
    // current dimensions explicitly instead of waiting for another media load.
    final params = _player.state.videoParams;
    if ((params.dw ?? 0) > 0 && (params.dh ?? 0) > 0) {
      final rotated = params.rotate == 90 || params.rotate == 270;
      await _videoController!.setSize(
        width: rotated ? params.dh : params.dw,
        height: rotated ? params.dw : params.dh,
      );
    }
  }

  /// A native -> texture switch while media is open leaves mpv without a video chain and
  /// paused: seek to the same position to rebuild it and keep playing if it was playing.
  Future<void> _resumeAfterTextureFallback() async {
    if (!_opened || _player.state.playlist.medias.isEmpty) return;
    final wasPlaying = _player.state.playing || _current.isPlaying;
    markNative('mpv seek');
    await _player.seek(_player.state.position);
    if (wasPlaying) await _player.play();
  }

  @override
  Future<void> open(
    Uri uri, {
    Map<String, String> headers = const {},
    Duration? startAt,
    Map<String, String> engineOptions = const {},
  }) async {
    _checkUsable();
    if (!_externalPlayer) {
      EngineBootstrap.ensureInitialised(logger: _logger);
    }
    final openGen = ++_sessionGeneration;
    _seekGeneration++;
    _seeking = false;
    _engineSeeking = false;
    _awaitingEngineSeek = false;
    _cancelSeekRestartGuard();
    _engineBuffer = Duration.zero;
    _demuxerCacheDuration = null;
    _seekCoalescer.reset();
    _userStopped = false;
    _termination = PlaybackTermination.none;
    _transientRecovery.reset();
    _endedEmitted = false;
    _opened = false;
    _cacheProfile = null;
    _awaitingFreshPosition = true;
    _latestMediaInfo = null;
    _defaultsDone = false;
    _userPickedAudio = false;
    _userPickedSubtitle = false;
    _hdrLatch.reset();
    _heldDecoderCodec = null;
    _heldDecoderMessage = null;
    _pendingVideoDecoderError = null;
    _decoderOpenLogs = [];
    _current = PlaybackState.initial();
    _externalSubtitleUris.clear();
    if (_diagnostics.isNotEmpty) {
      _diagnostics.clear();
      _diagnosticsController.add(const <String, String>{});
    }
    if (failOnOpen case final failure?) {
      _awaitingFreshPosition = false;
      _termination = PlaybackTermination.failure;
      _emitFailure(failure);
      return;
    }
    final mediaUri = resolveUri?.call(uri) ?? uri;
    try {
      if (mediaUri.isScheme('file') &&
          !await File(mediaUri.toFilePath()).exists()) {
        throw StateError('Media file does not exist: $mediaUri');
      }
      if (_disposed || openGen != _sessionGeneration) return;
      // A reused engine still holds the previous file: re-attaching the surface below would
      // restart it and emit its tracks/position as this open's.
      await _player.stop();
      if (_disposed || openGen != _sessionGeneration) return;
      await surfaceOutput.prepare();
      // Android: loadfile only once the window is attached, or the vo switch mid-playback
      // makes the HLS demuxer refuse mpv's refresh seek and stall.
      await surfaceOutput.nativeSurface?.attached.timeout(
        const Duration(seconds: 5),
        onTimeout: () => throw PlaybackFailure.surfaceUnavailable(
          cause: TimeoutException('native video surface did not attach in 5 s'),
        ),
      );
      if (_disposed || openGen != _sessionGeneration) return;
      await _liveOptionTail;
      final backend = _player.platform as mk.NativePlayer;
      final loopback = const {
        '127.0.0.1',
        '::1',
        'localhost',
      }.contains(mediaUri.host);
      // Combine caller engine options with open-time defaults and cache profile
      // properties so unchanged values are skipped on reused engines and
      // remaining changes execute in <= 2 concurrent barriers.
      final openBatch = <String, String>{
        for (final entry in engineOptions.entries)
          if (!EngineCacheProfile.managed(entry.key)) entry.key: entry.value,
        // Software decoding that cannot keep up (a file the device has no hardware decoder for) must
        // run at real time with fewer frames, like Kodi and VLC: a late frame is dropped at the decoder
        // (framedrop acts only when behind) and the loop filter of non-reference frames is skipped.
        // Not conditional: the decoder is created before the picture size is known, and hardware
        // decoders never run lavc's loop filter. Options passed to open() win.
        if (!engineOptions.containsKey('framedrop')) 'framedrop': 'decoder+vo',
        if (!engineOptions.containsKey('vd-lavc-skiploopfilter'))
          'vd-lavc-skiploopfilter': 'nonref',
        if (!engineOptions.containsKey('network-timeout'))
          // Our range server parks reads while a torrent/aria2 window fills (10 min);
          // a remote origin that stops answering must fail fast and reconnect.
          'network-timeout': loopback ? '600' : '30',
        // Set on every open: a kept-alive engine must not keep a loopback value for remote streams.
        // multiple_requests: reuse a finished connection for the next range (MKV start/end/start).
        'stream-lavf-o': loopback
            ? 'reconnect_delay_max=0'
            : 'reconnect=1,reconnect_on_network_error=1,multiple_requests=1',
        'tls-verify': verifyCertificates ? 'yes' : 'no',
        // mpv's own `start` for this file (a seek after open could land while the previous file unloads).
        // media_kit's on_unload hook resets it to none after this file.
        'start': startAt != null && startAt > Duration.zero
            ? (startAt.inMilliseconds / 1000).toStringAsFixed(3)
            : 'none',
      };
      if (openBatch.containsKey('sub-codepage')) {
        _subtitleEncoding = openBatch['sub-codepage']!;
      }
      final cacheProfile = _prepareCacheProfile(mediaUri, engineOptions);
      openBatch.addAll(cacheProfile.properties);
      // `start` is reset to `none` by media_kit's on_unload hook between files,
      // so never treat a previous non-none `start` as still active.
      optionBatcher.forget('start');
      await _applyBatchedProperties(backend, openBatch);
      await _verifyCache(cacheProfile);
      _cacheProfile = cacheProfile;
      _logger.info(
        'engine cache grant=${cacheProfile.bytes} '
        'transport=${EngineCacheProfile.viaTransport(mediaUri)} disk=no',
      );
      if (loopback) {
        await _startCacheGate();
      } else {
        _stopCacheGate();
      }
      _openReadErrors.begin();
      _playReadErrors.cancel();
      markNative('mpv open');
      await _player.open(
        mk.Media(
          mediaKitResourceFor(await httpsFirstUri(mediaUri)),
          httpHeaders: headers,
        ),
        play: false,
      );
      if (_disposed || openGen != _sessionGeneration) return;
      await _verifyCache(_cacheProfile!);
      if (_disposed || openGen != _sessionGeneration) return;
      _opened = true;
      _openedPath = mediaUri.path;
      await _observeDiagnostics();
      if (!engineOptions.containsKey('sub-delay')) {
        await setSubtitleDelay(Duration.zero);
      }
      // A default the caller set through [engineOptions] is not a per-video
      // value, so it survives the reset to a clean per-video state.
      if (!engineOptions.containsKey('audio-delay')) {
        await setAudioDelay(Duration.zero);
      }
      if (!engineOptions.containsKey('sub-scale')) await setSubtitleScale(1);
      if (!engineOptions.containsKey('sub-pos')) await setSubtitlePosition(100);
      await setAspectRatio(null);
      if (!engineOptions.containsKey('panscan')) await setFillScreen(false);
      _refreshFromPlayer();
      // media_kit's state.position can still hold the old file's: take mpv's own time-pos.
      var fresh = startAt ?? Duration.zero;
      try {
        final seconds = double.tryParse(await backend.getProperty('time-pos'));
        if (seconds != null && seconds.isFinite && seconds >= 0) {
          fresh = Duration(microseconds: (seconds * Duration.microsecondsPerSecond).round());
        }
      } on Object catch (error, stack) {
        _logger.warn('time-pos unreadable after open', error: error, stack: stack);
      }
      _awaitingFreshPosition = false;
      _pendingPosition = null;
      _emit(buffering.applyBuffered(mapper.applyPosition(_current, fresh), _engineBuffer));
      final duration = await _durationAfterOpen();
      if (duration > Duration.zero && _current.duration != duration) {
        _emit(
          buffering.applyBuffered(
            mapper.applyDuration(_current, duration),
            _engineBuffer,
          ),
        );
      }
      await _readTracksIfMissed();
      final unread = _openReadErrors.end(loaded: duration > Duration.zero);
      if (unread != null) throw StateError(unread);
      await _loadNativeMetadata();
      await _publishMediaInfo();
      _emitEvent(MediaOpened(duration: duration, tracks: _current.tracks));
      _logDiagnostics();
    } catch (error, stack) {
      if (_disposed || openGen != _sessionGeneration) return;
      _awaitingFreshPosition = false;
      _openReadErrors.end(loaded: true);
      _termination = PlaybackTermination.failure;
      final failure = _classifyFailure(error, stack);
      if (!_disposed) _emitFailure(failure);
      rethrow;
    }
  }

  Future<void> _startCacheGate() async {
    final native = _player.platform as mk.NativePlayer;
    await _setMpvProperty(native, 'cache-pause', 'no');
    var wait = 1.0;
    try {
      wait = double.tryParse(await native.getProperty('cache-pause-wait')) ?? 1;
    } catch (error, stack) {
      _logger.warn('cache-pause-wait unreadable', error: error, stack: stack);
    }
    _demuxerMaxForwardBytes = 0;
    try {
      final rawMax = await native.getProperty('demuxer-max-bytes');
      _demuxerMaxForwardBytes = double.tryParse(rawMax)?.floor() ?? 0;
    } catch (error, stack) {
      _logger.warn('demuxer-max-bytes unreadable', error: error, stack: stack);
    }
    _demuxerEof = false;
    _demuxerCacheFull = false;
    final resumeAt = Duration(milliseconds: (wait * 1000).round());
    _gateTimer?.cancel();
    _gate = buffering.CacheGate(
      pauseBelow: const Duration(milliseconds: 250),
      resumeAt: resumeAt,
    );
    _gateTimer = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => unawaited(_readDemuxerEofAndEvaluate(native)),
    );
  }

  int get _effectiveDemuxerMaxForwardBytes {
    final profileRaw = _cacheProfile?.properties['demuxer-max-bytes'];
    final profileBytes =
        profileRaw == null ? null : double.tryParse(profileRaw)?.floor();
    if (profileBytes != null && profileBytes > 0) return profileBytes;
    return _demuxerMaxForwardBytes;
  }

  void _cancelSeekRestartGuard() {
    _seekRestartGuard?.cancel();
    _seekRestartGuard = null;
  }

  Duration _currentAhead() => buffering.effectiveAhead(
    position: _current.position,
    engineBuffer: _engineBuffer,
    demuxerCacheDuration: _demuxerCacheDuration,
  );

  /// A file that ends before its stated duration (cut off, partly
  /// downloaded) would hold the gate forever waiting for data that never
  /// comes; mpv's demuxer knows it reached the end. media_kit already
  /// observes `demuxer-cache-state` itself, so it is read here instead.
  Future<void> _readDemuxerEofAndEvaluate(mk.NativePlayer native) async {
    if (_gate == null || _disposed) return;
    try {
      markNative('mpv getProperty');
      final state = await native.getProperty('demuxer-cache-state');
      _demuxerEof = buffering.demuxerReachedEof(state);
      final stateDuration = buffering.demuxerCacheDurationFromState(state);
      if (stateDuration != null && !_seeking && !_awaitingEngineSeek) {
        _demuxerCacheDuration = stateDuration;
      }
      if (!_seekingPropertySupported) {
        try {
          final rawSeeking = await native.getProperty('seeking');
          if (rawSeeking.isNotEmpty) {
            _engineSeeking = buffering.mpvFlagTrue(rawSeeking);
          }
        } on Object {
          // Fake or older backends may not expose seeking via getProperty.
        }
      }
      final ahead = _currentAhead();
      _demuxerCacheFull = buffering.demuxerCacheFull(
        state,
        _effectiveDemuxerMaxForwardBytes,
        ahead: ahead,
      );
    } catch (error, stack) {
      _logger.warn('demuxer-cache-state unreadable', error: error, stack: stack);
    }
    _evaluateGate();
  }

  void _stopCacheGate() {
    _gateTimer?.cancel();
    _gateTimer = null;
    _gate = null;
    _demuxerEof = false;
    _demuxerCacheFull = false;
    _demuxerMaxForwardBytes = 0;
  }

  void _evaluateGate() {
    final gate = _gate;
    if (gate == null ||
        !_opened ||
        _disposed ||
        _seeking ||
        _current.failure != null) {
      return;
    }
    final mpvSeeking = _engineSeeking || _awaitingEngineSeek;
    final ahead = _currentAhead();
    final duration = _current.duration;
    final atEnd =
        _current.isCompleted ||
        _demuxerEof ||
        (duration > Duration.zero &&
            (_engineBuffer >= duration - const Duration(seconds: 1) ||
                _current.position + ahead >=
                    duration - const Duration(seconds: 1)));
    switch (gate.update(
      ahead: ahead,
      atEnd: atEnd,
      wantsPlay: _current.isPlaying,
      cacheFull: _demuxerCacheFull,
      seeking: mpvSeeking,
    )) {
      case buffering.CacheGateAction.pause:
        unawaited(_player.pause());
        _emit(
          _current.copyWith(
            isBuffering: true,
            bufferingProgress: gate.progress(ahead),
          ),
        );
      case buffering.CacheGateAction.resume:
        unawaited(_player.play());
        _emit(_current.copyWith(isBuffering: false, bufferingProgress: 1));
      case buffering.CacheGateAction.none:
        if (gate.holding) {
          _emit(_current.copyWith(bufferingProgress: gate.progress(ahead)));
        } else if (!mpvSeeking && _current.isBuffering && !_engineBuffering) {
          _emit(_current.copyWith(isBuffering: false, bufferingProgress: 1));
        }
    }
  }

  Future<Duration> _durationAfterOpen() async {
    final current = _player.state.duration;
    if (current > Duration.zero) return current;
    try {
      return await _player.stream.duration
          .firstWhere((duration) => duration > Duration.zero)
          .timeout(const Duration(seconds: 5));
    } on TimeoutException {
      return _player.state.duration;
    }
  }

  @override
  Future<void> play() async {
    _checkUsable();
    _requireOpen();
    _userStopped = false;
    _termination = PlaybackTermination.none;
    _emit(_current.copyWith(isPlaying: true, isCompleted: false));
    try {
      // Held for the cache: the gate resumes the engine when enough is buffered.
      if (_gate?.holding != true) await _player.play();
    } catch (error, stack) {
      if (!_disposed) _emitFailure(PlaybackFailure.engineCrashed(cause: error, stack: stack));
      rethrow;
    }
  }

  @override
  Future<void> pause() async {
    _checkUsable();
    _requireOpen();
    _gate?.release();
    _emit(_current.copyWith(isPlaying: false, isBuffering: false));
    try {
      await _player.pause();
    } catch (error, stack) {
      if (!_disposed) _emitFailure(PlaybackFailure.engineCrashed(cause: error, stack: stack));
      rethrow;
    }
  }

  @override
  Future<void> seek(Duration position) {
    _checkUsable();
    _requireOpen();
    _seekGeneration++;
    return _seekCoalescer.request(
      clampSeekTarget(position, duration: _current.duration),
    );
  }

  Future<void> _issueSeek(Duration target) async {
    final sessionGen = _sessionGeneration;
    final seekGen = _seekGeneration;
    // A coalesced tick belongs to the old position even if its timer fires after the seek.
    _seeking = true;
    final wasGateHolding = _gate?.holding ?? false;
    _gate?.release();
    // Reset buffer baseline to the seek target so stale pre-seek buffer never
    // computes a fake positive ahead (e.g. stalePreSeekBuffer - target).
    _engineBuffer = target;
    _demuxerCacheDuration = null;
    _demuxerEof = false;
    _demuxerCacheFull = false;
    _cancelSeekRestartGuard();
    _awaitingEngineSeek = _seekingPropertySupported;
    _positionTimer?.cancel();
    _positionTimer = null;
    _pendingPosition = null;
    _emitEvent(SeekRequested(target));
    try {
      markNative('mpv seek');
      await _player.seek(target);
      if (_disposed ||
          !_opened ||
          sessionGen != _sessionGeneration ||
          seekGen != _seekGeneration) {
        return;
      }
      final actual = _player.state.position;
      _engineBuffer = target;
      if (_awaitingEngineSeek && !_engineSeeking) {
        _seekRestartGuard = Timer(const Duration(milliseconds: 300), () {
          _seekRestartGuard = null;
          if (_disposed ||
              sessionGen != _sessionGeneration ||
              seekGen != _seekGeneration) {
            return;
          }
          if (_awaitingEngineSeek) {
            _awaitingEngineSeek = false;
            _evaluateGate();
          }
        });
      }
      _lastPositionEmission = DateTime.now();
      _emit(
        buffering.applyBuffered(
          mapper.applyPosition(_current, actual),
          _engineBuffer,
          demuxerCacheDuration: _demuxerCacheDuration,
        ),
      );
      _emitEvent(SeekCompleted(actual));
      if (wasGateHolding && _current.isPlaying) {
        unawaited(_player.play());
      }
    } catch (error, stack) {
      if (!_disposed && sessionGen == _sessionGeneration) {
        _emitFailure(PlaybackFailure.engineCrashed(cause: error, stack: stack));
      }
      rethrow;
    } finally {
      if (sessionGen == _sessionGeneration && seekGen == _seekGeneration) {
        _seeking = false;
      }
    }
    _evaluateGate();
  }

  @override
  Future<void> setRate(double rate) async {
    _checkUsable();
    if (!rate.isFinite) {
      throw ArgumentError.value(rate, 'rate', 'must be finite');
    }
    final value = rate.clamp(0.25, 4.0).toDouble();
    try {
      await _player.setRate(value);
      _emit(_current.copyWith(rate: value));
    } catch (error, stack) {
      if (!_disposed) _emitFailure(PlaybackFailure.engineCrashed(cause: error, stack: stack));
      rethrow;
    }
  }

  @override
  Future<void> setVolume(double volume) async {
    _checkUsable();
    if (!volume.isFinite) {
      throw ArgumentError.value(volume, 'volume', 'must be finite');
    }
    final value = volume.clamp(0.0, 1.0).toDouble();
    try {
      await _player.setVolume(mapVolumeToEngine(value));
    } catch (error, stack) {
      if (!_disposed) _emitFailure(PlaybackFailure.engineCrashed(cause: error, stack: stack));
      rethrow;
    }
  }

  @override
  Future<void> setSubtitleDelay(Duration delay) {
    final seconds = delay.inMicroseconds / Duration.microsecondsPerSecond;
    if (seconds < -10 || seconds > 10) {
      throw ArgumentError.value(
        delay,
        'delay',
        'must be within -10…10 seconds',
      );
    }
    return _queueLiveOption('sub-delay', seconds.toString(), seconds);
  }

  @override
  Future<void> setAudioDelay(Duration delay) {
    final seconds = delay.inMicroseconds / Duration.microsecondsPerSecond;
    if (seconds < -5 || seconds > 5) {
      throw ArgumentError.value(delay, 'delay', 'must be within -5…5 seconds');
    }
    return _queueLiveOption('audio-delay', seconds.toString(), seconds);
  }

  @override
  Future<void> setSubtitleScale(double scale) {
    if (!scale.isFinite || scale <= 0 || scale > 100) {
      throw ArgumentError.value(
        scale,
        'scale',
        'must be finite and within 0…100 (exclusive of 0)',
      );
    }
    return _queueLiveOption('sub-scale', scale.toString(), scale);
  }

  @override
  Future<void> setSubtitlePosition(int percent) {
    if (percent < 0 || percent > 100) {
      throw ArgumentError.value(percent, 'percent', 'must be within 0…100');
    }
    return _queueLiveOption('sub-pos', percent.toString(), percent.toDouble());
  }

  @override
  Future<void> setAspectRatio(String? ratio) {
    const ratios = <String, double>{
      '16:9': 16 / 9,
      '4:3': 4 / 3,
      '21:9': 21 / 9,
      '2.39:1': 2.39,
    };
    if (ratio != null && !ratios.containsKey(ratio)) {
      throw ArgumentError.value(
        ratio,
        'ratio',
        'must be an approved aspect ratio or null',
      );
    }
    return _queueLiveOption(
      'video-aspect-override',
      // Bundled mpv 0.36: -1 restores automatic aspect; 'no' disables aspect handling.
      ratio ?? '-1',
      ratios[ratio] ?? -1,
    );
  }

  @override
  Future<void> setEngineOptions(Map<String, String> options) {
    final result = _liveOptionTail.then((_) async {
      if (_disposed) {
        _logger.debug(
          'engine options ${options.keys.join(',')} dropped: controller closed',
        );
        return;
      }
      try {
        await _applyEngineOptions(options);
        final cache = _cacheProfile;
        if (cache != null && options.keys.any(EngineCacheProfile.managed)) {
          await _writeCache(cache.update(options));
        }
      } catch (error, stack) {
        if (!_disposed) _emitFailure(PlaybackFailure.engineCrashed(cause: error, stack: stack));
        rethrow;
      }
    });
    _liveOptionTail = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {},
    );
    return result;
  }

  @override
  Future<Map<String, String>> applyUserOptions(Map<String, String> options) {
    final result = _liveOptionTail.then((_) async {
      _checkUsable();
      final backend = _player.platform as mk.NativePlayer;
      final rejected = <String, String>{};
      for (final MapEntry(:key, :value) in options.entries) {
        if (EngineCacheProfile.managed(key)) {
          rejected[key] = 'Managed by the playback memory budget';
          continue;
        }
        try {
          await _setMpvProperty(backend, key, value);
        } on StateError catch (error) {
          rejected[key] = error.message;
          _logger.warn('custom mpv option rejected: ${error.message}');
        }
      }
      return rejected;
    });
    _liveOptionTail = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {},
    );
    return result;
  }

  @override
  Stream<Map<String, String>> get diagnostics => _diagnosticsController.stream;

  /// Reads each mpv property once, on demand (the stats overlay's 1 s
  /// refresh). mpv answers an error for a property with no value right now
  /// (e.g. `avsync` before the first frame); that is "not available", so the
  /// property is left out of the result rather than reported as an error.
  @override
  Future<Map<String, String>> readProperties(List<String> names) async {
    if (!_opened || _disposed) return const {};
    final native = _player.platform as mk.NativePlayer;
    final result = <String, String>{};
    for (final name in names) {
      try {
        markNative('mpv getProperty $name');
        final value = await native.getProperty(name);
        if (value.isNotEmpty) result[name] = value;
      } on Object {
        continue;
      }
    }
    return result;
  }

  /// Registers the mpv property observers once; mpv sends each property's
  /// current value right after it is observed, then on every change.
  Future<void> _observeDiagnostics() async {
    if (_diagnosticsObserved) return;
    _diagnosticsObserved = true;
    final backend = _player.platform as mk.NativePlayer;
    await backend.observeProperty('cache-buffering-state', (value) async {
      final progress = buffering.bufferingProgressFromMpv(value);
      if (_disposed || progress == null) return;
      _emit(_current.copyWith(bufferingProgress: progress));
    });
    await backend.observeProperty('seeking', (value) async {
      if (_disposed) return;
      _seekingPropertySupported = true;
      final nowSeeking = buffering.mpvFlagTrue(value);
      final wasSeeking = _engineSeeking || _awaitingEngineSeek;
      _engineSeeking = nowSeeking;
      _awaitingEngineSeek = false;
      _cancelSeekRestartGuard();
      if (!nowSeeking && wasSeeking) {
        _evaluateGate();
      }
    });
    for (final name in diagnosticProperties) {
      await backend.observeProperty(name, (value) async {
        if (_disposed) return;
        _diagnostics[name] = value;
        if (name == 'demuxer-cache-duration' &&
            !_seeking &&
            !_awaitingEngineSeek) {
          final parsed = buffering.demuxerCacheDurationFromMpv(value);
          _demuxerCacheDuration = parsed;
          if (_opened && parsed != null) {
            _emit(
              buffering.applyBuffered(
                _current,
                _engineBuffer,
                demuxerCacheDuration: _demuxerCacheDuration,
              ),
            );
            _evaluateGate();
          }
        }
        if (_diagnosticsScheduled) return;
        _diagnosticsScheduled = true;
        scheduleMicrotask(() {
          _diagnosticsScheduled = false;
          if (!_disposed && !_diagnosticsController.isClosed) {
            _diagnosticsController.add(Map.unmodifiable(_diagnostics));
          }
        });
      });
    }
  }

  Future<void> _applyBatchedProperties(
    mk.NativePlayer backend,
    Map<String, String> options,
  ) async {
    final batches = optionBatcher.planBatches(options);
    for (final batch in batches) {
      await Future.wait([
        for (final entry in batch.entries)
          _setMpvProperty(backend, entry.key, entry.value),
      ]);
    }
  }

  Future<void> _applyEngineOptions(Map<String, String> options) async {
    _checkUsable();
    final backend = _player.platform as mk.NativePlayer;
    final filtered = <String, String>{};
    var hasSubCodepage = false;
    for (final MapEntry(:key, :value) in options.entries) {
      if (EngineCacheProfile.managed(key)) continue;
      if (key == 'sub-codepage') {
        _subtitleEncoding = value;
        hasSubCodepage = true;
      }
      filtered[key] = value;
    }
    await _applyBatchedProperties(backend, filtered);
    if (hasSubCodepage && _opened && _externalSubtitleUris.isNotEmpty) {
      final tracks = await trackMetadata();
      for (final track in tracks.values) {
        if (track['type'] != 'sub' || track['external'] != true) continue;
        final path = track['external-filename'] as String?;
        if (path == null) {
          throw StateError('External subtitle path is missing');
        }
        final uri = Uri.parse(path);
        await _resolveSubtitleEncoding(uri.hasScheme ? uri : Uri.file(path));
        markNative('mpv command');
        await backend.command(['sub-reload', track['id'].toString()]);
      }
    }
  }

  /// The viewer's subtitle encoding choice; 'auto' is resolved per external
  /// file from its bytes (BOM or valid UTF-8 is utf-8, else cp1256), explicit
  /// choices pass through unchanged.
  String _subtitleEncoding = 'auto';

  Future<void> _resolveSubtitleEncoding(Uri uri) async {
    if (_subtitleEncoding != 'auto') return;
    final List<int> bytes;
    if (uri.isScheme('file')) {
      bytes = await File(uri.toFilePath()).readAsBytes();
    } else {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 5);
      try {
        // Subtitles are text: direct first, the backup proxy on failure.
        final response = await BackupRouter().send(
          client,
          'GET',
          uri,
          const {},
        );
        if (response.statusCode != HttpStatus.ok) {
          throw HttpException('Subtitle HTTP ${response.statusCode}', uri: uri);
        }
        final chunks = await response.toList().timeout(
          const Duration(seconds: 5),
        );
        bytes = [for (final chunk in chunks) ...chunk];
      } finally {
        client.close(force: true);
      }
    }
    var codepage = 'utf-8';
    final bom =
        bytes.length >= 2 &&
        ((bytes.length >= 4 &&
                bytes[0] == 0 &&
                bytes[1] == 0 &&
                bytes[2] == 0xfe &&
                bytes[3] == 0xff) ||
            (bytes[0] == 0xff && bytes[1] == 0xfe) ||
            (bytes[0] == 0xfe && bytes[1] == 0xff) ||
            (bytes.length >= 3 &&
                bytes[0] == 0xef &&
                bytes[1] == 0xbb &&
                bytes[2] == 0xbf));
    if (!bom) {
      try {
        utf8.decode(bytes);
      } on FormatException {
        codepage = 'cp1256';
      }
    }
    await _setMpvProperty(
      _player.platform as mk.NativePlayer,
      'sub-codepage',
      codepage,
    );
  }

  /// media_kit's `setProperty` discards mpv's return code, so a rejected name
  /// or value would go unnoticed. This calls libmpv directly and throws on a
  /// negative code.
  Future<void> _setMpvProperty(
    mk.NativePlayer backend,
    String name,
    String value, {
    bool skipRejected = false,
  }) async {
    if (setPropertyOverride case final override?) {
      await override(name, value, skipRejected: skipRejected);
      optionBatcher.record(name, value);
      return;
    }
    await backend.waitForPlayerInitialization;
    await backend.waitForVideoControllerInitializationIfAttached;
    final nameUtf8 = name.toNativeUtf8();
    final valueUtf8 = value.toNativeUtf8();
    final code = backend.mpv.mpv_set_property_string(
      backend.ctx,
      nameUtf8.cast(),
      valueUtf8.cast(),
    );
    calloc.free(nameUtf8);
    calloc.free(valueUtf8);
    if (code < 0) {
      final reason = backend.mpv
          .mpv_error_string(code)
          .cast<Utf8>()
          .toDartString();
      final error = StateError('mpv rejected $name=$value: $reason ($code)');
      _logger.error(
        'Native surface option rejected: $name=$value',
        error: error,
      );
      if (skipRejected) return;
      throw error;
    }
    optionBatcher.record(name, value);
  }

  @override
  Future<void> setFillScreen(bool enabled) =>
      _queueLiveOption('panscan', enabled ? '1' : '0', enabled ? 1 : 0);

  @override
  Future<void> setAudioOutput(AudioPlan plan) {
    final result = _liveOptionTail.then((_) => _setAudioOutput(plan));
    _liveOptionTail = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {},
    );
    return result;
  }

  Future<void> _setAudioOutput(AudioPlan plan) async {
    _checkUsable();
    try {
      final backend = _player.platform as mk.NativePlayer;
      for (final (property, value) in [
        ('audio-spdif', plan.audioSpdif),
        ('audio-channels', plan.audioChannels),
        ('af', plan.af),
      ]) {
        await _setMpvProperty(backend, property, value);
        markNative('mpv getProperty');
        final actual = await backend.getProperty(property);
        if (actual != value) {
          throw StateError(
            'mpv did not apply $property=$value (read back $actual)',
          );
        }
      }
    } catch (error, stack) {
      if (!_disposed) _emitFailure(PlaybackFailure.engineCrashed(cause: error, stack: stack));
      rethrow;
    }
  }

  Future<void> _queueLiveOption(
    String property,
    String value,
    double expected,
  ) {
    final closedAtCall = _disposed;
    final result = _liveOptionTail.then((_) {
      // Closed after this was queued: drop it. Called on an already closed
      // controller: _setLiveOption still throws StateError.
      if (_disposed && !closedAtCall) {
        _logger.debug('engine option $property dropped: controller closed');
        return Future<void>.value();
      }
      return _setLiveOption(property, value, expected);
    });
    // Keep the queue usable after rejection. The caller's result and failure event retain the error.
    _liveOptionTail = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {},
    );
    return result;
  }

  Future<void> _setLiveOption(
    String property,
    String value,
    double expected,
  ) async {
    _checkUsable();
    try {
      final backend = _player.platform as mk.NativePlayer;
      await _setMpvProperty(backend, property, value);
      markNative('mpv getProperty');
      final actual = double.tryParse(await backend.getProperty(property));
      if (actual == null ||
          !actual.isFinite ||
          (actual - expected).abs() > 0.00001) {
        throw StateError(
          'mpv did not apply $property=$value (read back $actual)',
        );
      }
    } catch (error, stack) {
      if (!_disposed) _emitFailure(PlaybackFailure.engineCrashed(cause: error, stack: stack));
      rethrow;
    }
  }

  /// An explicit audio / subtitle pick made through [selectTrack] before the
  /// default-track pass ran; the pass must keep it.
  bool get userPickedAudio => _userPickedAudio;
  bool get userPickedSubtitle => _userPickedSubtitle;
  bool _userPickedAudio = false;
  bool _userPickedSubtitle = false;
  bool _selectingDefaults = false;

  /// [selectTrack] for the default-track pass: not recorded as a user pick.
  Future<void> selectDefaultTracks(TrackSelection selection) async {
    _selectingDefaults = true;
    try {
      await selectTrack(selection);
    } finally {
      _selectingDefaults = false;
    }
  }

  @override
  Future<void> selectTrack(TrackSelection selection) async {
    _checkUsable();
    _requireOpen();
    if (!_selectingDefaults) {
      if (selection.audio != _current.selected.audio) _userPickedAudio = true;
      if (selection.subtitle != _current.selected.subtitle) {
        _userPickedSubtitle = true;
      }
    }
    try {
      _validateChoice(selection.video, _current.tracks.video);
      _validateChoice(selection.audio, _current.tracks.audio);
      _validateChoice(selection.subtitle, _current.tracks.subtitle);
      await _player.setVideoTrack(_toVideo(selection.video));
      // Re-selecting the track mpv already plays only makes it log "Track N is already selected."
      final audio = _toAudio(selection.audio);
      if (audio != _player.state.track.audio) await _player.setAudioTrack(audio);
      final subtitle = _toSubtitle(selection.subtitle);
      if (subtitle != _player.state.track.subtitle) {
        await _player.setSubtitleTrack(subtitle);
      }
      _emit(_current.copyWith(selected: selection));
    } catch (error, stack) {
      final failure = PlaybackFailure.trackSelectionFailed(
        trackId: _selectionId(selection),
        cause: error,
        stack: stack,
      );
      if (!_disposed) _emitFailure(failure);
      throw StateError(failure.toString());
    }
  }

  @override
  Future<void> addExternalSubtitle(Uri uri, {String? title, String? language}) async {
    _checkUsable();
    _requireOpen();
    if (!uri.isScheme('file') &&
        !uri.isScheme('http') &&
        !uri.isScheme('https')) {
      final error = ArgumentError.value(
        uri,
        'uri',
        'subtitle URI must be file or http(s)',
      );
      final failure = PlaybackFailure.subtitleLoadFailed(
        uri: uri,
        cause: error,
      );
      _logger.failure(failure);
      throw error;
    }
    final previous = _current.selected.subtitle;
    final key = uri.toString();
    if (_externalSubtitleUris.contains(key)) return;
    try {
      if (uri.isScheme('file') && !await File(uri.toFilePath()).exists()) {
        throw StateError('Subtitle file does not exist: $uri');
      }
      await _resolveSubtitleEncoding(uri);
      final before = _player.state.tracks.subtitle.length;
      await _player.setSubtitleTrack(
        mk.SubtitleTrack.uri(uri.toString(), title: title, language: language),
      );
      if (_player.state.tracks.subtitle.length <= before) {
        await _player.stream.tracks
            .firstWhere((tracks) => tracks.subtitle.length > before)
            .timeout(const Duration(seconds: 5));
      }
      if (previous.mode == TrackSelectionMode.off) {
        await _player.setSubtitleTrack(mk.SubtitleTrack.no());
      } else if (previous.mode == TrackSelectionMode.specific &&
          previous.id != null) {
        await _player.setSubtitleTrack(
          mk.SubtitleTrack(previous.id!, null, null),
        );
      }
      _externalSubtitleUris.add(key);
      _refreshFromPlayer();
    } catch (error, stack) {
      final failure = PlaybackFailure.subtitleLoadFailed(
        uri: uri,
        cause: error,
        stack: stack,
      );
      // A subtitle that cannot load is not a playback failure: the caller gets the error, playback goes on.
      if (!_disposed) _logger.failure(failure);
      throw StateError(failure.toString());
    }
  }

  @override
  Future<void> addExternalAudio(
    Uri uri, {
    String? title,
    String? language,
  }) async {
    _checkUsable();
    _requireOpen();
    if (!uri.isScheme('file') && !uri.isScheme('http') && !uri.isScheme('https')) {
      throw ArgumentError.value(uri, 'uri', 'audio URI must be file or http(s)');
    }
    try {
      final before = _player.state.tracks.audio.length;
      // mpv `audio-add ... select`: the added track plays at once.
      await _player.setAudioTrack(
        mk.AudioTrack.uri(uri.toString(), title: title, language: language),
      );
      if (_player.state.tracks.audio.length <= before) {
        await _player.stream.tracks
            .firstWhere((tracks) => tracks.audio.length > before)
            .timeout(const Duration(seconds: 15));
      }
      // media_kit records the selection under the URI; the list knows the track by mpv's id.
      final aid = await (_player.platform as mk.NativePlayer).getProperty('aid');
      final added = _player.state.tracks.audio.where((t) => t.id == aid).firstOrNull;
      if (added != null) await _player.setAudioTrack(added);
      _refreshFromPlayer();
    } catch (error, stack) {
      final failure = PlaybackFailure.trackSelectionFailed(
        trackId: uri.toString(),
        cause: error,
        stack: stack,
      );
      if (!_disposed) _emitFailure(failure);
      throw StateError(failure.toString());
    }
  }

  Future<Map<String, String>> readDiagnostics() async {
    _checkUsable();
    if (!_opened) return const <String, String>{};
    final video = _player.state.videoParams;
    final audio = _player.state.audioParams;
    final result = <String, String>{'backend': 'libmpv'};
    void add(String key, Object? value) {
      if (value != null && value.toString().isNotEmpty) {
        result[key] = value.toString();
      }
    }

    add('pixelFormat', video.pixelformat);
    add(
      'decoder',
      _player.state.track.video.decoder ??
          _player.state.track.video.codec ??
          (_player.state.tracks.video.isEmpty
              ? null
              : _player.state.tracks.video.first.codec),
    );
    add('colorPrimaries', video.primaries);
    add('transferFunction', video.gamma);
    add('fps', _player.state.track.video.fps ?? _containerFps);
    add('containerFormat', _containerFormat);
    if (video.w != null && video.h != null) {
      result['resolution'] = '${video.w}x${video.h}';
    }
    add('audioFormat', audio.format);
    add('audioChannels', audio.channels);
    add('audioDevice', _player.state.audioDevice.name);
    if (!result.containsKey('decoder') ||
        !result.containsKey('fps') ||
        !result.containsKey('containerFormat')) {
      try {
        final dynamic native = _player.platform;
        if (!result.containsKey('decoder')) {
          add('decoder', await native.getProperty('video-codec'));
        }
        if (!result.containsKey('fps')) {
          markNative('mpv getProperty');
          final value = (await native.getProperty('container-fps')).toString();
          if (value.isNotEmpty) add('fps', double.tryParse(value));
        }
        if (!result.containsKey('containerFormat')) {
          add('containerFormat', await native.getProperty('file-format'));
        }
      } catch (error, stack) {
        _logger.warn(
          'extended media diagnostics unavailable',
          error: error,
          stack: stack,
        );
      }
    }
    return result;
  }

  void _logDiagnostics() {
    unawaited(
      readDiagnostics()
          .then((map) {
            _logger.info('media diagnostics', data: map);
          })
          .catchError((error, stack) {
            _logger.warn(
              'media diagnostics unavailable',
              error: error,
              stack: stack,
            );
          }),
    );
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _sessionGeneration++;
    _seekGeneration++;
    _seeking = false;
    _engineSeeking = false;
    _awaitingEngineSeek = false;
    _cancelSeekRestartGuard();
    _seekCoalescer.reset();
    _positionTimer?.cancel();
    _positionTimer = null;
    _pendingPosition = null;
    _playReadErrors.cancel();
    _stopCacheGate();
    _bufferingDebouncer.dispose();
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    try {
      try {
        await surfaceOutput.dispose();
      } finally {
        // Keep charging after a timeout until disposal actually completes.
        await _player.dispose().then((_) {
          _cacheOwner?.close();
          _cacheOwner = null;
        }).timeout(const Duration(seconds: 3));
        await surfaceOutput.dispose(engineDisposed: true);
      }
    } on TimeoutException catch (error, stack) {
      _logger.warn('media engine teardown timed out');
      _emitFailure(PlaybackFailure.engineCrashed(cause: error, stack: stack));
    } catch (error, stack) {
      _logger.warn('media engine teardown failed', error: error, stack: stack);
      _emitFailure(PlaybackFailure.engineCrashed(cause: error, stack: stack));
    }
    await _stateController.close();
    await _eventController.close();
    await _mediaInfoController.close();
    await _diagnosticsController.close();
  }

  void _onPosition(Duration position) {
    // mpv can still report the previous file or playhead while open or seek is pending.
    if (!_opened || _awaitingFreshPosition || _seeking || _userStopped) {
      _pendingPosition = null;
      return;
    }
    if (_awaitingEngineSeek && !_engineSeeking && position != _current.position) {
      _awaitingEngineSeek = false;
      _cancelSeekRestartGuard();
    }
    _transientRecovery.observeDecodedProgress(
      position: position,
      playing: _current.isPlaying,
      buffering: _engineBuffering || (_gate?.holding ?? false),
    );
    final now = DateTime.now();
    if (_lastPositionEmission != null &&
        now.difference(_lastPositionEmission!) <
            const Duration(milliseconds: 250)) {
      _pendingPosition = position;
      _positionTimer ??= Timer(const Duration(milliseconds: 250), () {
        _positionTimer = null;
        final pending = _pendingPosition;
        _pendingPosition = null;
        if (pending != null && !_disposed && _opened && !_userStopped) {
          _lastPositionEmission = DateTime.now();
          _emit(
            buffering.applyBuffered(
              mapper.applyPosition(_current, pending),
              _engineBuffer,
              demuxerCacheDuration: _demuxerCacheDuration,
            ),
          );
        }
      });
      return;
    }
    _lastPositionEmission = now;
    _emit(
      buffering.applyBuffered(
        mapper.applyPosition(_current, position),
        _engineBuffer,
        demuxerCacheDuration: _demuxerCacheDuration,
      ),
    );
  }

  void _onDuration(Duration duration) {
    if (!_opened) return; // the previous file's; _refreshFromPlayer reads the new one
    _emit(
      buffering.applyBuffered(
        mapper.applyDuration(_current, duration),
        _engineBuffer,
        demuxerCacheDuration: _demuxerCacheDuration,
      ),
    );
  }

  void _onPlaying(bool playing) {
    // The engine paused by our gate is still "playing" as far as the viewer is concerned.
    if (!playing && _gate?.holding == true) return;
    _emit(mapper.applyPlaying(_current, playing));
    _bufferingDebouncer.update(
      engineBuffering: _engineBuffering,
      isPlaying: playing,
    );
  }

  void _onBuffering(bool value) {
    _engineBuffering = value;
    _bufferingDebouncer.update(
      engineBuffering: value,
      isPlaying: _current.isPlaying,
    );
  }

  void _onBuffer(Duration value) {
    if (!_opened || _seeking || _awaitingEngineSeek) return;
    _engineBuffer = value;
    _emit(
      buffering.applyBuffered(
        _current,
        value,
        demuxerCacheDuration: _demuxerCacheDuration,
      ),
    );
    _evaluateGate();
  }

  void _onCompleted(bool completed) {
    if (!completed) {
      _endedEmitted = false;
      if (_current.isCompleted) {
        _emit(mapper.applyCompleted(_current, false));
      }
      return;
    }
    if (_userStopped) {
      _termination = PlaybackTermination.userStop;
      return;
    }
    if (_pendingVideoDecoderError != null ||
        _decoderOpenLogs.any((entry) => entry.video && !entry.resolved)) {
      _termination = PlaybackTermination.failure;
      _emitFailure(
        _classifyFailure(
          StateError(_pendingVideoDecoderError ?? 'Could not open codec.'),
          StackTrace.current,
        ),
      );
      return;
    }
    if (_current.failure != null) {
      _termination = PlaybackTermination.failure;
      return;
    }
    final prematureStarvation =
        _playReadErrors.isActive ||
        (_gate?.holding ?? false) ||
        (_engineBuffering &&
            !_demuxerEof &&
            _current.duration > Duration.zero &&
            _current.position <
                _current.duration - const Duration(seconds: 2));
    if (prematureStarvation) {
      _termination = PlaybackTermination.bufferingStarvation;
      _logger.warn(
        'completed signal while buffering/starved before EOF; suppressed spurious PlaybackEnded',
      );
      return;
    }
    _termination = PlaybackTermination.trueEof;
    _emit(mapper.applyCompleted(_current, true));
    if (!_endedEmitted) {
      _endedEmitted = true;
      _emitEvent(const PlaybackEnded());
    }
  }

  void _onTracks(mk.Tracks tracks) {
    final mapped = mapTracks(tracks);
    _logger.debug(
      'tracks event: engine v=${mapped.video.length} a=${mapped.audio.length} s=${mapped.subtitle.length}; '
      'held before v=${_current.tracks.video.length} a=${_current.tracks.audio.length} s=${_current.tracks.subtitle.length}; '
      'opened=$_opened',
    );
    if (_opened &&
        mapped.video.isEmpty &&
        mapped.audio.isEmpty &&
        mapped.subtitle.isEmpty) {
      // mpv reports an empty list at end of file while the file is still loaded.
      _logger.debug('tracks event ignored: empty list while the file is open');
      return;
    }
    _emit(_current.copyWith(tracks: mapped));
    if (_opened && _current.chapters.isEmpty) {
      unawaited(_refreshChapters());
    }
    _publishMediaInfo();
  }

  void _onTrack(mk.Track track) {
    _emit(_current.copyWith(selected: mapSelection(track)));
    _publishMediaInfo();
  }

  int _mediaInfoGeneration = 0;

  /// Reads the current technical facts from mpv and emits them. Only the
  /// latest request may emit; a property mpv cannot report is simply unknown.
  Future<void> _publishMediaInfo() async {
    if (!_opened || _disposed) return;
    final generation = ++_mediaInfoGeneration;
    final native = _player.platform as mk.NativePlayer;
    Future<String?> read(String name) async {
      try {
        markNative('mpv getProperty $name');
        final value = await native.getProperty(name);
        return value.isEmpty ? null : value;
      } on Object {
        return null;
      }
    }

    Future<int?> readInt(String name) async =>
        int.tryParse(await read(name) ?? '') ??
        double.tryParse(await read(name) ?? '')?.round();
    Future<double?> readDouble(String name) async =>
        double.tryParse(await read(name) ?? '');

    final pixelFormat = await read('video-params/pixelformat');
    final size = await readInt('file-size');
    final durationSeconds = await readDouble('duration');
    final videoRate = await readInt('video-bitrate');
    final audioRate = await readInt('audio-bitrate');
    final fps = await readDouble('container-fps');
    final info = MediaInfo(
      container: mapper.pickContainerFormat(
        await read('file-format'),
        _openedPath,
      ),
      fileSizeBytes: size,
      duration: durationSeconds == null
          ? null
          : Duration(
              microseconds: (durationSeconds * Duration.microsecondsPerSecond)
                  .round(),
            ),
      bitrate: videoRate == null && audioRate == null
          ? (size != null && durationSeconds != null && durationSeconds > 0
                ? (size * 8 / durationSeconds).round()
                : null)
          : (videoRate ?? 0) + (audioRate ?? 0),
      videoCodec: await read('current-tracks/video/codec'),
      width: await readInt('video-params/w'),
      height: await readInt('video-params/h'),
      frameRate: fps != null && fps > 0 ? fps : null,
      bitDepth: pixelFormat == null
          ? null
          : int.tryParse(
                  RegExp(r'p0?(\d{2})(le|be)?$')
                          .firstMatch(pixelFormat)
                          ?.group(1) ??
                      '',
                ) ??
                8,
      colorMatrix: await read('video-params/colormatrix'),
      colorPrimaries: await read('video-params/primaries'),
      colorTransfer: await read('video-params/gamma'),
      audioCodec: await read('audio-codec-name'),
      audioChannels: await readInt('audio-params/channel-count'),
      audioChannelLayout: await read('audio-params/hr-channels'),
      audioSampleRate: await readInt('audio-params/samplerate'),
      subtitleFormat: await read('current-tracks/sub/codec'),
      dolbyVisionProfile: await readInt('current-tracks/video/dolby-vision-profile'),
    );
    if (generation == _mediaInfoGeneration && !_mediaInfoController.isClosed) {
      _latestMediaInfo = info;
      _mediaInfoController.add(info);
    }
  }

  /// mpv reports this when the track it auto-selects at load has no decoder
  /// (e.g. TrueHD on the stock build) and keeps playing the rest. While another
  /// audio track exists the failure is held until [defaultsApplied] (the
  /// default track-selection pass for this file has finished); then it is only
  /// logged if another audio track is now selected, and emitted if not. A file
  /// with a single audio track fails at once.
  static const _audioDecoderInit = 'initialize a decoder for codec';
  bool _defaultsDone = false;
  String? _heldDecoderCodec;
  String? _heldDecoderMessage;

  /// Codec of the audio track mpv currently has selected (an `auto` choice
  /// resolves to the track mpv picked), read from the engine's track list.
  Future<String?> _selectedAudioCodec() async {
    markNative('mpv getProperty');
    final raw = await (_player.platform as mk.NativePlayer).getProperty(
      'track-list',
    );
    for (final t in jsonDecode(raw) as List) {
      if (t is Map && t['type'] == 'audio' && t['selected'] == true) {
        return t['codec'] as String?;
      }
    }
    return null;
  }

  bool get _hasOtherAudio =>
      _player.state.tracks.audio
          .where((t) => t.id != 'auto' && t.id != 'no')
          .length >
      1;

  Future<void> _resolveDecoderError(String codec, String message) async {
    // mpv drops a track whose decoder failed, so no selection at all also
    // means nobody replaced it.
    final now = await _selectedAudioCodec();
    if (now == null || now == codec) {
      _emitFailure(_classifyFailure(StateError(message), StackTrace.current));
    } else {
      _logger.warn('audio track not decodable but replaced: $message');
    }
  }

  final _openReadErrors = OpenReadErrorGate();
  String? _pendingVideoDecoderError;
  List<({bool video, bool resolved})> _decoderOpenLogs = [];

  bool _overlayGoneLogged = false;

  void _onEngineLog(mk.PlayerLog entry) {
    if (debugLoggingOn) {
      _logger.debug('mpv ${entry.level} ${entry.prefix}: ${entry.text}');
    }
    if (entry.level == 'error' && entry.prefix == 'vo/mediacodec_embed') {
      final error = native.AndroidSurfaceException(entry.text.trim());
      final text = entry.text.trim();
      final size = RegExp(r'^overlay: invalid window dimensions (-?\d+)x(-?\d+)').firstMatch(text);
      if (size != null && (int.parse(size[1]!) < 0 || int.parse(size[2]!) < 0)) {
        // A negative size is -ENODEV: the overlay window is already destroyed (the player is closing). mpv skips
        // the frame, so this is not a failure.
        if (!_overlayGoneLogged) {
          _overlayGoneLogged = true;
          _logger.warn('Android overlay window is gone (closing?): $text');
        }
      } else if (text.startsWith('overlay:')) {
        // _emitFailure logs it once, with its code.
        _emitFailure(PlaybackFailure.engineCrashed(cause: error));
        FlutterError.reportError(
          FlutterErrorDetails(exception: error, library: 'playback'),
        );
      } else {
        _logger.error(
          'Android native overlay: ${entry.text.trim()}',
          error: error,
        );
      }
    }
    if (entry.level == 'error' &&
        (entry.prefix == 'vd' || entry.prefix == 'ad') &&
        entry.text.trim() == 'Could not open codec.') {
      _decoderOpenLogs = [
        ..._decoderOpenLogs,
        (video: entry.prefix == 'vd', resolved: false),
      ];
    }
  }

  void _onVideoParams(mk.VideoParams params) {
    // video-params comes from a decoded frame, not the container's dimensions.
    if ((params.w ?? 0) > 0 &&
        (params.h ?? 0) > 0 &&
        (params.pixelformat?.isNotEmpty ?? false)) {
      _resolveVideoDecoderLogs();
      if (_pendingVideoDecoderError != null) {
        _logger.warn(
          'video decoder initialization recovered with decoded frames',
        );
        _pendingVideoDecoderError = null;
      }
    }
    _publishMediaInfo();
  }

  void _resolveVideoDecoderLogs() {
    _decoderOpenLogs = [
      for (final entry in _decoderOpenLogs)
        (video: entry.video, resolved: entry.resolved || entry.video),
    ];
  }

  static final _trackAlreadySelected = RegExp(r'^Track \d+ is already selected\.$');
  static final _noAudioDevice = RegExp(
    r'^(?:There are no playback devices available|'
    r"Failed to initialize audio driver '[^']+'|"
    r'Could not open/initialize audio device -> no sound\.)$',
  );

  Future<void> _handlePlayReadError(String held, int sessionGen) async {
    if (_disposed ||
        sessionGen != _sessionGeneration ||
        _userStopped ||
        _current.failure != null) {
      return;
    }
    if (_transientRecovery.tryConsume(
      atPosition: _current.position,
      message: held,
    )) {
      _logger.warn(
        'transient read error stalled; attempting single bounded recovery: $held',
      );
      try {
        if (recoverTransientRead case final recover?) {
          await recover();
        } else if (_opened) {
          await seek(_current.position);
        }
        return;
      } catch (error, stack) {
        if (_disposed ||
            sessionGen != _sessionGeneration ||
            _userStopped ||
            _current.failure != null) {
          return;
        }
        _termination = PlaybackTermination.failure;
        _emitFailure(_classifyFailure(error, stack));
        return;
      }
    }
    _logger.warn('no progress after the read error, failing: $held');
    _termination = PlaybackTermination.failure;
    _emitFailure(_classifyFailure(StateError(held), StackTrace.current));
  }

  void _onEngineError(String message) {
    if (_disposed || _userStopped) return;
    if (isPermanentAuthMessage(message)) {
      _openReadErrors.end(loaded: false);
      _playReadErrors.cancel();
      _termination = PlaybackTermination.failure;
      _emitFailure(
        PlaybackFailure.sourceUnreachable(
          cause: StateError(message),
          stack: StackTrace.current,
        ),
      );
      return;
    }
    if (_openReadErrors.hold(message)) {
      _logger.warn('read error while opening, waiting for reconnect: $message');
      return;
    }
    if (message.trim().startsWith('tcp:')) {
      _logger.warn('read error while playing, waiting for reconnect: $message');
      final sessionGen = _sessionGeneration;
      _playReadErrors.hold(
        message,
        position: () => _player.state.position,
        playing: () => _player.state.playing,
        fail: (held) => unawaited(_handlePlayReadError(held, sessionGen)),
      );
      return;
    }
    // mpv tags this informational line as an error; playback is fine.
    if (_trackAlreadySelected.hasMatch(message.trim())) {
      _logger.debug('ignored mpv message: $message');
      return;
    }
    // Missing/unusable audio output drops sound but mpv keeps playing video.
    if (_noAudioDevice.hasMatch(message.trim())) {
      _logger.warn('audio output unavailable (playing without sound): $message');
      return;
    }
    // media_kit forwards log errors without their prefix. Keep the ordered
    // origins so an audio rejection with the same text remains a real failure.
    if (message.trim() == 'Could not open codec.' &&
        _decoderOpenLogs.isNotEmpty) {
      final entry = _decoderOpenLogs.first;
      _decoderOpenLogs = _decoderOpenLogs.skip(1).toList();
      if (entry.video) {
        if (!entry.resolved) _pendingVideoDecoderError = message;
        return;
      }
    }
    final codec = RegExp(r"codec '([^']+)'").firstMatch(message)?.group(1);
    if (message.contains(_audioDecoderInit) &&
        codec != null &&
        _hasOtherAudio) {
      if (_defaultsDone) {
        unawaited(_resolveDecoderError(codec, message));
      } else {
        _heldDecoderCodec = codec;
        _heldDecoderMessage = message;
      }
      return;
    }
    _emitFailure(_classifyFailure(StateError(message), StackTrace.current));
  }

  /// The default track-selection pass for the opened file is finished; a held
  /// audio decoder error is now resolved against the final selection.
  Future<void> defaultsApplied() async {
    _defaultsDone = true;
    final codec = _heldDecoderCodec;
    final message = _heldDecoderMessage;
    _heldDecoderCodec = null;
    _heldDecoderMessage = null;
    if (codec != null && message != null) {
      await _resolveDecoderError(codec, message);
    }
  }

  /// A kept-alive engine reopening the same file gets no track-list change
  /// event (the value did not change), so the list reset at open stays empty
  /// (G8b: 0 audio tracks while mpv had 2, 2026-11-09): read it once.
  Future<void> _readTracksIfMissed() async {
    final known = _current.tracks;
    final total = known.video.length + known.audio.length + known.subtitle.length;
    try {
      markNative('mpv getProperty');
      final raw = await (_player.platform as mk.NativePlayer).getProperty('track-list');
      final engine = tracksFromTrackListJson(raw);
      _logger.debug(
        'tracks read after open: engine v=${engine.video.length} a=${engine.audio.length} s=${engine.subtitle.length}; '
        'held v=${known.video.length} a=${known.audio.length} s=${known.subtitle.length}',
      );
      if (engine.video.length + engine.audio.length + engine.subtitle.length > total) {
        _logger.info('track list read from the engine: no change event after open');
        _emit(_current.copyWith(tracks: engine));
      }
    } on Object catch (error, stack) {
      // The change events still update the list; this read only fills a missed one.
      _logger.warn('track-list unreadable after open', error: error, stack: stack);
    }
  }

  void _refreshFromPlayer() {
    _current = PlaybackState(
      // Until open() has read mpv's time-pos, the engine state still holds the previous file's.
      position: _awaitingFreshPosition ? Duration.zero : _player.state.position,
      duration: _awaitingFreshPosition ? Duration.zero : _player.state.duration,
      bufferedAhead: Duration.zero,
      isPlaying: _player.state.playing,
      isBuffering: false,
      isCompleted: _player.state.completed,
      rate: _player.state.rate,
      tracks: mapTracks(_player.state.tracks),
      selected: mapSelection(_player.state.track),
      chapters: const <Chapter>[],
      // Opening metadata must not erase a terminal decoder error from this load.
      failure: _current.failure,
    );
    _emit(_current);
    _engineBuffer = _player.state.buffer;
    if (_engineBuffer > Duration.zero) {
      _emit(buffering.applyBuffered(_current, _engineBuffer));
    }
    _engineBuffering = _player.state.buffering;
    _bufferingDebouncer.update(
      engineBuffering: _engineBuffering,
      isPlaying: _current.isPlaying,
    );
  }

  Future<void> _refreshChapters() async {
    if (!_opened || _disposed) return;
    final dynamic native = _player.platform;
    try {
      markNative('mpv getProperty');
      final rawChapters = await native.getProperty('chapter-list');
      if (rawChapters is String) {
        final chapters = chaptersFromChapterListJson(rawChapters);
        if (!_disposed && _opened && chapters.isNotEmpty) {
          _emit(_current.copyWith(chapters: chapters));
        }
      }
    } catch (error, stack) {
      _logger.warn('media chapters unavailable', error: error, stack: stack);
    }
  }

  Future<void> _loadNativeMetadata() async {
    final dynamic native = _player.platform;
    try {
      markNative('mpv getProperty');
      final rawChapters = await native.getProperty('chapter-list');
      if (rawChapters is String) {
        _emit(_current.copyWith(chapters: chaptersFromChapterListJson(rawChapters)));
      }
    } catch (error, stack) {
      _logger.warn('media chapters unavailable', error: error, stack: stack);
    }
    try {
      markNative('mpv getProperty');
      final fps = double.tryParse(await native.getProperty('container-fps'));
      if (fps != null && fps.isFinite && fps > 0) _containerFps = fps;
    } catch (error, stack) {
      _logger.warn('media fps unavailable', error: error, stack: stack);
    }
    try {
      markNative('mpv getProperty');
      final format = await native.getProperty('file-format');
      if (format is String && format.isNotEmpty) _containerFormat = format;
    } catch (error, stack) {
      _logger.warn(
        'media container metadata unavailable',
        error: error,
        stack: stack,
      );
    }
  }

  void _emit(PlaybackState value) {
    _current = value;
    if (!_stateController.isClosed) _stateController.add(value);
  }

  void _emitEvent(PlaybackEvent event) {
    if (!_eventController.isClosed) _eventController.add(event);
  }

  void _emitFailure(PlaybackFailure failure) {
    _pendingVideoDecoderError = null;
    _resolveVideoDecoderLogs();
    _emit(_current.copyWith(failure: failure));
    _emitEvent(PlaybackFailed(failure));
    _logger.failure(failure);
  }

  void _validateChoice(TrackChoice choice, List<Track> available) {
    if (choice.mode == TrackSelectionMode.specific &&
        !available.any((track) => track.id == choice.id)) {
      throw ArgumentError('Unknown track id: ${choice.id}');
    }
  }

  String _selectionId(TrackSelection selection) =>
      selection.video.id ??
      selection.audio.id ??
      selection.subtitle.id ??
      'auto';

  mk.VideoTrack _toVideo(TrackChoice choice) => switch (choice.mode) {
    TrackSelectionMode.auto => mk.VideoTrack.auto(),
    TrackSelectionMode.off => mk.VideoTrack.no(),
    TrackSelectionMode.specific => mk.VideoTrack(choice.id!, null, null),
  };

  mk.AudioTrack _toAudio(TrackChoice choice) => switch (choice.mode) {
    TrackSelectionMode.auto => mk.AudioTrack.auto(),
    TrackSelectionMode.off => mk.AudioTrack.no(),
    TrackSelectionMode.specific => mk.AudioTrack(choice.id!, null, null),
  };

  mk.SubtitleTrack _toSubtitle(TrackChoice choice) => switch (choice.mode) {
    TrackSelectionMode.auto => mk.SubtitleTrack.auto(),
    TrackSelectionMode.off => mk.SubtitleTrack.no(),
    TrackSelectionMode.specific => mk.SubtitleTrack(choice.id!, null, null),
  };

  void _checkUsable() {
    if (_disposed) throw StateError('PlaybackController used after dispose()');
  }

  void _requireOpen() {
    if (!_opened) throw StateError('PlaybackController has no open media');
  }

  PlaybackFailure _classifyFailure(Object error, StackTrace stack) {
    if (error is PlaybackFailure) return error;
    final message = error.toString().toLowerCase();
    if (message.contains('unsupported') && message.contains('codec')) {
      return PlaybackFailure.unsupportedCodec(
        codec: error.toString(),
        cause: error,
        stack: stack,
      );
    }
    if (message.contains('decode') || message.contains('demux')) {
      return PlaybackFailure.decodeFailed(cause: error, stack: stack);
    }
    if (isPermanentAuthMessage(message) ||
        message.contains('network') ||
        message.contains('connection') ||
        message.contains('http') ||
        message.contains('tcp:')) {
      return PlaybackFailure.sourceUnreachable(cause: error, stack: stack);
    }
    return PlaybackFailure.openFailed(cause: error, stack: stack);
  }
}

/// Converts a public URI to the resource form expected by media_kit.
///
/// media_kit accepts local files as filesystem paths; using [Uri.toString]
/// leaves percent-escaped spaces in the path passed to libmpv.
String mediaKitResourceFor(Uri uri) =>
    uri.isScheme('file') ? uri.toFilePath() : uri.toString();

/// Converts the public 0..1 volume contract to media_kit's 0..100 scale.
double mapVolumeToEngine(double volume) =>
    volume.clamp(0.0, 1.0).toDouble() * 100.0;

Duration clampSeekTarget(Duration position, {required Duration duration}) {
  if (position < Duration.zero) return Duration.zero;
  if (duration > Duration.zero && position > duration) return duration;
  return position;
}

/// Tracks the last successfully applied mpv property values on an engine so
/// kept-alive reopens skip unchanged options and group independent property
/// updates into at most two sequential barriers (dependent options first, then
/// all remaining independent options concurrently).
final class EngineOptionBatcher {
  /// Session-scoped transient properties cleared on `resetForReuse()`, while
  /// stable engine configuration (`vo`, `hwdec`, cache defaults, audio pipeline,
  /// rendering options) is preserved across kept-alive reopens.
  static const Set<String> transientProperties = <String>{
    'start',
    'sub-delay',
    'audio-delay',
    'sub-scale',
    'sub-pos',
    'panscan',
    'video-aspect-override',
    'stream-lavf-o',
    'network-timeout',
    'cache-pause',
  };

  static const Set<String> _preBarrierProperties = <String>{
    'vo',
    'gpu-api',
    'gpu-context',
    'vd-lavc-software-fallback',
  };

  final Map<String, String> _applied = <String, String>{};

  Map<String, String> get appliedSnapshot => Map.unmodifiable(_applied);

  void record(String key, String value) {
    _applied[key] = value;
  }

  void forget(String key) {
    _applied.remove(key);
  }

  void clearTransient() {
    for (final key in transientProperties) {
      _applied.remove(key);
    }
  }

  void clearAll() {
    _applied.clear();
  }

  /// Returns only entries whose value differs from the last applied snapshot.
  Map<String, String> diff(Map<String, String> incoming) => <String, String>{
    for (final entry in incoming.entries)
      if (_applied[entry.key] != entry.value) entry.key: entry.value,
  };

  /// Splits changed options into at most two sequential barriers:
  /// - Barrier 1: prerequisite options (`vo`, `gpu-api`, `gpu-context`,
  ///   `vd-lavc-software-fallback`, plus whichever of `vf`/`hwdec` must precede
  ///   the other when both change together).
  /// - Barrier 2: all remaining independent changed options (applied concurrently).
  /// When only one barrier is needed, returns a single-element list.
  List<Map<String, String>> planBatches(Map<String, String> incoming) {
    final changed = diff(incoming);
    if (changed.isEmpty) return const <Map<String, String>>[];

    final keys = changed.keys.toList(growable: false);
    final vfIndex = keys.indexOf('vf');
    final hwdecIndex = keys.indexOf('hwdec');
    final hasVo = changed.containsKey('vo');

    final barrier1 = <String, String>{};
    final barrier2 = <String, String>{};

    for (final entry in changed.entries) {
      final key = entry.key;
      if (_preBarrierProperties.contains(key)) {
        barrier1[key] = entry.value;
      } else if (key == 'vf' && vfIndex >= 0 && hwdecIndex >= 0 && vfIndex < hwdecIndex) {
        // Removing a CPU filter before restoring opaque hwdec surface output.
        barrier1[key] = entry.value;
      } else if (key == 'hwdec' && !hasVo && vfIndex >= 0 && hwdecIndex >= 0 && hwdecIndex < vfIndex) {
        // Switching hwdec to -copy before attaching a CPU filter.
        barrier1[key] = entry.value;
      } else {
        barrier2[key] = entry.value;
      }
    }

    if (barrier1.isEmpty) return <Map<String, String>>[barrier2];
    if (barrier2.isEmpty) return <Map<String, String>>[barrier1];
    return <Map<String, String>>[barrier1, barrier2];
  }
}
