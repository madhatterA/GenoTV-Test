import 'dart:async';
import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/cache_budget.dart';
import 'package:transport/transport.dart';

void main() {
  test('removed window during enforcement leaves a waiting HTTP read intact', () async {
    final cache = await Directory.systemTemp.createTemp('cache-budget-race-');
    addTearDown(() => cache.delete(recursive: true));
    final window = await Directory('${cache.path}/aria2-window-race').create();
    await File('${window.path}/window.bin').writeAsBytes([9]);
    final file = await File('${cache.path}/live.partial')
        .writeAsBytes([1, 2, 3, 4]);
    await File('${cache.path}/closed.partial').writeAsBytes([5]);
    final listing = Completer<void>();
    final removed = Completer<void>();
    final scan = _ScanDirectory(cache, window, listing, removed);
    final fs = FsNative();
    final logger = MemoryLogger();
    final budget = CacheBudget(
      dir: scan,
      fs: fs,
      logger: logger,
      state: null,
      openNames: () => {'live.partial'},
      openKeys: () => {},
    )..limit = 32 * 1024 * 1024;
    final backend = _WaitingBackend();
    final source = HttpSparseSource(
      file: file,
      totalBytes: 4,
      backend: backend,
      jobId: 'live',
    );
    source.enableCacheLimit(budget: budget, fs: fs, logger: logger);
    addTearDown(source.dispose);
    final read = source
        .read(const ByteRange(0, 3))
        .expand((chunk) => chunk)
        .toList();
    final readResult = expectLater(read, completion([1, 2, 3, 4]));
    await backend.waiting.future;
    final enforcement = source.seekHint(0);
    await listing.future;
    await window.delete(recursive: true);
    removed.complete();
    await enforcement;
    expect(scan.completed, isTrue);
    expect(source.failure, isNull);
    expect(await window.exists(), isFalse);
    source.updateAvailability(RangeSet.empty().add(const ByteRange(0, 3)));
    await readResult;

    // Missing entries alone are harmless; other filesystem errors still escape.
    await window.create();
    final denied = FileSystemException(
      'permission denied',
      window.path,
      const OSError('denied', 13),
    );
    scan.error = denied;
    await expectLater(budget.closedEntries(), throwsA(same(denied)));
  });

  test('maintenance error is logged and never fails the source or its read', () async {
    final cache = await Directory.systemTemp.createTemp('cache-maint-fail-');
    addTearDown(() => cache.delete(recursive: true));
    final window = await Directory('${cache.path}/aria2-window-x').create();
    final file = await File('${cache.path}/live.partial')
        .writeAsBytes([1, 2, 3, 4]);
    final scan = _ScanDirectory(
      cache,
      window,
      Completer<void>(),
      Completer<void>(),
    )..error = FileSystemException(
        'permission denied',
        window.path,
        const OSError('denied', 13),
      );
    final fs = FsNative();
    final logger = MemoryLogger();
    final budget = CacheBudget(
      dir: scan,
      fs: fs,
      logger: logger,
      state: null,
      openNames: () => {'live.partial'},
      openKeys: () => {},
    )..limit = 32 * 1024 * 1024;
    final source = HttpSparseSource(
      file: file,
      totalBytes: 4,
      backend: _WaitingBackend(),
      jobId: 'live',
    );
    source.enableCacheLimit(budget: budget, fs: fs, logger: logger);
    addTearDown(source.dispose);
    await source.seekHint(0);
    expect(source.failure, isNull);
    expect(
      logger.records.any((r) => r.message.contains('Cache limit enforcement failed')),
      isTrue,
    );
    source.updateAvailability(RangeSet.empty().add(const ByteRange(0, 3)));
    expect(
      await source.read(const ByteRange(0, 3)).expand((c) => c).toList(),
      [1, 2, 3, 4],
    );
  });
}

class _ScanDirectory implements Directory {
  _ScanDirectory(this.delegate, this.window, this.listing, this.removed);
  final Directory delegate;
  final Directory window;
  final Completer<void> listing;
  final Completer<void> removed;
  bool completed = false;
  FileSystemException? error;

  @override
  String get path => delegate.path;
  @override
  Future<bool> exists() => delegate.exists();
  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) async* {
    await for (final entry in delegate.list(
      recursive: recursive,
      followLinks: followLinks,
    )) {
      yield entry.path == window.path ? _WindowDirectory(window, this) : entry;
    }
    completed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _WindowDirectory implements Directory {
  _WindowDirectory(this.delegate, this.scan);
  final Directory delegate;
  final _ScanDirectory scan;
  @override
  String get path => delegate.path;
  @override
  Uri get uri => delegate.uri;
  @override
  Future<FileStat> stat() => delegate.stat();
  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) async* {
    if (scan.error != null) throw scan.error!;
    scan.listing.complete();
    await scan.removed.future;
    yield* delegate.list(recursive: recursive, followLinks: followLinks);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _WaitingBackend implements Aria2Backend {
  final waiting = Completer<void>();
  @override
  int reservedBytes(String jobId) => 16 * 1024 * 1024;
  @override
  Future<void> changeWindow(
    String jobId,
    ByteRange range, {
    bool updateAhead = false,
    bool copyAll = false,
  }) async {
    if (!waiting.isCompleted) waiting.complete();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
