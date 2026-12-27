import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

class PlayerViewModel extends ChangeNotifier {
  PlayerViewModel({required this.controller}) {
    _state = controller.currentState;
    _subscription = controller.state.listen(_onState);
    try {
      _eventsSubscription = controller.events.listen(_onEvent);
    } on NoSuchMethodError {
      _eventsSubscription = null;
    }
  }

  static const double maxSubtitleDelaySeconds = 10.0;
  static const double maxAudioDelaySeconds = 5.0;

  /// While the chrome is hidden only the position moves on screen, so
  /// position-only ticks reach the UI at 1 Hz (THRESHOLDS); the latest one is
  /// held and delivered, never dropped. Any other change is immediate.
  bool get chromeVisible => _chromeVisible;
  set chromeVisible(bool value) {
    if (_chromeVisible == value) return;
    _chromeVisible = value;
    if (value) _flush();
  }

  bool _chromeVisible = true;
  static const _hiddenInterval = Duration(seconds: 1);
  PlaybackState? _pending;
  Timer? _cooldown;

  final ValueNotifier<double> _subtitleDelaySeconds = ValueNotifier<double>(0.0);
  final ValueNotifier<double> _audioDelaySeconds = ValueNotifier<double>(0.0);

  /// Current per-video subtitle timing offset in seconds (`-10.0..10.0`).
  double get subtitleDelaySeconds => _subtitleDelaySeconds.value;
  ValueListenable<double> get subtitleDelay => _subtitleDelaySeconds;

  /// Current per-video audio lip-sync delay in seconds (`-5.0..5.0`).
  double get audioDelaySeconds => _audioDelaySeconds.value;
  ValueListenable<double> get audioDelay => _audioDelaySeconds;

  void _onEvent(PlaybackEvent event) {
    if (event is MediaOpened) {
      if (_subtitleDelaySeconds.value != 0.0 || _audioDelaySeconds.value != 0.0) {
        _subtitleDelaySeconds.value = 0.0;
        _audioDelaySeconds.value = 0.0;
        notifyListeners();
      }
    }
  }

  /// Adjusts subtitle timing offset by [delta] seconds (typically `±0.5 s`),
  /// clamped to `-10.0..10.0`, and applies it immediately via [PlaybackController.setSubtitleDelay].
  Future<void> adjustSubtitleDelay(double delta) =>
      setSubtitleDelaySeconds(_subtitleDelaySeconds.value + delta);

  /// Sets subtitle timing offset to [seconds] (clamped to `-10.0..10.0`).
  Future<void> setSubtitleDelaySeconds(double seconds) async {
    final clamped = ((seconds.clamp(-maxSubtitleDelaySeconds, maxSubtitleDelaySeconds) * 100).round() / 100);
    final delay = Duration(milliseconds: (clamped * 1000).round());
    await controller.setSubtitleDelay(delay);
    if (_subtitleDelaySeconds.value != clamped) {
      _subtitleDelaySeconds.value = clamped;
      notifyListeners();
    }
  }

  /// Adjusts audio lip-sync delay by [delta] seconds (typically `±0.1 s` or `±0.5 s`),
  /// clamped to `-5.0..5.0`, and applies it immediately via [PlaybackController.setAudioDelay].
  Future<void> adjustAudioDelay(double delta) =>
      setAudioDelaySeconds(_audioDelaySeconds.value + delta);

  /// Sets audio lip-sync delay to [seconds] (clamped to `-5.0..5.0`).
  Future<void> setAudioDelaySeconds(double seconds) async {
    final clamped = ((seconds.clamp(-maxAudioDelaySeconds, maxAudioDelaySeconds) * 100).round() / 100);
    final delay = Duration(milliseconds: (clamped * 1000).round());
    await controller.setAudioDelay(delay);
    if (_audioDelaySeconds.value != clamped) {
      _audioDelaySeconds.value = clamped;
      notifyListeners();
    }
  }

  /// Resets both subtitle and audio sync delays back to `0.0 s`.
  Future<void> resetSyncDelays() async {
    await Future.wait([
      setSubtitleDelaySeconds(0.0),
      setAudioDelaySeconds(0.0),
    ]);
  }

  void _onState(PlaybackState state) {
    final held = _state;
    final positionOnly =
        state.duration == held.duration &&
        state.isPlaying == held.isPlaying &&
        state.isBuffering == held.isBuffering &&
        state.isCompleted == held.isCompleted &&
        state.rate == held.rate &&
        identical(state.tracks, held.tracks) &&
        identical(state.selected, held.selected) &&
        identical(state.chapters, held.chapters) &&
        identical(state.failure, held.failure);
    if (!_chromeVisible && positionOnly && _cooldown != null) {
      _pending = state;
      return;
    }
    _emit(state);
    if (!_chromeVisible) {
      _cooldown?.cancel();
      _cooldown = Timer(_hiddenInterval, _onCooldown);
    }
  }

  void _onCooldown() {
    _cooldown = null;
    final pending = _pending;
    if (pending == null) return;
    _emit(pending);
    _cooldown = Timer(_hiddenInterval, _onCooldown);
  }

  void _flush() {
    final pending = _pending;
    if (pending != null) _emit(pending);
  }

  void _emit(PlaybackState state) {
    _pending = null;
    _state = state;
    live.value = state;
    notifyListeners();
  }

  final PlaybackController controller;

  /// Every state event, for the few widgets that show the position.
  late final ValueNotifier<PlaybackState> live = ValueNotifier(_state);
  late PlaybackState _state;
  late final StreamSubscription<PlaybackState> _subscription;
  late final StreamSubscription<PlaybackEvent>? _eventsSubscription;

  PlaybackState get state => _state;
  Duration get position => _state.position;
  Duration get duration => _state.duration;
  bool get isPlaying => _state.isPlaying;
  bool get isBuffering => _state.isBuffering;
  PlaybackFailure? get failure => _state.failure;

  @override
  void dispose() {
    _cooldown?.cancel();
    _subscription.cancel();
    _eventsSubscription?.cancel();
    _subtitleDelaySeconds.dispose();
    _audioDelaySeconds.dispose();
    live.dispose();
    super.dispose();
  }
}

/// Hands the live [PlaybackState] to the widgets that show the position, so
/// a tick rebuilds only them and not the whole player chrome.
class LivePlaybackState
    extends InheritedNotifier<ValueNotifier<PlaybackState>> {
  const LivePlaybackState({
    required ValueNotifier<PlaybackState> live,
    required super.child,
    super.key,
  }) : super(notifier: live);

  /// The live state when a scope is above [context], else [fallback].
  static PlaybackState of(BuildContext context, PlaybackState fallback) =>
      context
          .dependOnInheritedWidgetOfExactType<LivePlaybackState>()
          ?.notifier!
          .value ??
      fallback;
}
