// Proof harness for the one-connection origin lane (not part of the suite: no _test suffix). A local range
// origin (keep-alive on) serves a 900 MiB file and counts TCP connections accepted, requests in flight and
// aborted responses. Through StreamSourceImpl and the loopback range server the harness opens the file,
// reads 1 MiB at 0, the last 64 KiB, 4 MiB at 5785, seeks to 600 MiB (8 MiB), seeks back to 10 MiB (8 MiB).
// Run (one mode per run, from packages/transport):
//   MODE=disk flutter test --no-pub test/harness/one_connection_proof.dart > ../../evidence/fixes/aria2-ram/p03/one_connection.log
//   MODE=ram  flutter test --no-pub test/harness/one_connection_proof.dart > ../../evidence/fixes/aria2-ram/p03/one_connection_ram.log
//   disk: the system temp volume. ram: an APFS sparse image trimmed to ~1.2 GiB free (below the 1.5 GiB
//   reserve, so the stream lives in memory; macOS proof host only, test code).
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:core/core.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';

const _mib = 1024 * 1024;
const _size = 900 * _mib;

final Uint8List _base = () {
  final random = Random(7);
  final one = Uint8List.fromList(
    List<int>.generate(_mib, (_) => random.nextInt(256)),
  );
  return Uint8List(2 * _mib)
    ..setRange(0, _mib, one)
    ..setRange(_mib, 2 * _mib, one);
}();

/// Random-looking bytes of the 900 MiB file, different in every MiB.
Uint8List _bytes(int start, int count) {
  final out = Uint8List(count);
  var done = 0;
  while (done < count) {
    final at = start + done;
    final inBlock = at & (_mib - 1);
    final n = min(count - done, _mib - inBlock);
    final k = ((at >> 20) * 7919) % _mib;
    out.setRange(done, done + n, _base, k + inBlock);
    done += n;
  }
  return out;
}

String _sha(List<int> data) => sha256.convert(data).toString();

void _say(String line) => stdout.writeln(line);

class _Volume {
  _Volume(this.image, this.mount);
  final File image;
  final Directory mount;
  int junks = 0;
}

/// An APFS sparse image of [mb] MiB mounted in a temp dir, detached and deleted at the end of the test.
Future<_Volume> _volume(int mb) async {
  final base = await Directory.systemTemp.createTemp('http-ram-vol-');
  final mount = Directory('${base.path}/mnt')..createSync();
  final image = File('${base.path}/vol.sparseimage');
  addTearDown(() async {
    final detach = await Process.run('hdiutil', [
      'detach',
      '-force',
      mount.path,
    ]);
    if (detach.exitCode != 0) _say('detach failed: ${detach.stderr}');
    await base.delete(recursive: true);
  });
  final made = await Process.run('hdiutil', [
    'create',
    '-size',
    '${mb}m',
    '-type',
    'SPARSE',
    '-fs',
    'APFS',
    '-volname',
    'p02',
    image.path,
  ]);
  expect(made.exitCode, 0, reason: '${made.stderr}');
  final attached = await Process.run('hdiutil', [
    'attach',
    '-nobrowse',
    '-mountpoint',
    mount.path,
    image.path,
  ]);
  expect(attached.exitCode, 0, reason: '${attached.stderr}');
  return _Volume(image, mount);
}

/// Writes zeros into [file] until the volume has [freeTarget] bytes left (0: until it is full).
Future<void> _fill(FsNative fs, _Volume v, int freeTarget) async {
  final free = fs.freeBytes(v.mount.path);
  if (free <= freeTarget) return;
  final blocks = freeTarget == 0 ? null : (free - freeTarget) ~/ _mib;
  final result = await Process.run('dd', [
    'if=/dev/zero',
    'of=${v.mount.path}/junk-${v.junks++}.bin',
    'bs=1m',
    if (blocks != null) 'count=$blocks',
  ]);
  if (freeTarget != 0) expect(result.exitCode, 0, reason: '${result.stderr}');
}

/// Counts accepted TCP connections.
class _CountingSocket extends Stream<Socket> implements ServerSocket {
  _CountingSocket(this.inner, this.onAccept);
  final ServerSocket inner;
  final void Function() onAccept;

  @override
  StreamSubscription<Socket> listen(
    void Function(Socket)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => inner.listen(
    (s) {
      onAccept();
      onData?.call(s);
    },
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  int get port => inner.port;
  @override
  InternetAddress get address => inner.address;
  @override
  Future<ServerSocket> close() => inner.close();
}

class _Stats {
  int connections = 0;
  int active = 0;
  int peak = 0;
  int aborted = 0;
  int completed = 0;
  final List<(int, int)> ranges = [];
}

Future<(HttpServer, _Stats)> _origin() async {
  final stats = _Stats();
  final socket = _CountingSocket(
    await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    () => stats.connections++,
  );
  final server = HttpServer.listenOn(socket);
  addTearDown(() => server.close(force: true));
  server.listen((req) async {
    final m = RegExp(r'bytes=(\d+)-(\d*)')
        .firstMatch(req.headers.value('range') ?? '');
    final start = m == null ? 0 : int.parse(m[1]!);
    final end = m == null || m[2]!.isEmpty ? _size - 1 : int.parse(m[2]!);
    stats.ranges.add((start, end));
    final res = req.response..headers.set('accept-ranges', 'bytes');
    if (m != null) {
      res.statusCode = HttpStatus.partialContent;
      res.headers.set('content-range', 'bytes $start-$end/$_size');
    }
    res.contentLength = end - start + 1;
    stats.active++;
    stats.peak = max(stats.peak, stats.active);
    try {
      for (var at = start; at <= end; at += 256 * 1024) {
        res.add(_bytes(at, min(256 * 1024, end - at + 1)));
        await res.flush();
      }
      await res.close();
      stats.completed++;
    } on Object {
      stats.aborted++;
    } finally {
      stats.active--;
    }
  });
  return (server, stats);
}

final _client = HttpClient();

Future<bool> _readMatch(Uri uri, int from, int count, String label) async {
  final req = await _client.getUrl(uri);
  req.headers.set('range', 'bytes=$from-${from + count - 1}');
  final res = await req.close();
  final out = BytesBuilder(copy: false);
  await for (final chunk in res) {
    out.add(chunk);
  }
  final got = out.takeBytes();
  final want = _bytes(from, count);
  final match = got.length == count && _sha(got) == _sha(want);
  _say(
    '$label: at=$from bytes=${got.length} sha256=${_sha(got).substring(0, 16)} '
    'want=${_sha(want).substring(0, 16)} match=$match',
  );
  return match;
}

void main() {
  final mode = Platform.environment['MODE'] ?? 'disk';
  final fs = FsNative();
  tearDownAll(() => _client.close(force: true));

  test('one connection, one request in flight, bounded pieces ($mode)', () async {
    final Directory cache;
    if (mode == 'ram') {
      final volume = await _volume(1300);
      await _fill(fs, volume, (1.2 * 1024 * _mib).round());
      cache = Directory('${volume.mount.path}/cache')..createSync();
    } else {
      cache = await Directory.systemTemp.createTemp('one-conn-');
      addTearDown(() => cache.delete(recursive: true));
    }
    final (origin, stats) = await _origin();
    final logger = MemoryLogger();
    final source = StreamSourceImpl(
      logger: logger,
      cacheDir: cache,
      measureDiskSpeed: false,
    );
    addTearDown(source.dispose);
    final spec = SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('http://127.0.0.1:${origin.port}/m.mkv'),
    );
    final handle = await source.open(spec);
    final plan = logger.records
        .map((r) => r.message)
        .firstWhere((m) => m.contains('Storage: mode='));
    _say('mode=$mode plan: $plan');
    if (mode == 'ram') expect(plan, contains('storage=ram'));
    var ok = true;
    for (final (at, count, label) in [
      (0, _mib, 'head 1 MiB'),
      (_size - 64 * 1024, 64 * 1024, 'last 64 KiB'),
      (5785, 4 * _mib, '4 MiB at 5785'),
      (600 * _mib, 8 * _mib, '8 MiB at 600 MiB'),
      (10 * _mib, 8 * _mib, '8 MiB at 10 MiB (seek back)'),
    ]) {
      await handle.seekHint(at);
      ok = await _readMatch(handle.playbackUri, at, count, label) && ok;
    }
    final widest = stats.ranges.map((r) => r.$2 - r.$1 + 1).reduce(max);
    final unbounded = stats.ranges
        .where((r) => r.$2 - r.$1 + 1 > 16 * _mib)
        .length;
    final headRequests = stats.ranges.where((r) => r.$1 == 0).toList();
    _say(
      'first request: bytes=${stats.ranges.first.$1}-${stats.ranges.first.$2} '
      '(the probe; its bytes are the head)',
    );
    _say('requests with start 0: ${headRequests.length} $headRequests');
    _say(
      'lane lines: ${logger.records.where((r) => r.message.contains('origin lane')).map((r) => r.message).toSet().toList()}',
    );
    _say('TCP connections accepted = ${stats.connections}');
    _say(
      'requests total = ${stats.ranges.length}  completed = ${stats.completed}',
    );
    _say('requests in flight, peak = ${stats.peak}');
    _say(
      'widest range = $widest bytes (${(widest / _mib).toStringAsFixed(2)} MiB); over 16 MiB: $unbounded',
    );
    _say('responses aborted mid-body = ${stats.aborted}');
    _say('all sha256 match = $ok');
    expect(ok, isTrue);
    expect(stats.connections, 1);
    expect(stats.peak, 1);
    expect(unbounded, 0);
    expect(stats.aborted, 0);
    expect(stats.ranges.first, (0, _mib - 1));
    expect(headRequests, hasLength(1));
    await handle.dispose();
  }, timeout: const Timeout(Duration(minutes: 8)));
}
