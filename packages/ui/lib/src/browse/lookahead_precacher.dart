import 'dart:async';

import 'package:flutter/widgets.dart';

import '../components/artwork.dart';

/// Bounded, direction-aware lookahead image precacher shared by [MediaRow],
/// [PagedTitleGrid], and [HomeScreen] (`S38`).
///
/// Prefetches up to [lookaheadCount] (default `6`) upcoming items in the active
/// scroll direction with at most [maxConcurrent] (default `2`) concurrent
/// `precacheImage` futures. Reversing scroll direction or disposing drops
/// out-of-range queued items immediately so no orphaned image requests run.
class LookaheadPrecacher {
  LookaheadPrecacher({
    this.lookaheadCount = 6,
    this.maxConcurrent = 2,
  });

  final int lookaheadCount;
  final int maxConcurrent;

  final List<({int index, Uri url, double width, double? height})> _queue =
      <({int index, Uri url, double width, double? height})>[];
  final Set<String> _scheduledKeys = <String>{};

  int _inFlight = 0;
  int _generation = 0;
  bool _disposed = false;
  double _lastOffset = 0;
  bool _lastForward = true;
  int? _lastAnchor;

  /// Updates lookahead targets from a scroll viewport spanning `[firstVisible,
  /// lastVisible]` within a list of length [itemCount].
  void update(
    BuildContext context, {
    required double offset,
    required int firstVisible,
    required int lastVisible,
    required int itemCount,
    required Uri? Function(int index) urlForIndex,
    required double logicalWidth,
    double? logicalHeight,
    bool force = false,
  }) {
    if (_disposed || itemCount <= 0) return;
    final forward = offset == _lastOffset ? _lastForward : offset > _lastOffset;
    final directionChanged = forward != _lastForward;
    _lastOffset = offset;
    _lastForward = forward;

    final anchor = forward ? lastVisible : firstVisible;
    if (!force && !directionChanged && anchor == _lastAnchor) return;
    _lastAnchor = anchor;

    if (directionChanged) {
      _generation++;
      _queue.clear();
      _scheduledKeys.clear();
    }

    final targets = <int>[];
    for (var step = 1; step <= lookaheadCount; step++) {
      final index = forward ? lastVisible + step : firstVisible - step;
      if (index < 0 || index >= itemCount) continue;
      targets.add(index);
    }
    if (targets.isEmpty) {
      _queue.clear();
      return;
    }

    final targetSet = targets.toSet();
    // Drop queued items that fell out of the current lookahead window.
    _queue.removeWhere((entry) => !targetSet.contains(entry.index));

    for (final index in targets) {
      final url = urlForIndex(index);
      if (url == null) continue;
      final key = '${url.toString()}@${logicalWidth.round()}x${logicalHeight?.round() ?? 0}';
      if (_scheduledKeys.contains(key)) continue;
      _scheduledKeys.add(key);
      _queue.add((
        index: index,
        url: url,
        width: logicalWidth,
        height: logicalHeight,
      ));
    }

    // Keep scheduled set bounded so revisiting earlier items later can re-check.
    if (_scheduledKeys.length > 64) {
      _scheduledKeys.clear();
    }

    _pump(context, _generation);
  }

  /// Precaches immediate carousel neighbors (next and previous slide) without
  /// exceeding [maxConcurrent].
  void precacheNeighbors(
    BuildContext context, {
    required int currentIndex,
    required int itemCount,
    required Uri? Function(int index) urlForIndex,
    required double logicalWidth,
    double? logicalHeight,
  }) {
    if (_disposed || itemCount <= 1) return;
    final next = (currentIndex + 1) % itemCount;
    final prev = (currentIndex - 1 + itemCount) % itemCount;
    final indices = <int>{next, prev};
    for (final index in indices) {
      final url = urlForIndex(index);
      if (url == null) continue;
      final key = '${url.toString()}@${logicalWidth.round()}x${logicalHeight?.round() ?? 0}';
      if (!_scheduledKeys.add(key)) continue;
      _queue.add((
        index: index,
        url: url,
        width: logicalWidth,
        height: logicalHeight,
      ));
    }
    _pump(context, _generation);
  }

  void _pump(BuildContext context, int generation) {
    if (_disposed || !context.mounted) return;
    final resolve = ArtworkResolverScope.of(context);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    while (!_disposed &&
        context.mounted &&
        _inFlight < maxConcurrent &&
        _queue.isNotEmpty) {
      final next = _queue.removeAt(0);
      final provider = ArtworkView.sized(
        resolve(next.url.toString()),
        next.width,
        dpr,
        logicalHeight: next.height,
      );
      _inFlight++;
      unawaited(
        precacheImage(
          provider,
          context,
          onError: (_, _) {},
        ).whenComplete(() {
          _inFlight--;
          if (!_disposed && context.mounted && generation == _generation) {
            _pump(context, generation);
          }
        }),
      );
    }
  }

  /// Resets queued targets when the backing item list or query changes.
  void reset() {
    _generation++;
    _queue.clear();
    _scheduledKeys.clear();
    _lastAnchor = null;
    _lastOffset = 0;
    _lastForward = true;
  }

  void dispose() {
    _disposed = true;
    _generation++;
    _queue.clear();
    _scheduledKeys.clear();
  }
}
