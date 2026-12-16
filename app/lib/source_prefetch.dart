import 'package:contracts/contracts.dart';
import 'package:core/core.dart' show MemoryPressureLevel;

import 'play_flow.dart';

/// Every provider's stream list for one movie, started when its detail page
/// opens so the play flow finds them ready (owner 2026-10-10). Movies only:
/// a show would cost one lookup per episode. [stop] runs when the page
/// closes so nothing keeps loading in the background.
class SourcePrefetch {
  SourcePrefetch(this.media, this._providers) {
    for (final entry in _providers) {
      final provider = entry.provider;
      if (provider == null) continue;
      final result = provider.resolve(media);
      // Failures are read by the play flow when it awaits the future; this
      // only keeps an unread failure from reaching the zone as unhandled.
      result.then<void>((_) {}, onError: (Object _) {});
      results[entry.id] = result;
    }
  }

  final MediaItem media;
  final List<PlayProviderEntry> _providers;
  final Map<String, Future<List<SourceSpec>>> results =
      <String, Future<List<SourceSpec>>>{};
  bool _stopped = false;

  void stop() {
    if (_stopped) return;
    _stopped = true;
    for (final entry in _providers) {
      entry.cancel?.call();
    }
  }
}

/// The one prefetch in flight (one movie page, or one episode of a series
/// page): opening another stops the previous, closing its title stops it.
class PrefetchSlot {
  PrefetchSlot(this._providers, {this.shouldSuppress});

  final List<PlayProviderEntry> Function() _providers;
  final bool Function()? shouldSuppress;

  /// The running prefetch; the play flow reads it when its media matches.
  SourcePrefetch? current;

  void open(MediaItem media) {
    current?.stop();
    if (shouldSuppress?.call() ?? false) {
      current = null;
      return;
    }
    current = SourcePrefetch(media, _providers());
  }

  void close(MediaItem media) {
    if (current?.media.id != media.id) return;
    current!.stop();
    current = null;
  }

  /// Stops and clears any active prefetch immediately (e.g., on memory warning).
  void cancelAll() {
    current?.stop();
    current = null;
  }

  void onMemoryPressure([
    MemoryPressureLevel level = MemoryPressureLevel.warning,
  ]) {
    if (level == MemoryPressureLevel.normal) return;
    cancelAll();
  }
}
