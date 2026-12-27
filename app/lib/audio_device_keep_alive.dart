import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/widgets.dart';
import 'package:playback/playback.dart' show HdrPolicy;
// Needed so idle keep-alive stops active mpv media/loopback sockets immediately.
// ignore: implementation_imports
import 'package:playback/src/controller/media_kit_playback_controller.dart'
    show MediaKitPlaybackController;
import 'package:transport/transport.dart' show PlaybackLedger;

/// Keeps one paused engine (and its audio output) between player routes.
/// Kodi macOS 1.13: awake for one idle minute; zero while the app is unfocused.
final class AudioDeviceKeepAlive with WidgetsBindingObserver {
  static const idleLimit = Duration(minutes: 1);

  AudioDeviceKeepAlive({
    required this.settings,
    required this.create,
    required this.hdrPolicy,
    required this.logger,
    this.ledger,
    this.stopMedia,
    this.releaseIdleLease,
    this.onControllerDisposed,
  }) {
    WidgetsBinding.instance.addObserver(this);
    ledger?.addPressureListener(_onLedgerPressure);
    _changes = settings.changes.listen((_) {
      if (!enabled || _retainedPolicy != hdrPolicy()) {
        unawaited(
          _discard().catchError((Object error, StackTrace stack) {
            logger.error(
              'releasing retained audio device failed',
              error: error,
              stack: stack,
            );
          }),
        );
      }
    });
  }

  final SettingsValues settings;
  final PlaybackController Function(HdrPolicy) create;
  final HdrPolicy Function() hdrPolicy;
  final AppLogger logger;
  final PlaybackLedger? ledger;

  /// Optional override to stop active media/loopback proxy connections before
  /// retaining an idle engine. Defaults to [MediaKitPlaybackController.stop].
  final Future<void> Function(PlaybackController controller)? stopMedia;

  /// Releases the controller's `EngineCacheLease` immediately upon entering
  /// idle keep-alive so zero bytes remain promised while idle.
  final FutureOr<void> Function(PlaybackController controller)? releaseIdleLease;

  /// Invoked after a controller is permanently disposed so owners can drop
  /// per-controller lease wrappers.
  final void Function(PlaybackController controller)? onControllerDisposed;

  /// Whether an idle audio-device handle is currently retained.
  bool get hasRetainedEngine => _retained != null;
  final _policies = <PlaybackController, HdrPolicy>{};
  final _reused = Set<PlaybackController>.identity();
  late final StreamSubscription<SettingDef> _changes;
  PlaybackController? _retained;
  HdrPolicy? _retainedPolicy;
  Future<void> _releasing = Future<void>.value();
  bool _disposed = false;

  Timer? _idle;

  bool get _focused {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _expire();
  }

  @override
  void didHaveMemoryPressure() => _expire();

  void _onLedgerPressure(MemoryPressureLevel level) {
    if (level != MemoryPressureLevel.normal) _expire();
  }

  /// Releases any retained idle paused engine immediately on memory pressure.
  Future<void> onMemoryPressure([
    MemoryPressureLevel level = MemoryPressureLevel.warning,
  ]) {
    if (level == MemoryPressureLevel.normal) return Future<void>.value();
    return _discard();
  }

  /// Immediately disposes any idle retained engine (releasing its cache lease
  /// and any paused loopback media socket). Returns true if one was retained.
  Future<bool> discardIdle() async {
    final hadRetained = _retained != null;
    await _discard();
    return hadRetained;
  }

  void _expire() => unawaited(
    _discard().catchError((Object error, StackTrace stack) {
      logger.error(
        'releasing retained audio device failed',
        error: error,
        stack: stack,
      );
    }),
  );

  bool get enabled =>
      settings.read(settingById('audio.deviceKeepAlive')) == true;

  /// Whether [controller] was returned from the retained pool via [acquire].
  bool isReused(PlaybackController controller) => _reused.contains(controller);

  PlaybackController acquire() {
    if (_disposed) throw StateError('audio device retention is disposed');
    final policy = hdrPolicy();
    if (enabled && _retained != null && _retainedPolicy == policy) {
      final controller = _retained!;
      _idle?.cancel();
      _retained = null;
      _retainedPolicy = null;
      _reused.add(controller);
      controller.resetForReuse();
      return controller;
    }
    final controller = create(policy);
    _policies[controller] = policy;
    _reused.remove(controller);
    return controller;
  }

  Future<void> _stopActiveMedia(PlaybackController controller) async {
    final override = stopMedia;
    if (override != null) {
      await override(controller);
      return;
    }
    if (controller is MediaKitPlaybackController) {
      await controller.stop();
    }
  }

  Future<void> _releaseCacheLease(PlaybackController controller) async {
    final release = releaseIdleLease;
    if (release != null) {
      await release(controller);
    }
  }

  Future<void> _disposeController(PlaybackController controller) async {
    await _releaseCacheLease(controller);
    try {
      await controller.dispose();
    } finally {
      onControllerDisposed?.call(controller);
    }
  }

  Future<void> release(PlaybackController controller) async {
    _reused.remove(controller);
    if (!_disposed &&
        enabled &&
        _focused &&
        !(ledger?.underPressure ?? false) &&
        _policies[controller] == hdrPolicy()) {
      if (controller.currentState.duration == Duration.zero) {
        // Its file never finished loading: its network read may be stuck. Never reuse it.
        _policies.remove(controller);
        await _disposeController(controller);
        return;
      }
      try {
        await controller.pause();
      } on StateError {
        // Released while still opening (no media yet): nothing to keep alive.
        _policies.remove(controller);
        await _disposeController(controller);
        return;
      }
      // Hard invariant on idle transition: stop active media/loopback proxy
      // sockets and release 100% of EngineCacheLease bytes before entering the
      // idle keep-alive state. Only the lightweight audio-device handle stays.
      await _stopActiveMedia(controller);
      await _releaseCacheLease(controller);
      await _discard();
      // A setting or pressure signal can change while pause/stop/disposal awaits.
      if (!_disposed &&
          enabled &&
          _focused &&
          !(ledger?.underPressure ?? false) &&
          _policies[controller] == hdrPolicy()) {
        _idle = Timer(idleLimit, _expire);
        _retained = controller;
        _retainedPolicy = _policies[controller];
        return;
      }
    }
    _policies.remove(controller);
    await _disposeController(controller);
  }

  Future<void> _discard() {
    _idle?.cancel();
    final controller = _retained;
    _retained = null;
    _retainedPolicy = null;
    if (controller != null) {
      _policies.remove(controller);
      _releasing = _releasing.then((_) => _disposeController(controller));
    }
    return _releasing;
  }

  Future<void> dispose() async {
    _disposed = true;
    _idle?.cancel();
    ledger?.removePressureListener(_onLedgerPressure);
    WidgetsBinding.instance.removeObserver(this);
    await _changes.cancel();
    await _discard();
  }
}
