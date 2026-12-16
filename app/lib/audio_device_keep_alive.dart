import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/widgets.dart';
import 'package:playback/playback.dart' show HdrPolicy;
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
        await controller.dispose();
        return;
      }
      try {
        await controller.pause();
      } on StateError {
        // Released while still opening (no media yet): nothing to keep alive.
        _policies.remove(controller);
        await controller.dispose();
        return;
      }
      await _discard();
      // A setting or pressure signal can change while pause/disposal awaits.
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
    await controller.dispose();
  }

  Future<void> _discard() {
    _idle?.cancel();
    final controller = _retained;
    _retained = null;
    _retainedPolicy = null;
    if (controller != null) {
      _policies.remove(controller);
      _releasing = _releasing.then((_) => controller.dispose());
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
