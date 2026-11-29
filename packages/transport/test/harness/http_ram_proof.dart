// Proof harness for HTTP streams held in memory (not part of the suite: no _test suffix). The cache
// directory is on a small APFS sparse image (macOS proof host only; test code), the origin is a local
// range server. Everything printed goes to stdout.
// Run (one scenario per run):
//   SCEN=ram  flutter test --no-pub test/harness/http_ram_proof.dart > ../../evidence/fixes/aria2-ram/p02/ram_run.log
//   SCEN=full flutter test --no-pub test/harness/http_ram_proof.dart > ../../evidence/fixes/aria2-ram/p02/disk_full_run.log
//   ram:  ~1.2 GiB free (below the 1.5 GiB reserve: budget 0). A 900 MiB file; 20 MiB read at 0, at 800 MiB
//         and at 0 through the loopback range server; sha256 of every read.
//   full: ~2.9 GiB free (window mode, on disk). The volume is then filled until aria2 reports disk full.
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/fs_native.dart';
import 'package:transport/src/http/ffi/aria2_ffi_backend.dart';
import 'package:transport/transport.dart';

const _mib = 1024 * 1024;
const _size = 900 * _mib;
const _slice = 20 * _mib;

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

Future<String> _sh(String exe, List<String> args) async {
  final result = await Process.run(exe, args);
  return '${result.stdout}${result.stderr}'.trim();
}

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
    final detach = await Process.run('hdiutil', ['detach', '-force', mount.path]);
    if (detach.exitCode != 0) _say('detach failed: ${detach.stderr}');
    await base.delete(recursive: true);
  });
  final made = await Process.run('hdiutil', [
    'create', '-size', '${mb}m', '-type', 'SPARSE', '-fs', 'APFS',
    '-volname', 'p02', image.path,
  ]);
  expect(made.exitCode, 0, reason: '${made.stderr}');
  final attached = await Process.run('hdiutil', [
    'attach', '-nobrowse', '-mountpoint', mount.path, image.path,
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

Future<HttpServer> _origin({Duration? pause}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((req) async {
    final m = RegExp(
      r'bytes=(\d+)-(\d*)',
    ).firstMatch(req.headers.value('range') ?? '');
    final start = m == null ? 0 : int.parse(m[1]!);
    final end = m == null || m[2]!.isEmpty ? _size - 1 : int.parse(m[2]!);
    final res = req.response..headers.set('accept-ranges', 'bytes');
    if (m != null) {
      res.statusCode = HttpStatus.partialContent;
      res.headers.set('content-range', 'bytes $start-$end/$_size');
    }
    res.contentLength = end - start + 1;
    try {
      if (req.method != 'HEAD') {
        for (var at = start; at <= end; at += _mib) {
          res.add(_bytes(at, min(_mib, end - at + 1)));
          if (pause != null) {
            await res.flush();
            await Future<void>.delayed(pause);
          }
        }
      }
      await res.close();
    } on Object {
      // The reader went away (a seek or a close).
    }
  });
  return server;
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
  _say('$label: at=$from bytes=${got.length} sha256=${_sha(got).substring(0, 16)} '
      'want=${_sha(want).substring(0, 16)} match=$match');
  return match;
}

void main() {
  final scen = Platform.environment['SCEN'] ?? 'ram';
  final fs = FsNative();
  tearDownAll(() => _client.close(force: true));

  test('ram: a 900 MiB HTTP stream with no disk budget lives in memory', () async {
    if (scen != 'ram') return;
    final volume = await _volume(1300);
    // Trim to ~1.2 GiB free (below the 1.5 GiB reserve).
    await _fill(fs, volume, (1.2 * 1024 * _mib).round());
    final cache = Directory('${volume.mount.path}/cache')..createSync();
    final origin = await _origin();
    final logger = MemoryLogger();
    final source = StreamSourceImpl(logger: logger, cacheDir: cache, measureDiskSpeed: false);
    addTearDown(source.dispose);
    final dfBefore = await _sh('df', ['-k', volume.mount.path]);
    final freeBefore = fs.freeBytes(volume.mount.path);
    _say('free before: $freeBefore bytes (${(freeBefore / _mib).round()} MiB)');
    final spec = SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('http://127.0.0.1:${origin.port}/m.bin'),
    );
    final handle = await source.open(spec);
    for (final r in logger.records.where((r) => r.message.contains('Storage:'))) {
      _say('LOG ${r.message}');
    }
    final plan = logger.records
        .map((r) => r.message)
        .firstWhere((m) => m.contains('Storage: mode=streaming'));
    final ring = int.parse(RegExp(r'ring=(\d+)MB').firstMatch(plan)![1]!) * _mib;
    _say('open: plan has kind=http storage=ram ring=${ring ~/ _mib} MiB: '
        '${plan.contains('kind=http') && plan.contains('storage=ram')}');
    expect(plan, contains('kind=http'));
    expect(plan, contains('storage=ram'));
    _say('handle: ${handle.playbackUri}  origin: ${spec.uri}');
    expect(handle.playbackUri, isNot(spec.uri));
    expect(handle.playbackUri.host, '127.0.0.1');
    final store = (source.httpBackend! as Aria2FfiBackend).ramStore('bounded-0')!;
    var worst = 0;
    for (final at in [0, 800 * _mib, 0]) {
      await handle.seekHint(at);
      expect(await _readMatch(handle.playbackUri, at, _slice, 'read'), isTrue);
      final held = store.bytes;
      worst = max(worst, held);
      _say('store bytes after read at $at: $held (limit 2 x ring = ${2 * ring}) ok=${held <= 2 * ring}');
      expect(held, lessThanOrEqualTo(2 * ring));
    }
    final duOpen = await _sh('du', ['-sk', cache.path]);
    _say('du -sk cache (stream open): $duOpen');
    expect(int.parse(duOpen.split(RegExp(r'\s+')).first), lessThan(64));
    await handle.dispose();
    final duAfter = await _sh('du', ['-sk', cache.path]);
    _say('du -sk cache (after close): $duAfter');
    expect(int.parse(duAfter.split(RegExp(r'\s+')).first), lessThan(64));
    _say('cache dir listing: ${cache.listSync().map((e) => e.path.split('/').last).toList()}');
    _say('store bytes after close: ${store.bytes}');
    expect(store.bytes, 0);
    final freeAfter = fs.freeBytes(volume.mount.path);
    final dfAfter = await _sh('df', ['-k', volume.mount.path]);
    _say('free after: $freeAfter bytes; difference ${(freeBefore - freeAfter).abs()} bytes '
        '(< ${8 * _mib}: ${(freeBefore - freeAfter).abs() < 8 * _mib})');
    expect((freeBefore - freeAfter).abs(), lessThan(8 * _mib));
    _say('peak store bytes: $worst');
    File('${Platform.environment['EVIDENCE'] ?? '.'}/df_before.txt').writeAsStringSync('$dfBefore\n');
    File('${Platform.environment['EVIDENCE'] ?? '.'}/df_after.txt').writeAsStringSync('$dfAfter\n');
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('full: a disk-mode HTTP stream moves to memory when the disk fills', () async {
    if (scen != 'full') return;
    final volume = await _volume(3300);
    await _fill(fs, volume, (2.9 * 1024 * _mib).round());
    final cache = Directory('${volume.mount.path}/cache')..createSync();
    // About 40 MB/s: the fill below overtakes the download.
    final origin = await _origin(pause: const Duration(milliseconds: 25));
    final logger = MemoryLogger();
    final source = StreamSourceImpl(logger: logger, cacheDir: cache, measureDiskSpeed: false);
    addTearDown(source.dispose);
    _say('free before: ${(fs.freeBytes(volume.mount.path) / _mib).round()} MiB');
    final spec = SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('http://127.0.0.1:${origin.port}/m.bin'),
    );
    final handle = await source.open(spec);
    final plan = logger.records
        .map((r) => r.message)
        .firstWhere((m) => m.contains('Storage: mode='));
    _say('LOG $plan');
    expect(plan, isNot(contains('storage=ram')));
    expect(await _readMatch(handle.playbackUri, 0, 4 * _mib, 'read before fill'), isTrue);
    // Fill the volume to the last byte and keep it full.
    await _fill(fs, volume, 0);
    _say('free after fill: ${(fs.freeBytes(volume.mount.path) / _mib).round()} MiB');
    final watch = Stopwatch()..start();
    while (!logger.records.any((r) => r.message.contains('disk full -> HTTP stream moved to memory')) &&
        watch.elapsed < const Duration(minutes: 2)) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    for (final r in logger.records.where((r) => r.message.contains('Storage:') || r.message.contains('disk'))) {
      _say('LOG ${r.message}');
    }
    expect(
      logger.records.any((r) => r.message.contains('Storage: disk full -> HTTP stream moved to memory')),
      isTrue,
    );
    _say('moved to memory after ${watch.elapsed.inMilliseconds} ms');
    await handle.seekHint(4 * _mib);
    expect(await _readMatch(handle.playbackUri, 4 * _mib, 40 * _mib, 'read 40 MiB at the play head'), isTrue);
    await handle.seekHint(700 * _mib);
    expect(await _readMatch(handle.playbackUri, 700 * _mib, 20 * _mib, 'read at 700 MiB'), isTrue);
    final partials = cache.listSync().map((e) => e.path.split('/').last).where((n) => n.contains('.partial'));
    _say('partial files left: ${partials.toList()}');
    expect(partials, isEmpty);
    await handle.dispose();
    _say('free at the end: ${(fs.freeBytes(volume.mount.path) / _mib).round()} MiB (junk file keeps it full)');
  }, timeout: const Timeout(Duration(minutes: 8)));
}
