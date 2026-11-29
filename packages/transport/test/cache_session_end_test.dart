import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/cache_budget.dart';
import 'package:transport/src/cache/cache_governor.dart';
import 'package:transport/transport.dart';

void main() {
  const mib = 1024 * 1024;

  Future<(Directory, CacheBudget)> setup(int limit) async {
    final dir = await Directory.systemTemp.createTemp('session-end-');
    addTearDown(() => dir.delete(recursive: true));
    return (
      dir,
      CacheBudget(
        dir: dir,
        fs: FsNative(),
        logger: MemoryLogger(),
        state: null,
        openNames: () => {},
        openKeys: () => {},
      )..limit = limit,
    );
  }

  CacheGovernor governor(CacheBudget b, int total, MemoryLogger log) =>
      CacheGovernor(
        budget: b,
        totalBytes: () => total,
        available: () => RangeSet.empty(),
        evictBatchBytes: mib,
        evict: (_) async {},
        limitAhead: (_, _) async {},
        logger: log,
      );

  test('an open item larger than the cap warns once and evicts nothing', () async {
    final (dir, budget) = await setup(64 * mib);
    final log = MemoryLogger();
    final g = governor(budget, 1024 * mib, log);
    addTearDown(g.dispose);
    await g.seekTo(0);
    await g.seekTo(mib);
    final warns = log.records.where((r) => r.level == LogLevel.warn);
    expect(warns, hasLength(1));
    expect(dir.listSync(), isEmpty);
  });

  test('closing a session trims closed streams back under the cap', () async {
    final (dir, budget) = await setup(2 * mib);
    for (final name in ['a', 'b']) {
      await File('${dir.path}/$name.partial').writeAsBytes(List.filled(2 * mib, 1));
    }
    await governor(budget, 10 * mib, MemoryLogger()).dispose();
    final left = dir.listSync().whereType<File>().fold<int>(0, (s, f) => s + f.lengthSync());
    expect(left, lessThanOrEqualTo(2 * mib));
  });
}
