import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/cache_budget.dart';
import 'package:transport/transport.dart';

void main() {
  test('seek window folders are not evicted while a stream is open', () async {
    final cache = await Directory.systemTemp.createTemp('cache-window-guard-');
    addTearDown(() => cache.delete(recursive: true));
    final window = await Directory('${cache.path}/aria2-window-new').create();
    await File('${window.path}/window.bin').writeAsBytes([1, 2, 3]);
    await File('${cache.path}/old.partial').writeAsBytes([4]);
    var openKeys = <String>{'some-open-stream'};
    final budget = CacheBudget(
      dir: cache,
      fs: FsNative(),
      logger: MemoryLogger(),
      state: null,
      openNames: () => const <String>{},
      openKeys: () => openKeys,
    );
    String names(List<CacheEntry> entries) =>
        (entries.map((e) => e.entity.uri.pathSegments.lastWhere((s) => s.isNotEmpty)).toList()..sort()).join(',');

    expect(names(await budget.closedEntries()), 'old.partial');
    openKeys = <String>{};
    expect(names(await budget.closedEntries()), 'aria2-window-new,old.partial');
  });
}
