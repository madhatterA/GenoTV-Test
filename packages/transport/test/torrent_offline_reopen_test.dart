// Item 10: a fully cached magnet reopens with the seeder gone (no network).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';

import 'harness/native_fixture.dart';

void main() {
  test('cached magnet reopens offline with SHA match', () async {
    final fixture = await startNativeFixture(<String>[
      'tool/libtorrent_multifile_fixture.py',
    ], workingDirectory: Directory.current.path);
    final info = Completer<Map<String, dynamic>>();
    fixture.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((l) {
          if (l.startsWith('{') && !info.isCompleted)
            info.complete(jsonDecode(l) as Map<String, dynamic>);
        });
    fixture.stderr.drain<void>();
    final meta = await info.future.timeout(const Duration(seconds: 30));
    final spec = SourceSpec(
      kind: SourceKind.torrentMagnet,
      uri: Uri.parse(meta['magnet'] as String),
    );
    final cache = await Directory.systemTemp.createTemp('offline-reopen-');
    addTearDown(() async {
      if (await cache.exists()) await cache.delete(recursive: true);
    });

    Future<String> head(StreamHandle h) async {
      final c = HttpClient();
      try {
        final r = await c.getUrl(h.playbackUri);
        r.headers.set(
          HttpHeaders.rangeHeader,
          'bytes=0-${10 * 1024 * 1024 - 1}',
        );
        final res = await r.close().timeout(const Duration(seconds: 60));
        return sha256
            .convert(await res.fold<List<int>>(<int>[], (a, b) => a..addAll(b)))
            .toString();
      } finally {
        c.close(force: true);
      }
    }

    // Round 1: seeder up; download the whole movie.
    final first = StreamSourceImpl(logger: _Quiet(), cacheDir: cache);
    final h1 = await first.open(spec).timeout(const Duration(seconds: 60));
    expect(await head(h1), meta['movie_sha256_10m']);
    // Pull the whole file through the range server so every piece is on disk.
    final c = HttpClient();
    final req = await c.getUrl(h1.playbackUri);
    final res = await req.close().timeout(const Duration(seconds: 120));
    var got = 0;
    await for (final b in res) {
      got += b.length;
    }
    c.close(force: true);
    expect(got, greaterThan(100 * 1024 * 1024));
    await h1.dispose();
    await first.dispose();

    // Seeder gone; a brand-new engine (no in-memory state) reopens from cache.
    fixture.kill(ProcessSignal.sigkill);
    await fixture.exitCode;
    final second = StreamSourceImpl(logger: _Quiet(), cacheDir: cache);
    addTearDown(second.dispose);
    final clock = Stopwatch()..start();
    final h2 = await second.open(spec).timeout(const Duration(seconds: 20));
    printOnFailure('offline open ${clock.elapsedMilliseconds} ms');
    expect(await head(h2), meta['movie_sha256_10m']);
    await h2.dispose();
  }, timeout: const Timeout(Duration(minutes: 4)));
}

final class _Quiet implements AppLogger {
  @override
  void debug(String message, {Object? data}) {}
  @override
  void info(String message, {Object? data}) {}
  @override
  void warn(String message, {Object? error, StackTrace? stack}) {}
  @override
  void error(String message, {required Object error, StackTrace? stack}) {}
  @override
  AppLogger scoped(String name) => this;
}
