import 'package:contracts/contracts.dart';
import 'package:flutter/widgets.dart';

import '../browse/title_query.dart';

/// Saved state of a visited [PagedTitleGrid] page so returning from a detail
/// screen restores loaded pages, scroll offset, and TV focus target on frame 1
/// with zero redundant network calls (`S47`).
class GridSnapshot {
  const GridSnapshot({
    required this.query,
    required this.items,
    required this.metadata,
    required this.nextPage,
    required this.scrollOffset,
    this.focusedId,
    this.focusedIndex,
  });

  final TitleQuery query;
  final List<MediaItem> items;
  final Map<String, TitleMetadata> metadata;
  final int? nextPage;
  final double scrollOffset;
  final String? focusedId;
  final int? focusedIndex;
}

/// Bounded LRU cache of visited grid snapshots (`maxEntries <= 5`) to keep
/// Back navigation instant without unbounded RAM growth on `<= 2.5 GiB` TVs
/// (`S47`).
final class GridSnapshotCache {
  GridSnapshotCache({this.maxEntries = defaultMaxEntries})
    : assert(maxEntries > 0);

  static const int defaultMaxEntries = 5;

  final int maxEntries;
  final Map<String, GridSnapshot> _entries = <String, GridSnapshot>{};

  int get length => _entries.length;
  Iterable<String> get keys => _entries.keys;

  GridSnapshot? get(String key) {
    final existing = _entries.remove(key);
    if (existing == null) return null;
    _entries[key] = existing;
    return existing;
  }

  void put(String key, GridSnapshot snapshot) {
    _entries.remove(key);
    _entries[key] = snapshot;
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  void remove(String key) => _entries.remove(key);

  void clear() => _entries.clear();
}

final class FocusMemory {
  final Map<String, String> _lastFocused = <String, String>{};
  final Map<String, String> _resting = <String, String>{};
  final Map<String, Map<String, FocusNode>> _nodes =
      <String, Map<String, FocusNode>>{};

  /// Bounded LRU (`<= 5` entries) of grid snapshots for instant Back restore.
  final GridSnapshotCache gridSnapshots = GridSnapshotCache();

  String? lastFocused(String surfaceId) => _lastFocused[surfaceId];

  void remember(String surfaceId, String itemId) {
    _lastFocused[surfaceId] = itemId;
  }

  /// Focus left [itemId] of [surfaceId].
  void leave(String surfaceId, String itemId) {
    _resting[surfaceId] = itemId;
  }

  void clear(String surfaceId) {
    _lastFocused.remove(surfaceId);
  }

  /// Cards register their node while mounted, so Up/Down can land on the item
  /// a row last had focused (DESIGN_SPEC §6.4 rule 2).
  void attach(String surfaceId, String itemId, FocusNode node) {
    (_nodes[surfaceId] ??= <String, FocusNode>{})[itemId] = node;
  }

  void detach(String surfaceId, String itemId, FocusNode node) {
    final surface = _nodes[surfaceId];
    if (surface?[itemId] == node) surface!.remove(itemId);
  }

  /// The mounted node of the item [surfaceId] last released focus from: when a
  /// vertical move has just landed somewhere in a row, this is the item the
  /// row remembered (the landing itself has not released anything yet).
  FocusNode? restingNode(String surfaceId) {
    final id = _resting[surfaceId];
    return id == null ? null : _nodes[surfaceId]?[id];
  }
}
