import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/cache_budget.dart';
import 'package:transport/src/cache/cache_governor.dart';
import 'package:transport/transport.dart';

void main() {
  test('a probe read at the end of the file never evicts the playhead window', () async {
    const mib = 1024 * 1024;
    const total = 10 * 1024 * mib;
    final dir = await Directory.systemTemp.createTemp('governor-probe-');
    addTearDown(() => dir.delete(recursive: true));
    final budget = CacheBudget(
      dir: dir,
      fs: FsNative(),
      logger: MemoryLogger(),
      state: null,
      openNames: () => {},
      openKeys: () => {},
    )..limit = 256 * mib;
    final log = MemoryLogger();
    final evicted = <ByteRange>[];
    final governor = CacheGovernor(
      budget: budget,
      totalBytes: () => total,
      available: () => RangeSet.empty().add(const ByteRange(0, 300 * mib - 1)),
      evictBatchBytes: mib,
      evict: (ranges) async => evicted.addAll(ranges),
      limitAhead: (head, ahead) async {},
      logger: log,
    );
    addTearDown(governor.dispose);
    const probe = Object();
    governor.readAt(probe, total - 3 * mib);
    governor.readAt(probe, total); // delivered >1 MiB: the head moves to EOF
    await governor.seekTo(total - 1);
    expect(evicted, isNotEmpty, reason: '${log.records.map((r) => r.message)} the stale tail of the head is still evictable');
    for (final r in evicted) {
      expect(r.start, greaterThanOrEqualTo(2 * mib), reason: '$r touches the playhead window');
    }
  });

  test('window mode never evicts the first and last 16 MiB of the file', () async {
    const mib = 1024 * 1024;
    const total = 10 * 1024 * mib;
    final dir = await Directory.systemTemp.createTemp('governor-pin-');
    addTearDown(() => dir.delete(recursive: true));
    final budget = CacheBudget(
      dir: dir,
      fs: FsNative(),
      logger: MemoryLogger(),
      state: null,
      openNames: () => {},
      openKeys: () => {},
    )..limit = 256 * mib;
    final evicted = <ByteRange>[];
    final governor = CacheGovernor(
      budget: budget,
      totalBytes: () => total,
      available: () => RangeSet.empty()
          .add(const ByteRange(0, 600 * mib - 1))
          .add(const ByteRange(total - 40 * mib, total - 1)),
      evictBatchBytes: mib,
      evict: (ranges) async => evicted.addAll(ranges),
      limitAhead: (head, ahead) async {},
      logger: MemoryLogger(),
    );
    addTearDown(governor.dispose);
    await governor.seekTo(5000 * mib);
    expect(evicted, isNotEmpty);
    for (final r in evicted) {
      expect(r.start, greaterThanOrEqualTo(16 * mib), reason: '$r touches the head');
      expect(r.endInclusive, lessThan(total - 16 * mib), reason: '$r touches the tail');
    }
  });

  test('a dying pre-seek reader never drags playHead back after seekTo', () async {
    const mib = 1024 * 1024;
    const total = 500 * mib;
    final dir = await Directory.systemTemp.createTemp('governor-preseek-');
    addTearDown(() => dir.delete(recursive: true));
    final budget = CacheBudget(
      dir: dir,
      fs: FsNative(),
      logger: MemoryLogger(),
      state: null,
      openNames: () => {},
      openKeys: () => {},
    )..limit = 64 * mib;
    final limits = <int>[];
    final governor = CacheGovernor(
      budget: budget,
      totalBytes: () => total,
      available: RangeSet.empty,
      evictBatchBytes: mib,
      evict: (_) async {},
      limitAhead: (head, ahead) async => limits.add(head),
      logger: MemoryLogger(),
    );
    addTearDown(governor.dispose);
    final oldReader = Object();
    governor.readAt(oldReader, 333 * mib);
    governor.readAt(oldReader, 341 * mib);
    expect(governor.playHead, 341 * mib);

    await governor.seekTo(28 * mib);
    limits.clear();
    // Late chunk delivered by the dying pre-seek reader must be ignored.
    governor.readAt(oldReader, 342 * mib);
    await Future<void>.delayed(Duration.zero);
    expect(governor.playHead, 28 * mib);
    expect(limits.where((h) => h >= 300 * mib), isEmpty);
  });
}
