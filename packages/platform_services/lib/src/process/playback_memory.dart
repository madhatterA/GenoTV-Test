import 'dart:async';
import 'dart:io';

import 'package:core/core.dart' show MemoryPressureLevel;
import 'package:flutter/widgets.dart';

import '../channel/platform_channel.dart';
import '../channel/platform_events.dart';

/// The portable process counters are deliberately distinct from OS memory
/// headroom. Rss includes allocations outside playback and is not PSS.
final class PlaybackMemory with WidgetsBindingObserver {
  PlaybackMemory({
    this.onPressure,
    this.onPressureLevel,
    required this.onLifecycle,
    PlatformChannel? channel,
    Stream<PlatformEvent>? events,
  }) {
    try {
      _binding = WidgetsBinding.instance..addObserver(this);
    } catch (_) {
      // The command-line test runner or headless environment may have no Flutter binding.
    }
    try {
      final stream =
          events ?? (channel == null ? null : platformEvents(channel));
      if (stream != null) {
        _events = stream.listen(
          (event) {
            if (event.type == PlatformEventType.memoryPressure) {
              handlePressure(event.pressureLevel ?? MemoryPressureLevel.warning);
            }
          },
          onError: (Object _) {
            // Unavailable or broken native event stream must fail softly.
            _channelAvailable = false;
          },
          cancelOnError: false,
        );
        _channelAvailable = true;
      }
    } catch (_) {
      _channelAvailable = false;
    }
  }

  final VoidCallback? onPressure;
  final void Function(MemoryPressureLevel level)? onPressureLevel;
  final ValueChanged<String> onLifecycle;
  WidgetsBinding? _binding;
  StreamSubscription<PlatformEvent>? _events;
  bool _channelAvailable = false;
  bool _disposed = false;

  /// True when either Flutter's binding observer or a platform pressure stream
  /// attached cleanly.
  bool get callbacksAvailable => _binding != null || _channelAvailable;

  static int currentResidentBytes() => ProcessInfo.currentRss;
  int get residentBytes => currentResidentBytes();
  String get os => Platform.operatingSystem;
  int get processId => pid;

  void handlePressure([MemoryPressureLevel level = MemoryPressureLevel.warning]) {
    if (_disposed || level == MemoryPressureLevel.normal) return;
    onPressureLevel?.call(level);
    onPressure?.call();
  }

  @override
  void didHaveMemoryPressure() => handlePressure(MemoryPressureLevel.warning);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_disposed) onLifecycle(state.name);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _binding?.removeObserver(this);
    _binding = null;
    unawaited(_events?.cancel());
    _events = null;
    _channelAvailable = false;
  }
}
