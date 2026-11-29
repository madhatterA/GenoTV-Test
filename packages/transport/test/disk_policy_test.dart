import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/cache_budget.dart';
import 'package:transport/transport.dart';

class _FakeFreeFs extends FsNative {
  _FakeFreeFs(this.free);
  final int free;
  @override
  int freeBytes(String path) => free;
}

void main() {
  const mib = 1024 * 1024;
  const gib = 1024 * mib;

  Future<(Directory, CacheBudget)> setup(int free, int limit) async {
    final dir = await Directory.systemTemp.createTemp('disk-policy-');
    addTearDown(() => dir.delete(recursive: true));
    return (
      dir,
      CacheBudget(
        dir: dir,
        fs: _FakeFreeFs(free),
        logger: MemoryLogger(),
        state: null,
        openNames: () => {},
        openKeys: () => {},
      )..limit = limit,
    );
  }

  Future<void> partial(Directory dir, String name, int bytes) =>
      File('${dir.path}/$name.partial').writeAsBytes(List.filled(bytes, 1));

  test('the disk-speed files are never media: not counted, not cleared', () async {
    final (dir, budget) = await setup(100 * gib, 5 * gib);
    await File('${dir.path}/.disk_speed').writeAsString('250.0');
    await File('${dir.path}/.disk_speed_probe').writeAsBytes(List.filled(mib, 1));
    expect(await budget.usedBytes(), 0);
    expect(await budget.clear(), 0);
    expect(File('${dir.path}/.disk_speed').existsSync(), isTrue);
    expect(File('${dir.path}/.disk_speed_probe').existsSync(), isTrue);
  });

  test('cache used counts every closed entry', () async {
    final (dir, budget) = await setup(100 * gib, 5 * gib);
    await partial(dir, 'a', 3 * mib);
    await partial(dir, 'b', 2 * mib);
    expect(await budget.usedBytes(), greaterThanOrEqualTo(5 * mib));
  });

  test('lowering the cap trims the cache to it', () async {
    final (dir, budget) = await setup(100 * gib, 100 * mib);
    await partial(dir, 'a', 3 * mib);
    await partial(dir, 'b', 3 * mib);
    budget.limit = 3 * mib;
    await budget.makeRoom(force: true);
    expect(await budget.usedBytes(), lessThanOrEqualTo(3 * mib));
  });
}
