import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/cache_budget.dart';
import 'package:transport/src/cache/disk_speed.dart';
import 'package:transport/src/cache/storage_policy.dart';
import 'package:transport/transport.dart';

const _mib = 1024 * 1024;
const _gib = 1024 * _mib;

class _FakeFs extends FsNative {
  _FakeFs(this.free);
  int free;
  @override
  int freeBytes(String path) => free;
}

class _Clock {
  Duration now = Duration.zero;
  Duration call() => now;
}

void main() {
  group('storageBudget', () {
    int budget(double free, {int? cap}) => storageBudget(
      free: (free * _gib).round(),
      ownUsed: 0,
      userCapBytes: cap,
    );
    test('half of the free space above the 1.5 GiB reserve, capped', () {
      expect(budget(1.5), 0);
      expect(budget(1.15), 0);
      expect(budget(2), (0.25 * _gib).round());
      expect(budget(3), (0.75 * _gib).round());
      expect(budget(5), (1.75 * _gib).round());
      expect(budget(10), (4.25 * _gib).round());
      expect(budget(45), 20 * _gib);
      expect(budget(45, cap: 5 * _gib), 5 * _gib);
      expect(budget(45, cap: 0), 0);
    });
    test('our own cache counts as free', () {
      expect(
        storageBudget(free: 1 * _gib, ownUsed: 2 * _gib, userCapBytes: null),
        (0.75 * _gib).round(),
      );
    });
  });

  group('chooseMode', () {
    test('full file needs 1.1x the size, stays at 1x', () {
      expect(chooseMode(disk: 11 * _gib, size: 10 * _gib), StorageMode.fullFile);
      expect(chooseMode(disk: 10 * _gib, size: 10 * _gib), StorageMode.window);
      expect(
        chooseMode(disk: 10 * _gib, size: 10 * _gib, current: StorageMode.fullFile),
        StorageMode.fullFile,
      );
    });
    test('unknown size never gets a full file', () {
      expect(chooseMode(disk: 20 * _gib), StorageMode.window);
    });
    test('window needs 512 MiB, stays at 256 MiB', () {
      expect(chooseMode(disk: 512 * _mib), StorageMode.window);
      expect(chooseMode(disk: 511 * _mib), StorageMode.streaming);
      expect(chooseMode(disk: 300 * _mib), StorageMode.streaming);
      expect(
        chooseMode(disk: 300 * _mib, current: StorageMode.window),
        StorageMode.window,
      );
      expect(
        chooseMode(disk: 255 * _mib, current: StorageMode.window),
        StorageMode.streaming,
      );
    });
    test('a 4K stream (80 Mbit/s) at 3 GiB free is streaming', () {
      final disk = storageBudget(free: 3 * _gib, ownUsed: 0, userCapBytes: null);
      expect(chooseMode(disk: disk, bytesPerSecond: 10000000), StorageMode.streaming);
      expect(chooseMode(disk: disk), StorageMode.window);
    });
    test('a slow disk (under 3x the stream rate) gates to streaming', () {
      expect(
        chooseMode(disk: 10 * _gib, diskBytesPerSecond: 9 * _mib),
        StorageMode.window,
      );
      expect(
        chooseMode(disk: 10 * _gib, diskBytesPerSecond: 5 * _mib),
        StorageMode.streaming,
      );
      expect(chooseMode(disk: 10 * _gib), StorageMode.window);
    });
    test('Minimal is always streaming', () {
      expect(chooseMode(disk: 20 * _gib, size: _gib, minimal: true), StorageMode.streaming);
    });
  });

  group('LimitHysteresis', () {
    late _Clock clock;
    late LimitHysteresis h;
    setUp(() {
      clock = _Clock();
      h = LimitHysteresis(elapsed: clock.call, initial: 4 * _gib);
    });
    test('lower is applied at once, never below the floor', () {
      expect(h.update(2 * _gib), 2 * _gib);
      expect(h.update(0), streamingFloorBytes);
    });
    test('raise only after 60 s, at the lowest value seen meanwhile', () {
      h.update(2 * _gib);
      clock.now = const Duration(seconds: 1);
      expect(h.update(3 * _gib), 2 * _gib);
      clock.now = const Duration(seconds: 30);
      expect(h.update(4 * _gib), 2 * _gib);
      clock.now = const Duration(seconds: 62);
      expect(h.update(4 * _gib), 3 * _gib);
    });
    test('oscillating input does not flap', () {
      final seen = <int>{};
      for (var s = 0; s < 600; s += 5) {
        clock.now = Duration(seconds: s);
        seen.add(h.update(s.isEven || (s ~/ 5).isEven ? 3 * _gib : 5 * _gib));
      }
      expect(seen, {3 * _gib});
    });
    test('at most one raise per 5 minutes', () {
      h.update(1 * _gib);
      clock.now = const Duration(seconds: 1);
      h.update(2 * _gib);
      clock.now = const Duration(seconds: 62);
      expect(h.update(2 * _gib), 2 * _gib);
      clock.now = const Duration(seconds: 70);
      h.update(3 * _gib);
      clock.now = const Duration(seconds: 140);
      expect(h.update(3 * _gib), 2 * _gib, reason: 'second raise is too soon');
      clock.now = const Duration(seconds: 400);
      expect(h.update(3 * _gib), 3 * _gib);
    });
    test('no raise within 10 minutes after a disk-full event', () {
      clock.now = const Duration(seconds: 100);
      expect(h.diskFull(), streamingFloorBytes);
      clock.now = const Duration(seconds: 400);
      h.update(4 * _gib);
      clock.now = const Duration(seconds: 500);
      expect(h.update(4 * _gib), streamingFloorBytes);
      clock.now = const Duration(seconds: 701);
      h.update(4 * _gib);
      clock.now = const Duration(seconds: 765);
      expect(h.update(4 * _gib), 4 * _gib);
    });
  });

  group('StorageMonitor', () {
    late Directory dir;
    late CacheBudget budget;
    late _FakeFs fs;
    late _Clock clock;
    late MemoryLogger logger;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('storage-monitor-');
      addTearDown(() => dir.delete(recursive: true));
      fs = _FakeFs(10 * _gib);
      clock = _Clock();
      logger = MemoryLogger();
      budget = CacheBudget(
        dir: dir,
        fs: fs,
        logger: logger,
        state: null,
        openNames: () => {},
        openKeys: () => {},
      );
    });
    StorageMonitor monitor() => StorageMonitor(
      budget: budget,
      freeBytes: () => fs.free,
      userCapBytes: () => null,
      logger: logger,
      elapsed: clock.call,
    );

    test('free space falling from 10 GB to 1 GB never goes below the floor', () async {
      final m = monitor();
      addTearDown(m.dispose);
      m.attach(storageBudget(free: fs.free, ownUsed: 0, userCapBytes: null));
      final timeline = <int>[budget.limit];
      for (final free in [10, 8, 6, 4, 3, 2, 1.5, 1.2, 1]) {
        fs.free = (free * _gib).round();
        clock.now += const Duration(seconds: 5);
        await m.tick();
        timeline.add(budget.limit);
      }
      expect(timeline.first, (4.25 * _gib).round());
      expect(timeline.last, streamingFloorBytes);
      expect(timeline.reduce((a, b) => a < b ? a : b), streamingFloorBytes);
      for (var i = 1; i < timeline.length; i++) {
        expect(timeline[i], lessThanOrEqualTo(timeline[i - 1]));
      }
      expect(
        logger.records.where((r) => r.message.startsWith('Storage: limit ')),
        isNotEmpty,
      );
    });

    test('a raise waits for the hold time', () async {
      fs.free = 3 * _gib;
      final m = monitor();
      addTearDown(m.dispose);
      m.attach(storageBudget(free: fs.free, ownUsed: 0, userCapBytes: null));
      fs.free = 10 * _gib;
      await m.tick();
      expect(budget.limit, (0.75 * _gib).round());
      clock.now = const Duration(seconds: 61);
      await m.tick();
      expect(budget.limit, (4.25 * _gib).round());
    });

    test('disk full: floor, closed entries removed, raises locked', () async {
      await File('${dir.path}/old.partial').writeAsBytes(List.filled(300 * _mib, 1));
      final m = monitor();
      addTearDown(m.dispose);
      m.attach(4 * _gib);
      await m.diskFull('test');
      expect(budget.limit, streamingFloorBytes);
      expect(File('${dir.path}/old.partial').existsSync(), isFalse);
      expect(
        logger.records.any((r) => r.message.contains('Storage: disk full')),
        isTrue,
      );
      clock.now = const Duration(minutes: 9);
      await m.tick();
      clock.now = const Duration(minutes: 9, seconds: 30);
      await m.tick();
      expect(budget.limit, streamingFloorBytes);
    });

    test('the timer runs only while a stream is open', () {
      final m = monitor();
      addTearDown(m.dispose);
      expect(m.running, isFalse);
      m.attach(_gib);
      expect(m.running, isTrue);
      m.detach();
      expect(m.running, isFalse);
    });
  });

  group('error codes', () {
    test('disk-full values', () {
      for (final code in [28, 122, 69, 112, 39]) {
        expect(isDiskFullErrno(code), isTrue, reason: '$code');
      }
      for (final code in [0, 2, 13, 5, 24]) {
        expect(isDiskFullErrno(code), isFalse, reason: '$code');
      }
    });
  });

  group('DiskSpeedProbe', () {
    test('measures once, stores MB/s, leaves no probe file', () async {
      final dir = await Directory.systemTemp.createTemp('disk-speed-');
      addTearDown(() => dir.delete(recursive: true));
      final probe = DiskSpeedProbe(dir, MemoryLogger());
      expect(await probe.stored(), isNull);
      expect(await probe.ensure(free: 512 * _mib), isNull, reason: 'under 1 GiB free');
      final speed = await probe.ensure(free: 2 * _gib);
      expect(speed, greaterThan(0));
      expect(File('${dir.path}/.disk_speed_probe').existsSync(), isFalse);
      expect(double.tryParse(File('${dir.path}/.disk_speed').readAsStringSync()), isNotNull);
      expect(await probe.stored(), isNotNull);
      File('${dir.path}/.disk_speed').deleteSync();
      expect(await probe.stored(), isNull, reason: 'wiped -> measured again');
    });
  });
}
