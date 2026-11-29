import 'dart:io';
import 'dart:typed_data';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/http/aria2_backend.dart';
import 'package:transport/src/http/ffi/aria2_ffi_backend.dart';
import 'package:transport/src/http/ffi/aria2_ffi_session.dart';
import 'package:transport/src/http/http_sparse_source.dart';

class _ForgetRecorder implements Aria2Backend {
  final forgotten = <ByteRange>[];
  @override
  Future<void> forget(String jobId, ByteRange range) async => forgotten.add(range);

  @override
  Future<void> changeWindow(
    String jobId,
    ByteRange range, {
    bool updateAhead = false,
    bool copyAll = false,
  }) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('a RAM store that lost listed bytes ends the busy read: partial bytes, forget, warn', () async {
    // Windows freeze 2026-11-11: the short read was retried in a loop that never reached the event loop.
    const kib = 1024;
    final session = Aria2FfiSession(openAria2Library());
    addTearDown(session.dispose);
    final store = session.ramStore(900);
    addTearDown(store.release);
    store.register('${Directory.systemTemp.path}/ram-short.partial', ringBytes: 8 * 1024 * 1024);
    store.write(0, Uint8List.fromList(List.filled(300 * kib, 7)));
    final backend = _ForgetRecorder();
    final logger = MemoryLogger();
    final dir = await Directory.systemTemp.createTemp('http-ram-short-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final source = HttpSparseSource(
      file: File('${dir.path}/x.partial'),
      totalBytes: 1024 * kib,
      available: RangeSet.empty().add(const ByteRange(0, 1024 * kib - 1)),
      backend: backend,
      jobId: 'job',
      logger: logger,
      ram: store,
    );
    addTearDown(source.dispose);
    final got = <int>[];
    final done = source.read(const ByteRange(0, 1024 * kib - 1)).listen((c) => got.addAll(c)).asFuture<void>();
    done.catchError((Object _) {});
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(got.length, 300 * kib);
    expect(backend.forgotten, [const ByteRange(300 * kib, 512 * kib - 1)]);
    expect(logger.records.where((r) => r.level == LogLevel.warn && r.message.contains('RAM store is missing')), hasLength(1));
    await source.dispose();
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('releasing a RAM store twice does not throw', () {
    final session = Aria2FfiSession(openAria2Library());
    addTearDown(session.dispose);
    final store = session.ramStore(901);
    store.release();
    expect(store.release, returnsNormally);
  });
}
