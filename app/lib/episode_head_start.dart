import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart' show MemoryPressureLevel;

/// Starts the provider lists of the ONE episode a series page has settled on
/// (SPEED_PLAN P7), so Play finds them ready. [settle] is called on every
/// focus change; only an episode that stays for [dwell] is opened, and
/// opening it replaces (stops) the previous one through [open]. Closing the
/// page calls [close] for the last one.
class EpisodeHeadStart {
  EpisodeHeadStart({
    required this.open,
    required this.close,
    this.dwell = const Duration(seconds: 1),
  });

  final void Function(MediaItem episode) open;
  final void Function(MediaItem episode) close;
  final Duration dwell;

  MediaItem? _active;
  Timer? _timer;

  void settle(MediaItem episode, {Duration? after}) {
    _timer?.cancel();
    if (_active?.id == episode.id) return;
    _timer = Timer(after ?? dwell, () {
      _active = episode;
      open(episode);
    });
  }

  /// Cancels any pending dwell timer and closes an active episode prefetch.
  void cancelPending() {
    _timer?.cancel();
    _timer = null;
    final last = _active;
    _active = null;
    if (last != null) close(last);
  }

  void onMemoryPressure([
    MemoryPressureLevel level = MemoryPressureLevel.warning,
  ]) {
    if (level == MemoryPressureLevel.normal) return;
    cancelPending();
  }

  void dispose() {
    cancelPending();
  }
}
