import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:ui/ui.dart' show InputTiming, ThumbnailPreviewController;
import 'package:transport/transport.dart' show HlsThroughputSource, OriginFailureSource, PlaybackLedger, StreamSourceImpl;
import 'package:platform_services/platform_services.dart'
    show
        AudioOutputServiceImpl,
        audioOutputLine,
        detectAudioCapability,
        planAudio;
import 'package:playback/playback.dart'
    show
        applyPreferredTracks,
        engineAudioOutputDriver,
        engineDecoderCodecs,
        warmUpPlaybackController;
import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier, VoidCallback, visibleForTesting;
import 'package:flutter/painting.dart' show MemoryImage;

import 'frame_stall_log.dart';
import 'hls_abr.dart';
import 'hls_start.dart';
import 'hls_subtitles.dart';
import 'origin_failure.dart';
import 'platform_policy.dart';
import 'playback_insight.dart';
import 'playback_resources.dart';
import 'player_settings.dart';
import 'transport_options.dart';

/// Display-matching failures already logged in this run.
final _displayMatchLogged = <String>{};

/// The session was closed (Back, another video) while it was still opening.
/// A normal cancel, not a playback failure.
final class PlaybackSessionClosed implements Exception {
  const PlaybackSessionClosed();
  @override
  String toString() => 'playback session closed while opening';
}

/// Ranks tracks by the fallback-chain step they reach on [model] (then by
/// channels, more first); null marks a track the engine cannot play.
int? Function(Track) audioRankFor(
  AudioOutputService audio,
  AudioCapabilityModel model,
  Set<String>? decoders,
) => (track) {
  final plan = audio.plan(track, model, decoders: decoders);
  return plan.step == AudioPlanStep.unplayable
      ? null
      : plan.step.index * 100 - plan.channels;
};

typedef PlaybackControllerFactory = PlaybackController Function();

/// The episode that follows the one just played, with its chosen source.
typedef NextEpisode = ({MediaItem media, SourceSpec source});

/// Owns one transport handle and one playback controller for one media item.
/// The seek hint is deliberately advisory: the engine's Range request remains
/// the authoritative transport demand.
final class PlaybackSession {
  PlaybackSession({
    required MediaItem media,
    required this.streamSource,
    required SourceSpec source,
    required this.controllerFactory,
    this.releaseController,
    this.reclaimIdleEngine,
    this.isReusedController,
    this.captureTransportWatermark,
    this.revokeTransportGeneration,
    this.progress,
    this.onProgressSaved,
    this.policy,
    this.settings,
    this.originalLanguage,
    this.askResume,
    this.nextSource,
    this.logger,
    this.playbackLedger,
    this.insight,
    this.subtitleFont = 'DejaVu Sans',
    this.httpPreflight,
    @visibleForTesting this.warmUpController,
    @visibleForTesting this.enableHwDecodeStallRecovery,
    @visibleForTesting this.clock,
    @visibleForTesting Duration hwDecodeStallThreshold = const Duration(
      seconds: 4,
    ),
    @visibleForTesting Duration hwDecodeRecoveryTimeout = const Duration(
      seconds: 6,
    ),
  }) : _hwDecodeMonitor = HwDecodeStallMonitor(
         stallThreshold: hwDecodeStallThreshold,
         recoveryTimeout: hwDecodeRecoveryTimeout,
       ) {
    _media = media;
    _source = source;
    _syncThumbnailPreview();
  }

  /// The item now playing; changes when auto-play moves to the next episode.
  MediaItem get media => _media;
  late MediaItem _media;
  final StreamSource streamSource;
  final PlaybackControllerFactory controllerFactory;
  final Future<void> Function(PlaybackController)? releaseController;
  final Future<bool> Function()? reclaimIdleEngine;
  final bool Function(PlaybackController)? isReusedController;

  /// Captures the monotonic `(hlsGeneration, httpGeneration)` watermark right
  /// after a transport handle opens so closing this session deterministically
  /// revokes all leases belonging to generation `<=` this watermark without
  /// touching newer generations.
  final ({int hlsGeneration, int httpGeneration}) Function()?
  captureTransportWatermark;

  /// Revokes all remaining transport leases/sockets belonging to generations
  /// `<= hlsGeneration` / `<= httpGeneration`.
  final void Function({required int hlsGeneration, required int httpGeneration})?
  revokeTransportGeneration;
  final ProgressRepository? progress;

  /// Called after the final position is saved on close (Home re-reads Continue watching).
  final VoidCallback? onProgressSaved;
  final PlatformPolicy? policy;

  /// The font the subtitle font setting's default stands for (see
  /// [subtitleEngineOptionsFor]).
  final String subtitleFont;

  /// Language and subtitle-size defaults applied when a video opens.
  final AppSettings? settings;

  /// The title's TMDB original_language, used when the file has no original flag.
  final String? originalLanguage;

  /// The resume prompt for the "Ask" setting; true resumes at the position.
  /// Without one, Ask resumes (the detail screen's Resume / Play choice is
  /// the prompt).
  final Future<bool> Function(Duration position)? askResume;

  /// The episode after [current] and its source, null when there is none;
  /// used when a video ends and "Auto-play next episode" is on.
  final Future<NextEpisode?> Function(MediaItem current, SourceSpec source)?
  nextSource;
  final AppLogger? logger;
  final PlaybackLedger? playbackLedger;
  PlaybackResources? _resources;

  /// Live diagnostics and custom-option notes for the Advanced page.
  final PlaybackInsight? insight;

  /// Optional lightweight HTTP preflight probe returning the HTTP status code
  /// (or `null` when inconclusive/unsupported). Returning 401/403/404/410 fails
  /// fast before engine or surface creation; returning 2xx unlocks concurrent
  /// `StreamSource.open` + engine/surface warm-up.
  final Future<int?> Function(Uri uri, Map<String, String> headers)?
  httpPreflight;

  /// Optional engine/surface warm-up hook (defaults to
  /// [warmUpPlaybackController]).
  final Future<void> Function(PlaybackController controller)? warmUpController;

  /// Overrides platform detection for 4K60 HEVC hardware decode stall recovery
  /// (defaults to `Platform.isAndroid`).
  final bool? enableHwDecodeStallRecovery;

  /// Injectable clock for deterministic stall-recovery testing.
  final DateTime Function()? clock;
  final HwDecodeStallMonitor _hwDecodeMonitor;
  Timer? _hwDecodeTimer;
  Map<String, String> _latestDiagnostics = const {};
  Uri? _lastOpenUri;
  Map<String, String> _lastOpenEngineOptions = const {};
  bool _hwDecodeRecovering = false;
  final ValueNotifier<String?> _decodeFallbackReason = ValueNotifier<String?>(
    null,
  );
  final ValueNotifier<bool> _decodeStallWarning = ValueNotifier<bool>(false);

  /// Explicit fallback reason when a struggling hardware decoder steps down
  /// (e.g. `mediacodec` -> `mediacodec-copy`), or `null` on the primary path.
  ValueListenable<String?> get decodeFallbackReason => _decodeFallbackReason;

  /// True when playback remained stalled at `0:00` even after bounded decode
  /// recovery, signaling UI to show a localized lower-resolution banner.
  ValueListenable<bool> get decodeStallWarning => _decodeStallWarning;
  StreamSubscription<Map<String, String>>? _diagnosticsSubscription;

  // Background preload: the next episode and its already opened source.
  NextEpisode? _preloadNext;
  StreamHandle? _preloadHandle;
  Future<void>? _preloadFuture;
  bool _preloadTried = false;
  bool _preloadCancelled = false;
  int _generation = 0;
  static int _nextTransportGeneration = 0;
  int _transportGeneration = 0;
  int _openedHlsWatermark = 0;
  int _openedHttpWatermark = 0;
  bool _hasConfirmedPlayback = false;
  Duration? _confirmedPosition;
  Duration? _confirmedDuration;
  bool _terminalErrorCheckpointed = false;

  int get generation => _generation;

  /// Monotonic global session/transport generation counter across all
  /// [PlaybackSession] instances.
  int get transportGeneration => _transportGeneration;

  final StreamController<PlaybackSessionSnapshot> _updates =
      StreamController<PlaybackSessionSnapshot>.broadcast();
  PlaybackController? _controller;
  StreamHandle? _handle;
  StreamSubscription<PlaybackState>? _stateSubscription;
  StreamSubscription<PlaybackEvent>? _eventSubscription;
  StreamSubscription<SourceStatus>? _statusSubscription;
  StreamSubscription<MediaInfo>? _mediaInfoSubscription;
  // ignore: cancel_subscriptions (cancelled through a local in _closeCurrent)
  StreamSubscription<SettingDef>? _settingsSubscription;
  bool _engineReady = false;

  // Adaptive HLS (hls_abr.dart): the stream's variants, fed by the relay's per-segment samples.
  HlsAbr? _abr;
  HlsStart? _hlsPlaying;
  Uri? _hlsMasterUri;

  /// The joined local .vtt files of the HLS subtitle renditions built so far, with their titles; a variant switch
  /// reopens the stream, which drops external subtitles, so they are added again from here (no new download).
  final List<(Uri, String?, String?)> _hlsSubFiles = [];
  Map<String, String> _openHeaders = const {};
  StreamSubscription<Object>? _abrSamples;
  Timer? _abrTimer;
  bool _switching = false;
  bool _ending = false;
  AppFailure? _transitionFailure;
  PlaybackState _playback = PlaybackState.initial();
  SourceStatus? _sourceStatus;
  AppFailure? _progressFailure;
  bool _wasPlaying = false;
  ({Duration target, Stopwatch clock})? _pendingSeek;
  bool _seekCompleted = false;
  bool _disposed = false;
  Map<String, Object> _audioNextVideo = const {};
  int _audioGeneration = 0;
  AudioPlan? _audioPlan;
  MediaInfo? _audioInfo;
  AudioCapabilityModel? _audioModel;
  AudioCapabilityModel? _pcmAudioModel;
  int _audioRouteGeneration = 0;
  Set<String>? _decoders;
  String? _audioLineId;
  bool _reusedEngine = false;
  String? _openedAudioChannels;
  String? _deferredAudioChannels;
  StreamSubscription<PlaybackState>? _deferredAudioSub;
  final ValueNotifier<String?> _audioOutput = ValueNotifier<String?>(null);

  /// Plain-text audio path of the playing track, for the Info tab.
  ValueListenable<String?> get audioOutput => _audioOutput;
  ThumbnailPreviewController? _thumbnailPreview;

  /// Optional local `.bif` sidecar preview controller (`null` for remote
  /// streams). Never downloads or generates storyboards.
  ThumbnailPreviewController? get thumbnailPreview => _thumbnailPreview;

  /// Reads a local `.bif` sidecar beside a [SourceKind.localFile] source;
  /// returns `null` for non-local streams or missing/unreadable files.
  static Future<Uint8List?> readLocalBifSidecar(SourceSpec source) async {
    if (source.kind != SourceKind.localFile) return null;
    try {
      final path = source.uri.isScheme('file')
          ? source.uri.toFilePath()
          : source.uri.path;
      if (path.isEmpty) return null;
      final dot = path.lastIndexOf('.');
      final stem = dot > path.lastIndexOf(Platform.pathSeparator)
          ? path.substring(0, dot)
          : path;
      for (final candidate in <String>['$stem.bif', '$path.bif']) {
        final file = File(candidate);
        if (await file.exists()) return await file.readAsBytes();
      }
      return null;
    } on FileSystemException {
      return null;
    }
  }

  void _syncThumbnailPreview() {
    if (_source.kind == SourceKind.localFile) {
      final controller = _thumbnailPreview ??= ThumbnailPreviewController(
        fetchBifBytes: (_) => readLocalBifSidecar(_source),
        decodeFrame: (bytes) async => MemoryImage(bytes),
      );
      controller.onItemChanged();
    } else {
      _thumbnailPreview?.dispose();
      _thumbnailPreview = null;
    }
  }

  late SourceSpec _source;

  /// Started when [start] begins; the `open-timing` lines for the player's first duration and first playing
  /// frame are measured from it.
  final Stopwatch _openClock = Stopwatch();
  bool _loggedDuration = false;
  bool _loggedPlaying = false;
  String? _pendingReadaheadRampTarget;

  /// Completes when the default track-selection pass for the opened file has
  /// finished (never throws).
  Future<void> defaultsDone = Future<void>.value();

  Stream<PlaybackSessionSnapshot> get updates => _updates.stream;
  PlaybackController? get controller => _controller;
  StreamHandle? get handle => _handle;

  /// The source being played now (changes when auto-play moves on).
  SourceSpec get source => _source;
  PlaybackSessionSnapshot get snapshot => PlaybackSessionSnapshot(
    playback: _playback,
    source: _sourceStatus,
    failure: _forUser(
      _transitionFailure ??
          // A stall is waiting, not failure: only a failed source is terminal.
          (_sourceStatus?.state == SourceState.stalled
              ? null
              : _sourceStatus?.failure) ??
          _playback.failure ??
          _progressFailure,
    ),
  );

  /// The failure with the real link in place of the loopback relay's address (see origin_failure.dart).
  AppFailure? _forUser(AppFailure? failure) {
    if (failure == null) return null;
    final handle = _handle;
    return originFailure(
      failure,
      origin: _source.uri,
      originNote: handle is OriginFailureSource ? (handle as OriginFailureSource).lastOriginFailure : null,
    );
  }

  Future<void> start({
    Map<String, String> headers = const {},
    Duration? resumeAt,
    double? contentFps,
    int? width,
    int? height,
    AudioStreamSpec? audioSpec,
  }) async {
    if (_disposed) {
      throw StateError('playback session is disposed');
    }
    if (_controller != null) {
      throw StateError('playback session already started');
    }

    final gen = ++_generation;
    _transportGeneration = ++_nextTransportGeneration;
    _openedHlsWatermark = 0;
    _openedHttpWatermark = 0;
    _preloadCancelled = false;
    _hasConfirmedPlayback = false;
    _confirmedPosition = null;
    _confirmedDuration = null;
    _terminalErrorCheckpointed = false;
    playbackLedger?.addPressureListener(onMemoryPressure);
    final log = logger;
    final values = settings?.values;
    final resources = log == null ? null : PlaybackResources(
      log, streamSource, _source,
      ledger: playbackLedger,
      diskCap: values == null ? null : cacheLimitFor(values),
      onPressureLevel: (level) => onMemoryPressure(level),
    );
    _resources = resources;
    try {
      await _startAttempt(
        headers,
        resumeAt,
        contentFps,
        width,
        height,
        audioSpec,
        gen,
      );
    } catch (error) {
      playbackLedger?.removePressureListener(onMemoryPressure);
      if (error is! PlaybackSessionClosed) resources?.failure(error);
      resources?.finish();
      rethrow;
    }
  }

  Future<void> _startAttempt(
    Map<String, String> headers,
    Duration? resumeAt,
    double? contentFps,
    int? width,
    int? height,
    AudioStreamSpec? audioSpec,
    int gen,
  ) async {
    _transitionFailure = null;
    _openClock
      ..reset()
      ..start();
    final values = settings?.values;
    _audioNextVideo = values == null
        ? const {}
        : {
            for (final def in audioSettingDefs)
              if (def.apply != SettingApply.live)
                def.id: values.read<Object>(def),
          };
    final remember = values == null || rememberPositionOf(values);
    final isHttpLike =
        _source.kind == SourceKind.httpUrl || _source.kind == SourceKind.hlsUrl;
    final preflightHeaders = headers.isEmpty ? _source.headers : headers;

    // Optional injected HTTP preflight (tests/overrides): production HTTP opens
    // skip any duplicate serial HEAD handshake and let StreamSource.open()
    // (RangeSupportProbe) validate the origin on a single connection before
    // instantiating mpv or mounting native VideoSurface.
    bool httpPreflightCleared = false;
    if (isHttpLike) {
      final probe = httpPreflight;
      if (probe != null) {
        final status = await probe(_source.uri, preflightHeaders);
        if (_disposed) throw const PlaybackSessionClosed();
        if (status != null && const {401, 403, 404, 410}.contains(status)) {
          throw TransportFailure.httpUnreachable(
            cause: 'HTTP preflight returned $status for ${_source.uri}',
          );
        }
        if (status != null && status >= 200 && status < 300) {
          httpPreflightCleared = true;
        }
      }
    }

    _preloadTried = false;
    final preloaded = _preloadHandle;
    final usePreloaded =
        preloaded != null && identical(_preloadNext?.source, _source);
    if (usePreloaded) {
      _preloadHandle = null;
      _preloadNext = null;
    } else {
      await _dropPreload();
    }

    Future<PlaybackProgress?> loadProgress() async {
      if (!remember || progress == null) return null;
      try {
        return await progress!.get(media.id);
      } catch (error, stack) {
        _progressFailure = UnexpectedFailure(cause: error, stack: stack);
        _emit();
        return null;
      }
    }

    Future<StreamHandle> openTransport() async {
      if (usePreloaded) return preloaded;
      final options = values == null
          ? const TransportOptions()
          : transportOptionsFor(values);
      StreamHandle opened;
      try {
        opened = await streamSource.open(_source, options: options);
      } on TransportFailure catch (error) {
        if (error.code != 'transport.memory.insufficient' ||
            reclaimIdleEngine == null) {
          rethrow;
        }
        final reclaimed = await reclaimIdleEngine!();
        if (!reclaimed) rethrow;
        logger?.info(
          'Reclaimed idle retained engine after transport.memory.insufficient; retrying stream open',
        );
        // Allow loopback relay teardown to observe client disconnect and release its lease.
        await Future<void>.delayed(const Duration(milliseconds: 50));
        opened = await streamSource.open(_source, options: options);
      }
      final watermark = captureTransportWatermark?.call();
      if (watermark != null) {
        if (watermark.hlsGeneration > _openedHlsWatermark) {
          _openedHlsWatermark = watermark.hlsGeneration;
        }
        if (watermark.httpGeneration > _openedHttpWatermark) {
          _openedHttpWatermark = watermark.httpGeneration;
        }
      }
      return opened;
    }

    Future<void> waitClosing() => _closing.timeout(
      _closingWait,
      onTimeout: () => logger?.warn(
        'previous player still closing after ${_closingWait.inSeconds} s; opening anyway',
      ),
    );

    final canOverlapEngineWarmUp = !isHttpLike || httpPreflightCleared;
    PlaybackProgress? saved;
    StreamHandle? openedHandle;
    PlaybackController? warmedController;
    final warmUp = warmUpController ?? warmUpPlaybackController;

    if (canOverlapEngineWarmUp) {
      Object? firstError;
      StackTrace? firstStack;
      void recordError(Object error, StackTrace stack) {
        firstError ??= error;
        firstStack ??= stack;
      }

      final progressFuture = loadProgress();
      final audioFuture = policy != null && _pcmAudioModel == null
          ? _detectAudioModels().then<(AudioCapabilityModel, AudioCapabilityModel)?>(
              (models) => models,
              onError: (Object error, StackTrace stack) {
                recordError(error, stack);
                return null;
              },
            )
          : Future<(AudioCapabilityModel, AudioCapabilityModel)?>.value(null);
      final transportFuture = openTransport().then<StreamHandle?>(
        (h) {
          openedHandle = h;
          return h;
        },
        onError: (Object error, StackTrace stack) {
          recordError(error, stack);
          return null;
        },
      );
      final engineFuture = () async {
        try {
          await waitClosing();
          if (_disposed || firstError != null) return;
          final c = controllerFactory();
          warmedController = c;
          await warmUp(c);
        } catch (error, stack) {
          recordError(error, stack);
        }
      }();

      final results = await Future.wait<Object?>([
        progressFuture,
        audioFuture,
        transportFuture,
        engineFuture,
      ]);
      saved = results[0] as PlaybackProgress?;
      final detectedModels =
          results[1] as (AudioCapabilityModel, AudioCapabilityModel)?;
      if (detectedModels != null) {
        _pcmAudioModel = detectedModels.$1;
        _audioModel = detectedModels.$2;
      }

      Future<void> teardownOverlap() async {
        final c = warmedController;
        warmedController = null;
        if (c != null) {
          final release = releaseController;
          if (release == null) {
            await c.dispose();
          } else {
            await release(c);
          }
        }
        final h = openedHandle;
        openedHandle = null;
        if (h != null) await h.dispose();
      }

      if (firstError != null) {
        await teardownOverlap();
        if (_disposed && firstError is! PlaybackSessionClosed) {
          throw const PlaybackSessionClosed();
        }
        Error.throwWithStackTrace(firstError!, firstStack!);
      }
      if (_disposed || openedHandle == null || warmedController == null) {
        await teardownOverlap();
        throw const PlaybackSessionClosed();
      }
      InputTiming.flowMark('play', 'handle'); // transport handle ready
      final terminalFailure = await _terminalHandleFailure(openedHandle!);
      if (terminalFailure != null) {
        await teardownOverlap();
        throw terminalFailure;
      }
    } else {
      final progressFuture = loadProgress();
      try {
        openedHandle = await openTransport();
      } catch (_) {
        // loadProgress() swallows its own errors into _progressFailure; wait for
        // it cleanly so no work leaks, then rethrow the original TransportFailure
        // directly instead of wrapping it in ParallelWaitError.
        await progressFuture;
        rethrow;
      }
      saved = await progressFuture;
      InputTiming.flowMark('play', 'handle'); // transport handle ready
      final terminalFailure = await _terminalHandleFailure(openedHandle);
      if (terminalFailure != null) {
        await openedHandle.dispose();
        throw terminalFailure;
      }
      // Two engines must not hold the hardware decoder and audio device at once
      // (Mi Box: the next clip's MediaCodec and AudioTrack failed while the last
      // player was still closing, log 2026-11-09 APP-06).
      await waitClosing();
      // Closed while the source was opening (Back during opening): nothing else owns this handle.
      if (_disposed) {
        await openedHandle.dispose();
        throw const PlaybackSessionClosed();
      }
      warmedController = controllerFactory();
    }

    final handle = openedHandle!;
    final controller = warmedController!;
    _handle = handle;
    _controller = controller;
    _resources?.mark('handleAcquired');
    _stateSubscription = controller.state.listen(_onState);
    _eventSubscription = controller.events.listen(_onEvent);
    _statusSubscription = handle.status.listen(_onSourceStatus);
    _mediaInfoSubscription = controller.mediaInfo.listen(_onMediaInfo);
    // The screen mounts the player (and its video view) now; open() below waits for that view.
    _emit();
    try {
      await policy?.start(
        controller: controller,
        contentFps: contentFps,
        width: width,
        height: height,
        audioSpec: audioSpec,
      );
      if (_disposed) throw const PlaybackSessionClosed();
      if (policy != null && _pcmAudioModel == null) {
        final models = await _detectAudioModels();
        if (_disposed) throw const PlaybackSessionClosed();
        _pcmAudioModel = models.$1;
        _audioModel = models.$2;
      }
      // A retained engine still holds the previous video's audio-spdif/channels;
      // resolve initial audio options and pass them to open() so they apply
      // after stop() and before loadfile.
      final preOpenAudio = values == null
          ? const <String, String>{}
          : await _audioOptions(controller, values, beforeOpen: true) ??
                const <String, String>{};
      // HLS master: open one variant (+ its audio renditions) instead of
      // letting FFmpeg read every variant playlist first (see hls_start.dart).
      // dispose() has already released the handle and controller.
      if (_disposed) throw const PlaybackSessionClosed();
      var playUri = handle.playbackUri;
      final masterUri = playUri;
      HlsStart? hls;
      if (_source.kind == SourceKind.hlsUrl) {
        try {
          final start = await resolveHlsStart(
            handle.playbackUri,
            tempDir: Directory('${Directory.systemTemp.path}/genotv-hls'),
            headers: _source.headers,
            speed: knownHlsSpeed(_source.uri.host),
          );
          if (start != null) {
            playUri = start.playUri;
            hls = start;
            logger?.info('HLS fast start: ${start.note}');
          }
        } catch (error, stack) {
          logger?.warn(
            'HLS master playlist not read; opening it as it is',
            error: error,
            stack: stack,
          );
        }
      }
      if (_disposed) throw const PlaybackSessionClosed();
      // A kept-alive engine (AudioDeviceKeepAlive keeps only loaded ones) still
      // holds the previous video's values: re-send its rendering settings too,
      // even after resetForReuse() clears duration to Duration.zero.
      final reused =
          (isReusedController?.call(controller) ?? false) ||
          controller.currentState.duration > Duration.zero;
      _reusedEngine = reused;
      _openedAudioChannels = preOpenAudio['audio-channels'];
      _deferredAudioChannels = null;
      _openHeaders = headers.isEmpty ? _source.headers : headers;
      _resources?.route(playUri);
      final isDirectHttp = _source.kind == SourceKind.httpUrl;
      final baseOpenEngineOptions = values == null
          ? const <String, String>{}
          : <String, String>{
              ...engineOptionsFor(
                values,
                scope: {
                  ...changedEngineSettings(values),
                  if (reused) ...renderingEngineSettings(),
                },
              ),
              ...preOpenAudio,
              ...subtitleEngineOptionsFor(values, defaultFont: subtitleFont),
            };
      String? rampTarget;
      final openEngineOptions = Map<String, String>.of(baseOpenEngineOptions);
      if (values != null && isDirectHttp) {
        final preset = values.read<String>(settingById('playback.cachePreset'));
        final customReadAhead = values.read<double>(
          settingById('playback.readAhead'),
        );
        final target = customReadAhead > 0
            ? customReadAhead.round()
            : switch (preset) {
                'Balanced' => 120,
                'Large' => 60,
                _ => 0,
              };
        if (preset != 'Low latency' && target > 2) {
          openEngineOptions['demuxer-readahead-secs'] = '2';
          rampTarget = '$target';
        }
      }
      _pendingReadaheadRampTarget = rampTarget;
      _lastOpenUri = playUri;
      _lastOpenEngineOptions = openEngineOptions;
      _hwDecodeMonitor.reset();
      _hwDecodeRecovering = false;
      _decodeFallbackReason.value = null;
      _decodeStallWarning.value = false;
      insight?.setDecodeFallbackReason(null);
      await controller.open(
        playUri,
        headers: _openHeaders,
        startAt: resumeAt ?? await _resumePosition(saved, values),
        engineOptions: openEngineOptions,
      );
      if (_disposed || gen != _generation) throw const PlaybackSessionClosed();
      if (controller.currentState.failure case final openFailure?) {
        _resources?.failure(openFailure);
        _emit();
        return;
      }
      _engineReady = true;
      _hasConfirmedPlayback = true;
      _confirmedPosition = controller.currentState.position;
      _confirmedDuration = controller.currentState.duration;
      _resources?.opened(controller, handle, playUri, reused: reused);
      InputTiming.flowMark('play', 'open'); // engine open returned
      if (hls != null && hls.master.variants.length > 1) _startAbr(handle, hls, masterUri);
      // Not awaited: subtitles are optional and never hold up the first frame.
      if (hls != null && hls.subtitles.isNotEmpty) unawaited(_loadHlsSubtitles(controller, hls.subtitles));
      _diagnosticsSubscription = controller.diagnostics.listen(
        (raw) {
          _latestDiagnostics = raw;
          _resources?.video(raw);
          insight?.update(raw);
          _checkHwDecodeStall();
        },
      );
      _startHwDecodeWatch();
      if (values != null) await _applyCustomOptions(controller, values);
      if (values != null) await _applyAudioSettings(controller, values);
      if (_disposed) throw const PlaybackSessionClosed();
      if (values != null) {
        _settingsSubscription = values.changes.listen(
          (def) => _onSettingChanged(controller, values, def),
        );
      }
      defaultsDone = _applyDefaults(controller, saved);
      _emit();
    } catch (error, stack) {
      if (error is! PlaybackSessionClosed) _resources?.failure(error);
      await _closeCurrent();
      if (_disposed && error is! PlaybackSessionClosed) throw const PlaybackSessionClosed();
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Checks whether [handle] is already in a terminal failed state before
  /// instantiating an engine controller or emitting a view state. Only
  /// `transport.http.no_range_support` is allowed to fall through to direct
  /// mpv playback.
  Future<TransportFailure?> _terminalHandleFailure(StreamHandle handle) async {
    SourceStatus? initial;
    final sub = handle.status.listen(
      (status) => initial ??= status,
      onError: (Object _) {},
    );
    try {
      for (var i = 0; i < 3 && initial == null; i++) {
        await Future<void>.microtask(() {});
      }
    } finally {
      await sub.cancel();
    }
    final status = initial;
    if (status == null || status.state != SourceState.failed) return null;
    final failure = status.failure;
    if (failure != null && failure.code == 'transport.http.no_range_support') {
      return null;
    }
    return failure ??
        const TransportFailure.httpUnreachable(
          cause: 'Source failed before playback engine start',
        );
  }

  Future<void> _loadHlsSubtitles(PlaybackController controller, List<HlsRendition> renditions) async {
    bool gone() => _disposed || _controller != controller;
    final clock = Stopwatch()..start();
    final preferred = playerLanguages.where((l) => l.code == settings?.preferredSubtitleLanguage).firstOrNull;
    Future<void> load(HlsRendition rendition) async {
      final title = rendition.name ?? rendition.language;
      try {
        final file = await downloadHlsSubtitle(
          rendition,
          dir: Directory('${Directory.systemTemp.path}/genotv-hls'),
          headers: _source.headers,
          cancelled: gone,
        );
        if (file == null || gone()) return;
        _hlsSubFiles.add((file.uri, title, rendition.language));
        // A switch in progress re-adds every file once its reopen is done.
        if (!_switching) await controller.addExternalSubtitle(file.uri, title: title, language: rendition.language);
        logger?.info('HLS subtitle "$title" ready +${clock.elapsedMilliseconds} ms');
      } catch (error, stack) {
        logger?.warn('HLS subtitle "$title" not loaded', error: error, stack: stack);
      }
    }

    await loadHlsSubtitlesInOrder(
      orderHlsSubtitles(renditions, preferred: preferred),
      load: load,
      bufferReady: () => _videoBuffered(gone),
      cancelled: gone,
    );
  }

  /// Completes when the video has [hlsSubtitleBuffer] buffered ahead (or everything left of it), or [gone].
  Future<void> _videoBuffered(bool Function() gone) async {
    while (!gone()) {
      final s = _playback;
      final all = s.duration > Duration.zero && s.position + s.bufferedAhead >= s.duration;
      if (s.bufferedAhead >= hlsSubtitleBuffer || all) return;
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }

  /// Other subtitle languages wait for this much video buffer (so they never take bandwidth from the picture).
  static const hlsSubtitleBuffer = Duration(seconds: 30);

  /// Test hook: no variant switching (the ABR-off baseline of the live checks).
  @visibleForTesting
  static bool debugAbrOff = false;

  void _startAbr(StreamHandle handle, HlsStart start, Uri masterUri) {
    if (handle is! HlsThroughputSource || debugAbrOff) return;
    final source = handle as HlsThroughputSource;
    final abr = _abr = HlsAbr(start.master.variants, start.variant);
    _hlsPlaying = start;
    _hlsMasterUri = masterUri;
    _abrSamples = source.samples.listen((sample) {
      abr.onSample(
        sample.bytes,
        sample.duration.inMicroseconds / 1000,
        sample.firstByte.inMicroseconds / 1000,
      );
      if (abr.estimator.canEstimate) rememberHlsSpeed(_source.uri.host, abr.estimator.estimate);
      _abrCheck();
    });
    // A stall is judged on the clock, between samples.
    _abrTimer = Timer.periodic(const Duration(seconds: 1), (_) => _abrCheck());
  }

  /// Test hook: switches to the HLS variant of [bandwidth] now, as the ABR would.
  @visibleForTesting
  Future<void> debugSwitchHls(int bandwidth) {
    final abr = _abr!;
    final to = abr.levels.indexWhere((v) => v.bandwidth == bandwidth);
    abr.current = to;
    return _switchHls(_controller!, abr, AbrMove('forced', to, abr.estimator.estimate, _playback.bufferedAhead.inMilliseconds / 1000));
  }

  void _abrCheck() {
    final abr = _abr;
    final controller = _controller;
    final handle = _handle;
    final state = _playback;
    // Not while opening or switching, and not on a live stream (no duration): a reopen there has no position to resume.
    if (abr == null ||
        controller == null ||
        handle is! HlsThroughputSource ||
        _switching ||
        !_engineReady ||
        !_loggedPlaying ||
        state.position <= Duration.zero ||
        state.duration <= Duration.zero) {
      return;
    }
    final move = abr.evaluate(
      now: _openClock.elapsed,
      bufferSec: state.bufferedAhead.inMilliseconds / 1000,
      buffering: state.isBuffering,
    );
    if (move != null) unawaited(_switchHls(controller, abr, move));
  }

  /// hls.js switches variant per segment; mpv cannot, so the switch reopens the one-variant master of the new
  /// variant at the current position and puts the audio and subtitle choice back.
  Future<void> _switchHls(PlaybackController controller, HlsAbr abr, AbrMove move) async {
    final playing = _hlsPlaying;
    final masterUri = _hlsMasterUri;
    if (playing == null || masterUri == null) return;
    _switching = true;
    final to = abr.levels[move.to];
    logger?.info(
      'HLS switch ${move.kind}: ${playing.variant.bandwidth} -> ${to.bandwidth} bit/s, '
      'bw=${move.bandwidth.round()}, buffer=${move.bufferSec.toStringAsFixed(1)}',
    );
    try {
      final next = await hlsStartFor(
        playing.master,
        to,
        Directory('${Directory.systemTemp.path}/genotv-hls'),
        masterUri,
      );
      if (_disposed || _controller != controller) return;
      final before = controller.currentState;
      final audio = before.tracks.audio.where((t) => t.id == before.selected.audio.id).firstOrNull;
      final subtitle = before.tracks.subtitle.where((t) => t.id == before.selected.subtitle.id).firstOrNull;
      // A cache stall pauses the engine (isPlaying false) while the viewer still wants to play.
      final wasPlaying = before.isPlaying || before.isBuffering;
      _resources?.route(next.playUri);
      final values = settings?.values;
      await controller.open(
        next.playUri,
        headers: _openHeaders,
        startAt: before.position,
        engineOptions: values == null ? const {} : engineOptionsFor(
          values,
          scope: {settingById('playback.cachePreset'), settingById('streaming.prebuffer')},
        ),
      );
      _hlsPlaying = next;
      if (_disposed || _controller != controller) return;
      if (_handle case final handle?) _resources?.opened(controller, handle, next.playUri, reused: true);
      for (final (uri, title, language) in List.of(_hlsSubFiles)) {
        try {
          await controller.addExternalSubtitle(uri, title: title, language: language);
        } catch (error, stack) {
          logger?.warn('HLS subtitle "$title" not added again', error: error, stack: stack);
        }
      }
      await _applyDefaults(controller, null);
      await _restoreTrack(controller, audio: audio, subtitle: subtitle, subtitleMode: before.selected.subtitle.mode);
      if (wasPlaying) await controller.play();
    } catch (error, stack) {
      logger?.error('HLS switch to ${to.bandwidth} bit/s failed', error: error, stack: stack);
    } finally {
      _switching = false;
    }
  }

  /// Selects the track of the reopened stream that is the same rendition (title and language) as [audio] / [subtitle].
  Future<void> _restoreTrack(
    PlaybackController controller, {
    Track? audio,
    Track? subtitle,
    TrackSelectionMode? subtitleMode,
  }) async {
    if (_disposed || _controller != controller) return;
    final state = controller.currentState;
    Track? same(List<Track> tracks, Track? wanted) =>
        wanted == null ? null : tracks.where((t) => t.title == wanted.title && t.language == wanted.language).firstOrNull;
    final audioChoice = same(state.tracks.audio, audio);
    final subtitleMatch = same(state.tracks.subtitle, subtitle);
    final subtitleChoice = subtitleMode == TrackSelectionMode.off
        ? const TrackChoice.off()
        : subtitleMatch == null
        ? null
        : TrackChoice.specific(subtitleMatch.id);
    if (audioChoice == null && subtitleChoice == null) return;
    await controller.selectTrack(
      TrackSelection(
        video: state.selected.video,
        audio: audioChoice == null ? state.selected.audio : TrackChoice.specific(audioChoice.id),
        subtitle: subtitleChoice ?? state.selected.subtitle,
      ),
    );
  }

  /// Applies the Advanced custom mpv options last, so they win. A line mpv
  /// rejects is listed under the field; playback is not affected.
  Future<void> _applyCustomOptions(
    PlaybackController controller,
    SettingsValues values,
  ) async {
    final parsed = parseCustomMpvOptions(
      values.read<String>(settingById('advanced.customMpvOptions')),
    );
    final rejected = {
      ...parsed.malformed,
      ...await controller.applyUserOptions(parsed.options),
    };
    insight?.customOptionsNote.value = rejected.isEmpty
        ? null
        : 'Rejected: ${rejected.entries.map((e) => '${e.key} (${e.value})').join('; ')}';
  }

  Future<Duration?> _resumePosition(
    PlaybackProgress? saved,
    SettingsValues? values,
  ) async {
    if (saved == null) return null;
    // Kodi 6.1 advanced defaults: ignore the first 180 s and the last 8 %.
    if (saved.position < const Duration(seconds: 180) ||
        saved.position >= saved.duration * 0.92) {
      return null;
    }
    final mode = values == null ? ResumeMode.ask : resumeModeOf(values);
    return switch (mode) {
      ResumeMode.always => saved.position,
      ResumeMode.never => null,
      ResumeMode.ask =>
        askResume == null || await askResume!(saved.position)
            ? saved.position
            : null,
    };
  }

  /// Applies a changed setting to the open video when it is a live one; a
  /// next-video setting waits for the next open. The engine reports a
  /// rejected value as a playback failure; the setting keeps the user's value.
  void _onSettingChanged(
    PlaybackController controller,
    SettingsValues values,
    SettingDef def,
  ) {
    if (_disposed || _controller != controller) return;
    final source = streamSource;
    if (def.target is TransportOption &&
        def.apply == SettingApply.live &&
        source is StreamSourceImpl) {
      unawaited(
        source
            .applyGlobalOptions(transportOptionsFor(values))
            .catchError(
              (Object error, StackTrace stack) => logger?.error(
                'applying transport setting ${def.id} failed',
                error: error,
                stack: stack,
              ),
            ),
      );
      return;
    }
    if (_engineReady && subtitleSettingDefs.contains(def)) {
      unawaited(
        controller
            .setEngineOptions(
              subtitleEngineOptionsFor(
                values,
                scope: {def},
                defaultFont: subtitleFont,
              ),
            )
            .catchError((Object error, StackTrace stack) {
              logger?.error(
                'applying subtitle setting ${def.id} failed',
                error: error,
                stack: stack,
              );
              _transitionFailure = error is AppFailure
                  ? error
                  : UnexpectedFailure(cause: error, stack: stack);
              _emit();
            }),
      );
      return;
    }
    if (_engineReady &&
        audioSettingDefs.contains(def) &&
        def.apply == SettingApply.live) {
      if (def.id == 'audio.outputDevice' && policy?.audio != null) {
        unawaited(
          _refreshAudioDevice(controller, values).catchError((
            Object error,
            StackTrace stack,
          ) {
            logger?.error(
              'refreshing audio output failed',
              error: error,
              stack: stack,
            );
            _transitionFailure = error is AppFailure
                ? error
                : UnexpectedFailure(cause: error, stack: stack);
            _emit();
          }),
        );
        return;
      }
      _audioLineId = null;
      _updateAudioLine(controller.currentState);
      if (_audioPlan == null) {
        unawaited(
          _applyAudioSettings(controller, values).catchError(
            (Object error, StackTrace stack) => logger?.error(
              'applying audio setting failed',
              error: error,
              stack: stack,
            ),
          ),
        );
      }
      return;
    }
    if (!_engineReady ||
        def.apply != SettingApply.live ||
        !engineSettingDefs.contains(def)) {
      return;
    }
    unawaited(
      controller
          .setEngineOptions(engineOptionsFor(values, scope: {def}))
          .catchError(
            (Object error, StackTrace stack) => logger?.error(
              'applying setting ${def.id} failed',
              error: error,
              stack: stack,
            ),
          ),
    );
  }

  Future<void> _applyDefaults(
    PlaybackController controller,
    PlaybackProgress? saved,
  ) async {
    final defaults = settings;
    PlayerLanguage? language(String? code) =>
        playerLanguages.where((l) => l.code == code).firstOrNull;
    // The session can end (or switch controllers) while these awaits run; that
    // is a normal end of this pass, not a failure to warn about.
    bool stale() => _disposed || _controller != controller;
    void warn(String what, Object error, StackTrace stack) {
      if (!stale()) logger?.warn(what, error: error, stack: stack);
    }

    // Each step is isolated so applyPreferredTracks always runs: it also tells
    // the engine the default track pass is finished.
    int? Function(Track)? rank;
    try {
      rank = await _audioRank(controller);
    } catch (error, stack) {
      warn('ranking audio tracks failed', error, stack);
    }
    try {
      if (defaults != null) {
        await controller.setEngineOptions(
          subtitleEngineOptionsFor(defaults.values, defaultFont: subtitleFont),
        );
      }
    } catch (error, stack) {
      warn('applying subtitle size default failed', error, stack);
    }
    if (stale()) return;
    try {
      await applyPreferredTracks(
        controller,
        audioRank: rank,
        rules: defaults == null
            ? null
            : trackRulesFor(
                defaults.values,
                logger: logger,
                nextVideo: _audioNextVideo,
              ),
        savedAudioTrackId: saved?.audioTrackId,
        savedSubtitleTrackId: saved?.subtitleTrackId,
        originalLanguage: _media.originalLanguage ?? originalLanguage,
        audio: language(defaults?.preferredAudioLanguage),
        subtitle: language(defaults?.preferredSubtitleLanguage),
      );
    } catch (error, stack) {
      warn('applying language defaults failed', error, stack);
    }
    if (stale()) return;
    // Covers files whose tracks never change after the model is ready.
    _updateAudioLine(controller.currentState);
  }

  /// Orders audio tracks by the fallback-chain step they reach on the current
  /// output (then by channels); null marks a track this engine cannot play.
  /// Null when there is no platform policy to read the output from.
  Future<(AudioCapabilityModel, AudioCapabilityModel)>
  _detectAudioModels() async {
    final audio = policy!.audio;
    final values = settings?.values;
    final pcmId =
        values?.read<String>(settingById('audio.outputDevice')) ?? 'auto';
    final passthrough =
        _audioNextVideo['audio.passthroughDevice'] as String? ?? '';
    final pcm = await detectAudioCapability(audio, deviceId: pcmId);
    final bitstream = passthrough.isEmpty || passthrough == pcmId
        ? pcm
        : await detectAudioCapability(audio, deviceId: passthrough);
    return (pcm, bitstream);
  }

  Future<void> _refreshAudioDevice(
    PlaybackController controller,
    SettingsValues values,
  ) async {
    final generation = ++_audioRouteGeneration;
    final models = await _detectAudioModels();
    if (!_engineReady ||
        !identical(controller, _controller) ||
        generation != _audioRouteGeneration) {
      return;
    }
    _pcmAudioModel = models.$1;
    _audioModel = models.$2;
    _audioLineId = null;
    _updateAudioLine(controller.currentState);
    if (_audioPlan == null) await _applyAudioSettings(controller, values);
  }

  Future<Map<String, String>?> _audioOptions(
    PlaybackController controller,
    SettingsValues values, {
    AudioPlan? plan,
    MediaInfo? info,
    bool beforeOpen = false,
  }) async {
    final generation = ++_audioGeneration;
    final audio = policy?.audio;
    final devices = audio is AudioOutputServiceImpl
        ? await audio.devices(
            passthroughDeviceId:
                _audioNextVideo['audio.passthroughDevice'] as String?,
          )
        : audio == null
        ? <AudioDevice>[]
        : await audio.devices();
    if (!(_engineReady || beforeOpen) ||
        !identical(controller, _controller) ||
        generation != _audioGeneration) {
      return null;
    }
    final ao = beforeOpen ? null : await engineAudioOutputDriver(controller);
    if (!(_engineReady || beforeOpen) ||
        !identical(controller, _controller) ||
        generation != _audioGeneration) {
      return null;
    }
    plan = _audioPlan ?? plan;
    info = _audioInfo ?? info;
    final bitstream =
        plan != null &&
        const {
          AudioPlanStep.bitstream,
          AudioPlanStep.dtsCore,
          AudioPlanStep.ac3Encode,
        }.contains(plan.step);
    final device = selectedAudioDevice(
      values,
      devices,
      bitstream: bitstream,
      logger: logger,
      nextVideo: _audioNextVideo,
    );
    final maxChannels =
        _sessionMaxChannels ??
        (_pcmAudioModel != null && _pcmAudioModel!.maxPcmChannels > 0
            ? _pcmAudioModel!.maxPcmChannels
            : null);
    final options = audioEngineOptionsFor(
      values,
      plan: plan,
      info: info,
      device: device,
      deviceId: selectedAudioDeviceId(
        values,
        devices,
        bitstream: bitstream,
        nextVideo: _audioNextVideo,
        passthroughDefault: audio is AudioOutputServiceImpl
            ? audio.passthroughDeviceId
            : null,
      ),
      passthroughAvailable: ao != 'null',
      maxChannels: maxChannels,
      nextVideo: _audioNextVideo,
    );
    // When Windows has no active audio endpoint, WASAPI fails to open and mpv
    // deselects the audio track (and aborts audio-only files with reason 4).
    // Falling back to the null sink keeps audio decoding and tracks intact.
    if (Platform.isWindows && audio != null && devices.isEmpty) {
      return {...options, 'ao': 'null', 'audio-spdif': ''};
    }
    return options;
  }

  Future<void> _applyAudioSettings(
    PlaybackController controller,
    SettingsValues values, {
    AudioPlan? plan,
    MediaInfo? info,
  }) async {
    final options = await _audioOptions(
      controller,
      values,
      plan: plan,
      info: info,
    );
    if (options == null) return;
    final requestedChannels = options['audio-channels'];
    // Changing audio-channels on a reused CoreAudio engine before playback
    // starts (position == 0) tears down the AO mid-restart and leaves it stuck.
    if (_reusedEngine &&
        controller.currentState.position == Duration.zero &&
        _openedAudioChannels != null &&
        requestedChannels != null &&
        requestedChannels != _openedAudioChannels) {
      _deferredAudioChannels = requestedChannels;
      _deferredAudioSub ??= controller.state.listen((s) {
        if (_disposed || !identical(controller, _controller)) {
          _deferredAudioSub?.cancel();
          _deferredAudioSub = null;
          return;
        }
        if (s.position > Duration.zero) {
          final target = _deferredAudioChannels;
          _deferredAudioChannels = null;
          _openedAudioChannels = target;
          _deferredAudioSub?.cancel();
          _deferredAudioSub = null;
          if (target != null) {
            unawaited(
              controller.setEngineOptions({'audio-channels': target}).catchError(
                (Object error, StackTrace stack) => logger?.error(
                  'applying deferred audio-channels failed',
                  error: error,
                  stack: stack,
                ),
              ),
            );
          }
        }
      });
      final immediate = Map<String, String>.of(options)
        ..['audio-channels'] = _openedAudioChannels!;
      await controller.setEngineOptions(immediate);
      return;
    }
    _deferredAudioChannels = null;
    await controller.setEngineOptions(options);
  }

  int? get _sessionMaxChannels {
    final audio = policy?.audio;
    return audio is AudioOutputServiceImpl ? audio.maxOutputChannels : null;
  }

  Future<int? Function(Track)?> _audioRank(
    PlaybackController controller,
  ) async {
    final audio = policy?.audio;
    if (audio == null) return null;
    final AudioCapabilityModel pcmModel;
    final AudioCapabilityModel model;
    if (_pcmAudioModel != null && _audioModel != null) {
      pcmModel = _pcmAudioModel!;
      model = _audioModel!;
    } else {
      final models = await _detectAudioModels();
      pcmModel = _pcmAudioModel = models.$1;
      model = _audioModel = models.$2;
    }
    final decoders = _decoders = await engineDecoderCodecs(controller);
    final values = settings?.values;
    if (values == null) return audioRankFor(audio, model, decoders);
    return (track) {
      final plan = planAudio(
        track,
        model,
        pcmModel: pcmModel,
        decoders: decoders,
        overrides: audioPlanOverridesFor(
          values,
          maxChannels: _sessionMaxChannels,
          nextVideo: _audioNextVideo,
        ),
      );
      return plan.step == AudioPlanStep.unplayable
          ? null
          : plan.step.index * 100 - plan.channels;
    };
  }

  /// Starts a new source after disposing the old controller and handle.
  Future<void> switchSource(SourceSpec next, {MediaItem? media}) async {
    if (_disposed) throw StateError('playback session is disposed');
    final resumeAt = media == null
        ? _controller?.currentState.position ?? _playback.position
        : null;
    _resources?.mark('switchSource');
    await _closeCurrent();
    if (media != null) _media = media;
    _source = next;
    _syncThumbnailPreview();
    await start(resumeAt: resumeAt);
  }

  /// Sessions still releasing their engine; the next session's engine waits
  /// for them, at most [_closingWait].
  static Future<void> _closing = Future<void>.value();
  static const _closingWait = Duration(seconds: 5);

  /// Test hook: a widget test's fake-async zone ends with its dispose chain
  /// unfinished, which would make the next test wait [_closingWait] for it.
  @visibleForTesting
  static void debugForgetClosing() => _closing = Future<void>.value();

  Future<void> dispose() async {
    if (_disposed) return;
    _resources?.mark('sessionDispose');
    _disposed = true;
    _generation++;
    _preloadCancelled = true;
    playbackLedger?.removePressureListener(onMemoryPressure);
    final closed = Completer<void>();
    final before = _closing;
    _closing = before.then((_) => closed.future);
    try {
      unawaited(_preloadFuture?.catchError((Object _) {}));
      await _dropPreload();
      await _closeCurrent();
      _thumbnailPreview?.dispose();
      _thumbnailPreview = null;
      await _updates.close();
    } finally {
      closed.complete();
    }
  }

  /// Explicitly stops active playback on user stop, checkpointing confirmed
  /// position and releasing callbacks, engine, and transport handle in order.
  Future<void> stop() async {
    if (_disposed) return;
    _generation++;
    _preloadCancelled = true;
    await _dropPreload();
    await _closeCurrent();
  }

  /// Reacts to system memory warning/critical events by cancelling next-episode
  /// preload immediately.
  void onMemoryPressure([
    MemoryPressureLevel level = MemoryPressureLevel.warning,
  ]) {
    if (level == MemoryPressureLevel.normal || _disposed) return;
    _preloadCancelled = true;
    unawaited(_dropPreload());
  }

  Future<void> _closeCurrent() async {
    final resources = _resources;
    _resources = null;
    resources?.mark('closing');
    try {
      await _releaseCurrent(resources);
    } catch (error) {
      resources?.failure(error);
      rethrow;
    } finally {
      resources?.finish();
    }
  }

  Future<void> _releaseCurrent(PlaybackResources? resources) async {
    _generation++;
    _preloadCancelled = true;
    playbackLedger?.removePressureListener(onMemoryPressure);
    if (progress != null &&
        _controller != null &&
        _hasConfirmedPlayback &&
        !_terminalErrorCheckpointed) {
      await _saveProgress();
      onProgressSaved?.call();
    }
    resources?.closing();
    final settings = _settingsSubscription;
    _settingsSubscription = null;
    _engineReady = false;
    _hasConfirmedPlayback = false;
    _confirmedPosition = null;
    _confirmedDuration = null;
    _terminalErrorCheckpointed = false;
    await settings?.cancel();
    await _deferredAudioSub?.cancel();
    _deferredAudioSub = null;
    _deferredAudioChannels = null;
    _openedAudioChannels = null;
    _reusedEngine = false;
    await _stateSubscription?.cancel();
    await _eventSubscription?.cancel();
    await _statusSubscription?.cancel();
    await _mediaInfoSubscription?.cancel();
    await _diagnosticsSubscription?.cancel();
    _diagnosticsSubscription = null;
    _hwDecodeTimer?.cancel();
    _hwDecodeTimer = null;
    _latestDiagnostics = const {};
    _hwDecodeRecovering = false;
    _hwDecodeMonitor.reset();
    _decodeFallbackReason.value = null;
    _decodeStallWarning.value = false;
    insight?.setDecodeFallbackReason(null);
    _abrTimer?.cancel();
    _abrTimer = null;
    await _abrSamples?.cancel();
    _abrSamples = null;
    _abr = null;
    _hlsPlaying = null;
    _hlsSubFiles.clear();
    _switching = false;
    insight?.update(const {});
    _pendingSeek = null;
    _seekCompleted = false;
    _mediaInfoSubscription = null;
    _stateSubscription = null;
    _eventSubscription = null;
    _statusSubscription = null;
    _audioOutput.value = null;
    _audioLineId = null;
    _audioPlan = null;
    _audioInfo = null;
    await policy?.stop();
    final controller = _controller;
    _controller = null;
    // Listeners rebind to the controller that replaces this one.
    _emit();
    if (controller != null) {
      final release = releaseController;
      if (release == null) {
        await controller.dispose();
        resources?.mark('engineDisposed');
      } else {
        await release(controller);
        resources?.mark('engineReleased');
      }
    }
    final handle = _handle;
    _handle = null;
    if (handle != null) {
      await handle.dispose();
      resources?.mark('handleReleased');
    }
    final hlsWatermark = _openedHlsWatermark;
    final httpWatermark = _openedHttpWatermark;
    _openedHlsWatermark = 0;
    _openedHttpWatermark = 0;
    if (hlsWatermark > 0 || httpWatermark > 0) {
      revokeTransportGeneration?.call(
        hlsGeneration: hlsWatermark,
        httpGeneration: httpWatermark,
      );
    }
  }

  void _onState(PlaybackState state) {
    if (state.failure case final failure?) {
      _resources?.failure(failure);
      unawaited(_checkpointTerminalError());
    } else if (_engineReady && !_switching) {
      _hasConfirmedPlayback = true;
      _confirmedPosition = state.position;
      if (state.duration > Duration.zero) _confirmedDuration = state.duration;
    }
    if (_playback.selected != state.selected) _resources?.mark('trackChange');
    if (_playback.isBuffering != state.isBuffering) {
      _resources?.mark(state.isBuffering ? 'buffering' : 'bufferRecovered');
    }
    final timing = logger?.scoped('open-timing');
    if (!_loggedDuration && state.duration > Duration.zero) {
      _loggedDuration = true;
      timing?.info('+${_openClock.elapsedMilliseconds} ms player knows the duration');
    }
    if (!_loggedPlaying && state.isPlaying && !state.isBuffering) {
      _loggedPlaying = true;
      _resources?.mark('firstPlaying');
      InputTiming.flowMark('play', 'first_frame');
      timing?.info('+${_openClock.elapsedMilliseconds} ms player first frame (playing)');
      final rampTarget = _pendingReadaheadRampTarget;
      final activeController = _controller;
      if (rampTarget != null && activeController != null && !_disposed) {
        _pendingReadaheadRampTarget = null;
        final gen = _generation;
        unawaited(
          activeController
              .setEngineOptions({'demuxer-readahead-secs': rampTarget})
              .catchError((Object error, StackTrace stack) {
                if (!_disposed && gen == _generation) {
                  logger?.warn(
                    'readahead ramp failed',
                    error: error,
                    stack: stack,
                  );
                }
              }),
        );
      }
    }
    final stopped = _wasPlaying && !state.isPlaying;
    _wasPlaying = state.isPlaying;
    _playback = state;
    final seek = _pendingSeek;
    if (seek != null &&
        _seekCompleted &&
        state.isPlaying &&
        !state.isBuffering &&
        (state.position - seek.target).abs() <= const Duration(seconds: 1)) {
      logger?.info(
        'seek ${seek.target.inMilliseconds} -> playing '
        '${seek.clock.elapsedMilliseconds} ms position_ms=${state.position.inMilliseconds}',
      );
      _pendingSeek = null;
    }
    _updateAudioLine(state);
    _checkHwDecodeStall();
    _emit();
    // A reopen resets the state to 0: that is not where the viewer stopped.
    if (stopped && !_switching) unawaited(_saveProgress());
    _maybePreload(state);
  }

  /// "Background preloading": at the watched threshold (90 %) the next
  /// episode's source is opened so transport starts fetching; the opened
  /// source is handed to the next playback.
  void _maybePreload(PlaybackState state) {
    final values = settings?.values;
    final next = nextSource;
    if (values == null ||
        next == null ||
        _preloadTried ||
        _preloadCancelled ||
        (playbackLedger?.underPressure ?? false) ||
        !_engineReady ||
        !values.read<bool>(settingById('performance.backgroundPreload')) ||
        state.duration <= Duration.zero ||
        state.position < state.duration * 0.9) {
      return;
    }
    _preloadTried = true;
    _preloadFuture = _preload(next, values, _generation);
  }

  Future<void> _preload(
    Future<NextEpisode?> Function(MediaItem, SourceSpec) next,
    SettingsValues values,
    int gen,
  ) async {
    try {
      final following = await next(_media, _source);
      if (following == null ||
          _disposed ||
          _preloadCancelled ||
          gen != _generation) {
        return;
      }
      final handle = await streamSource.open(
        following.source,
        options: transportOptionsFor(values),
      );
      if (_disposed || _preloadCancelled || gen != _generation) {
        await handle.dispose();
        return;
      }
      _preloadNext = following;
      _preloadHandle = handle;
    } catch (error, stack) {
      logger?.warn(
        'preloading the next episode failed',
        error: error,
        stack: stack,
      );
    }
  }

  Future<void> _dropPreload() async {
    final handle = _preloadHandle;
    _preloadHandle = null;
    _preloadNext = null;
    if (handle != null) await handle.dispose();
  }

  /// Shows the playing audio track's output path in the Info tab.
  void _updateAudioLine(PlaybackState state) {
    final audio = policy?.audio;
    final model = _audioModel;
    final id = state.selected.audio.id;
    if (audio == null || model == null || id == _audioLineId) return;
    _audioLineId = id;
    final track = state.tracks.audio.where((t) => t.id == id).firstOrNull;
    if (track == null) {
      _audioOutput.value = null;
      return;
    }
    final values = settings?.values;
    final plan = _audioPlan = values == null
        ? audio.plan(
            track,
            model,
            channels: _audioInfo?.audioChannels,
            decoders: _decoders,
          )
        : planAudio(
            track,
            model,
            pcmModel: _pcmAudioModel,
            channels: audioFilterOutputChannelsFor(
              values,
              sourceChannels: _audioInfo?.audioChannels,
              maxChannels: _sessionMaxChannels,
              model: model,
              nextVideo: _audioNextVideo,
            ),
            decoders: _decoders,
            overrides: audioPlanOverridesFor(
              values,
              maxChannels: _sessionMaxChannels,
              nextVideo: _audioNextVideo,
            ),
          );
    _audioOutput.value = audioOutputLine(track, plan);
    if (plan.reason != null || plan.lost.isNotEmpty) {
      logger?.info(
        'audio plan step=${plan.step.name} codec=${plan.outputCodec} '
        'channels=${plan.channels} fallbackReason=${plan.reason ?? '-'} '
        'lost=${plan.lost.join(',')}',
      );
    }
    final controller = _controller;
    if (controller == null) return;
    unawaited(
      (values == null
              ? controller.setAudioOutput(plan)
              : _applyAudioSettings(controller, values, plan: plan))
          .catchError(
            (Object error, StackTrace stack) => logger?.error(
              'applying audio output plan failed',
              error: error,
              stack: stack,
            ),
          ),
    );
  }

  /// The engine only knows the frame rate once the file is open, so the
  /// display is matched from the first media info that carries one; the lease
  /// is released by the policy's stop.
  void _onMediaInfo(MediaInfo info) {
    _resources?.mark('mediaInfo');
    final channelsChanged = _audioInfo?.audioChannels != info.audioChannels;
    _audioInfo = info;
    if (channelsChanged && _engineReady && _controller != null) {
      _audioLineId = null;
      _updateAudioLine(_controller!.currentState);
    }
    final controller = _controller;
    final values = settings?.values;
    if (_engineReady && controller != null && values != null) {
      unawaited(
        _applyAudioSettings(controller, values, info: info).catchError(
          (Object error, StackTrace stack) => logger?.error(
            'applying audio sample rate failed',
            error: error,
            stack: stack,
          ),
        ),
      );
    }
    final fps = info.frameRate;
    final p = policy;
    if (p == null || fps == null || fps <= 0) return;
    unawaited(
      p
          .matchDisplay(
            contentFps: fps,
            width: info.width,
            height: info.height,
            dynamicRange: info.dynamicRange,
          )
          .catchError(
            (Object error, StackTrace stack) {
              if (_displayMatchLogged.add(error.toString())) {
                logger?.warn(
                  'display matching failed (logged once per run)',
                  error: error,
                  stack: stack,
                );
              }
            },
          ),
    );
  }

  void _onSourceStatus(SourceStatus status) {
    _resources?.status = status;
    if (status.failure case final failure?) {
      _resources?.failure(failure);
      if (status.state == SourceState.failed) {
        unawaited(_checkpointTerminalError());
      }
    }
    if (_sourceStatus?.state != status.state) {
      _resources?.mark('sourceTransition');
      logger?.info(
        'source status=${status.state.name} '
        'available=${status.available.ranges} failure=${status.failure}',
      );
    }
    _sourceStatus = status;
    _emit();
  }

  void _onEvent(PlaybackEvent event) {
    if (event is PlaybackFailed) {
      _resources?.failure(event.failure);
      unawaited(_checkpointTerminalError());
    }
    if (event is PlaybackEnded) _resources?.mark('eof');
    if (event is SeekCompleted) _resources?.mark('seekCompleted');
    if (event is SeekRequested) {
      _resources?.mark('seek targetMs=${event.to.inMilliseconds}');
      _pendingSeek = (target: event.to, clock: Stopwatch()..start());
      _seekCompleted = false;
      logger?.info(
        'seek requested target_ms=${event.to.inMilliseconds} '
        'from_ms=${_playback.position.inMilliseconds} '
        'buffered_ahead_ms=${_playback.bufferedAhead.inMilliseconds}',
      );
      unawaited(_hintSeek(event.to));
    }
    if (event is SeekCompleted) _seekCompleted = true;
    if (event is PlaybackEnded) unawaited(_onEnded());
    _emit();
  }

  Future<void> _onEnded() async {
    if (_ending || _disposed) return;
    _ending = true;
    final outgoing = _controller;
    try {
      await _saveProgress(completed: true);
      final values = settings?.values;
      final next = nextSource;
      if (values == null || next == null || !autoPlayNextOf(values)) return;
      await _preloadFuture;
      final following = _preloadNext ?? await next(_media, _source);
      if (following == null || _disposed || outgoing != _controller) return;
      await switchSource(following.source, media: following.media);
      await _controller?.play();
    } catch (error, stack) {
      if (_disposed || (outgoing != _controller && _controller != null)) return;
      _transitionFailure = error is AppFailure
          ? error
          : UnexpectedFailure(cause: error, stack: stack);
      _emit();
      logger?.error(
        'starting the next episode failed',
        error: error,
        stack: stack,
      );
    } finally {
      _ending = false;
    }
  }

  Future<void> _hintSeek(Duration requested) async {
    final handle = _handle;
    final duration = _controller?.currentState.duration ?? _playback.duration;
    final totalBytes = handle?.totalBytes;
    if (handle == null || totalBytes == null || duration <= Duration.zero) {
      return;
    }
    final bounded = requested < Duration.zero
        ? Duration.zero
        : requested > duration
        ? duration
        : requested;
    // Estimate only: VBR content makes time-to-byte inexact by design.
    final offset =
        (totalBytes.toDouble() *
                bounded.inMicroseconds /
                duration.inMicroseconds)
            .round();
    logger?.info(
      'seek range_hint offset=$offset '
      'available=${_sourceStatus?.available.containsRange(ByteRange(offset, offset))}',
    );
    await handle.seekHint(offset);
  }

  Future<void> _checkpointTerminalError() async {
    if (_terminalErrorCheckpointed || !_hasConfirmedPlayback || _controller == null) {
      return;
    }
    _terminalErrorCheckpointed = true;
    await _saveProgress();
    onProgressSaved?.call();
  }

  Future<void> _saveProgress({bool completed = false}) async {
    final repository = progress;
    final values = settings?.values;
    if (repository == null ||
        _controller == null ||
        !_hasConfirmedPlayback ||
        (values != null && !rememberPositionOf(values))) {
      return;
    }
    final position = _confirmedPosition ?? _playback.position;
    final duration = _confirmedDuration ?? _playback.duration;
    try {
      final selected = _playback.selected;
      logger?.debug(
        'save progress ${media.id} ${position.inSeconds}/${duration.inSeconds}s',
      );
      await repository.upsert(
        PlaybackProgress(
          mediaId: media.id,
          position: position,
          duration: duration,
          updatedAt: DateTime.now().toUtc(),
          // Kodi 6.1: watched from 90 %.
          completed:
              completed ||
              _playback.isCompleted ||
              (duration > Duration.zero && position >= duration * 0.9),
          audioTrackId: selected.audio.id,
          subtitleTrackId: selected.subtitle.id,
        ),
      );
    } catch (error, stack) {
      _progressFailure = UnexpectedFailure(cause: error, stack: stack);
      _emit();
    }
  }

  bool get _hwDecodeWatchEnabled =>
      enableHwDecodeStallRecovery ?? Platform.isAndroid;

  void _startHwDecodeWatch() {
    _hwDecodeTimer?.cancel();
    if (!_hwDecodeWatchEnabled) return;
    _hwDecodeTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _checkHwDecodeStall(),
    );
  }

  /// Evaluates whether a constrained hardware decoder is stuck at `0:00` with
  /// buffered data ready and triggers at most one bounded `hwdec` fallback
  /// reopen before surfacing a lower-resolution warning.
  @visibleForTesting
  void checkHwDecodeStallNow() => _checkHwDecodeStall();

  void _checkHwDecodeStall() {
    if (!_hwDecodeWatchEnabled ||
        _disposed ||
        !_engineReady ||
        _switching ||
        _hwDecodeRecovering) {
      return;
    }
    final controller = _controller;
    if (controller == null) return;
    final state = _playback;
    if (state.position > Duration.zero) {
      _hwDecodeMonitor.observe(
        now: clock?.call() ?? DateTime.now(),
        position: state.position,
        isPlaying: state.isPlaying,
        dataReady: true,
        hwdecCurrent: _latestDiagnostics['hwdec-current'],
      );
      _hwDecodeTimer?.cancel();
      _hwDecodeTimer = null;
      return;
    }
    final dataReady =
        state.bufferedAhead > Duration.zero ||
        (_sourceStatus?.available.ranges.isNotEmpty ?? false) ||
        (_latestDiagnostics['demuxer-cache-duration'] != null &&
            (double.tryParse(_latestDiagnostics['demuxer-cache-duration']!) ??
                    0) >
                0);
    final decision = _hwDecodeMonitor.observe(
      now: clock?.call() ?? DateTime.now(),
      position: state.position,
      isPlaying: state.isPlaying,
      dataReady: dataReady,
      hwdecCurrent: _latestDiagnostics['hwdec-current'],
      width:
          _audioInfo?.width ??
          int.tryParse(_latestDiagnostics['video-params/w'] ?? ''),
      height:
          _audioInfo?.height ??
          int.tryParse(_latestDiagnostics['video-params/h'] ?? ''),
      fps: _audioInfo?.frameRate,
      videoCodec:
          _audioInfo?.videoCodec ?? _latestDiagnostics['video-codec'],
    );
    switch (decision.action) {
      case HwDecodeStallAction.none:
        return;
      case HwDecodeStallAction.fallbackToCopy:
      case HwDecodeStallAction.fallbackToSoftware:
        final reason = decision.fallbackReason!;
        final targetHwdec = decision.targetHwdec!;
        _decodeFallbackReason.value = reason;
        insight?.setDecodeFallbackReason(reason);
        logger?.warn('hwdec stall recovery: $reason');
        unawaited(_recoverHwDecodeStall(controller, targetHwdec));
      case HwDecodeStallAction.warnLowerResolution:
        final reason = decision.fallbackReason!;
        _decodeFallbackReason.value = reason;
        _decodeStallWarning.value = true;
        insight?.setDecodeFallbackReason(reason);
        logger?.warn('hwdec sustained stall: $reason');
        _hwDecodeTimer?.cancel();
        _hwDecodeTimer = null;
        unawaited(
          controller.pause().catchError((Object _, StackTrace _) {}),
        );
        _emit();
    }
  }

  Future<void> _recoverHwDecodeStall(
    PlaybackController controller,
    String targetHwdec,
  ) async {
    final uri = _lastOpenUri;
    if (uri == null || _disposed || !identical(controller, _controller)) return;
    _hwDecodeRecovering = true;
    try {
      final retryOptions = Map<String, String>.of(_lastOpenEngineOptions)
        ..['hwdec'] = targetHwdec
        ..['vd-lavc-software-fallback'] = 'yes';
      _lastOpenEngineOptions = retryOptions;
      await controller.open(
        uri,
        headers: _openHeaders,
        startAt: Duration.zero,
        engineOptions: retryOptions,
      );
      if (_disposed || !identical(controller, _controller)) return;
      await controller.play();
    } catch (error, stack) {
      logger?.warn(
        'hwdec stall recovery reopen failed',
        error: error,
        stack: stack,
      );
    } finally {
      _hwDecodeRecovering = false;
    }
  }

  void _emit() {
    if (!_updates.isClosed) _updates.add(snapshot);
  }
}

final class PlaybackSessionSnapshot {
  const PlaybackSessionSnapshot({
    required this.playback,
    required this.source,
    this.failure,
  });

  final PlaybackState playback;
  final SourceStatus? source;
  final AppFailure? failure;
}
