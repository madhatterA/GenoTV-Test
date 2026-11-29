import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/cache/fs_native.dart';
import 'package:transport/src/http/ffi/aria2_ffi_backend.dart';
import 'package:transport/src/http/ffi/aria2_ffi_session.dart';
import 'package:transport/transport.dart';

const _mib = 1024 * 1024;
const _gib = 1024 * _mib;
const _size = 160 * _mib;

/// 640 MiB of RAM: the memory budget is its 10%, the 64 MiB minimum.
const _ring = 64 * _mib;

class _FakeFs extends FsNative {
  _FakeFs(this.free);
  final int free;
  @override
  int freeBytes(String path) => free;
  @override
  int totalRamBytes() => 640 * _mib;
}

Uint8List _bytes(int start, int count) {
  final out = Uint8List(count);
  for (var i = 0; i < count; i++) {
    final at = start + i;
    out[i] = (at * 31 + (at >> 8) + (at >> 20)) & 0xff;
  }
  return out;
}

/// A range origin generating [size] bytes; [pause] delays every 1 MiB written; it records the
/// request headers of every GET.
class _Origin {
  _Origin(this.server, this.size, this.pause);
  final HttpServer server;
  final int size;
  final Duration? pause;
  final List<HttpHeaders> gets = [];
  Uri get uri => Uri.parse('http://127.0.0.1:${server.port}/m.bin');

  static Future<_Origin> start(int size, {Duration? pause}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final origin = _Origin(server, size, pause);
    server.listen(origin._serve);
    addTearDown(() => server.close(force: true));
    return origin;
  }

  Future<void> _serve(HttpRequest req) async {
    if (req.method == 'GET') gets.add(req.headers);
    final m = RegExp(r'bytes=(\d+)-(\d*)')
        .firstMatch(req.headers.value('range') ?? '');
    final start = m == null ? 0 : int.parse(m[1]!);
    final end = m == null || m[2]!.isEmpty ? size - 1 : int.parse(m[2]!);
    final res = req.response..headers.set('accept-ranges', 'bytes');
    if (m != null) {
      res.statusCode = HttpStatus.partialContent;
      res.headers.set('content-range', 'bytes $start-$end/$size');
    }
    res.contentLength = end - start + 1;
    try {
      if (req.method != 'HEAD') {
        for (var at = start; at <= end; at += _mib) {
          res.add(_bytes(at, (end - at + 1).clamp(0, _mib)));
          if (pause != null) {
            await res.flush();
            await Future<void>.delayed(pause!);
          }
        }
      }
      await res.close();
    } on Object {
      // The reader went away (a seek or a close): nothing to finish.
    }
  }
}

Future<Uint8List> _read(Uri uri, int from, int to) async {
  final client = HttpClient();
  try {
    final req = await client.getUrl(uri);
    req.headers.set('range', 'bytes=$from-$to');
    final res = await req.close();
    final out = BytesBuilder();
    await for (final chunk in res) {
      out.add(chunk);
    }
    return out.takeBytes();
  } finally {
    client.close(force: true);
  }
}

void main() {
  late Directory work;
  late MemoryLogger logger;
  setUp(() async {
    work = await Directory.systemTemp.createTemp('http-ram-');
    addTearDown(() async {
      if (await work.exists()) await work.delete(recursive: true);
    });
    logger = MemoryLogger();
  });

  StreamSourceImpl source({int free = (1.15 * _gib) ~/ 1}) {
    final s = StreamSourceImpl(
      logger: logger,
      cacheDir: Directory('${work.path}/cache'),
      fs: _FakeFs(free),
      measureDiskSpeed: false,
    );
    addTearDown(s.dispose);
    return s;
  }

  bool logged(String text) =>
      logger.records.any((r) => r.message.contains(text));
  SourceSpec spec(_Origin o) =>
      SourceSpec(kind: SourceKind.httpUrl, uri: o.uri);
  int held(StreamSourceImpl s, [String job = 'bounded-0']) =>
      (s.httpBackend! as Aria2FfiBackend).ramStore(job)!.bytes;
  List<String> cacheNames() =>
      Directory('${work.path}/cache')
          .listSync()
          .map((e) => e.uri.pathSegments.where((p) => p.isNotEmpty).last)
          .where((n) => !n.startsWith('.'))
          .toList();

  test(
    'streaming mode: a loopback handle, storage=ram, bytes match, no disk',
    () async {
      final origin = await _Origin.start(_size);
      final s = source();
      final handle = await s.open(spec(origin));
      expect(handle.playbackUri, isNot(origin.uri));
      expect(handle.playbackUri.host, '127.0.0.1');
      expect(logged('storage=ram'), isTrue);
      expect(await _read(handle.playbackUri, 0, _mib - 1), _bytes(0, _mib));
      expect(
        await _read(handle.playbackUri, 150 * _mib, 151 * _mib - 1),
        _bytes(150 * _mib, _mib),
      );
      expect(held(s), lessThanOrEqualTo(2 * _ring));
      expect(
        cacheNames().where(
          (n) => n.contains('.partial') || n.endsWith('.aria2'),
        ),
        isEmpty,
      );
      await handle.dispose();
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'far seeks keep the store within 2 x ring and dropped ranges come back',
    () async {
      final origin = await _Origin.start(_size);
      final s = source();
      final handle = await s.open(spec(origin));
      for (final at in [0, 100 * _mib, 150 * _mib, 0, 120 * _mib]) {
        await handle.seekHint(at);
        expect(
          await _read(handle.playbackUri, at, at + _mib - 1),
          _bytes(at, _mib),
        );
        expect(
          held(s),
          lessThanOrEqualTo(2 * _ring),
          reason: 'after reading $at',
        );
      }
      await handle.dispose();
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'a user agent and custom headers reach the origin, still in memory',
    () async {
      final origin = await _Origin.start(8 * _mib);
      final s = source();
      final handle = await s.open(
        spec(origin),
        options: const TransportOptions(
          userAgent: 'RamAgent/1',
          headers: {'X-Ram': 'yes'},
        ),
      );
      expect(logged('storage=ram'), isTrue);
      expect(await _read(handle.playbackUri, 0, 4095), _bytes(0, 4096));
      await handle.dispose();
      final windows = origin.gets.where((h) => h.value('range') != null);
      expect(windows, isNotEmpty);
      for (final h in windows) {
        expect(h.value('user-agent'), 'RamAgent/1');
        expect(h.value('x-ram'), 'yes');
      }
    },
  );

  test('a proxy is used and the stream is still in memory', () async {
    final origin = await _Origin.start(8 * _mib);
    final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => proxy.close(force: true));
    final seen = <String>[];
    proxy.listen((request) async {
      seen.add('${request.method} ${request.uri}');
      final client = HttpClient();
      try {
        final upstream = await client.openUrl(request.method, request.uri);
        final range = request.headers.value(HttpHeaders.rangeHeader);
        if (range != null) upstream.headers.set(HttpHeaders.rangeHeader, range);
        final response = await upstream.close();
        request.response.statusCode = response.statusCode;
        response.headers.forEach(
          (k, v) => k == 'transfer-encoding'
              ? null
              : request.response.headers.set(k, v),
        );
        await request.response.addStream(response);
        await request.response.close();
      } on Object {
        // The test ended while the origin lane's tail read was still passing through.
      } finally {
        client.close(force: true);
      }
    });
    final s = source();
    final handle = await s.open(
      spec(origin),
      options: TransportOptions(proxy: 'http://127.0.0.1:${proxy.port}'),
    );
    expect(logged('storage=ram'), isTrue);
    expect(await _read(handle.playbackUri, 0, 4095), _bytes(0, 4096));
    await handle.dispose();
    expect(seen.any((l) => l.startsWith('GET ${origin.uri}')), isTrue);
  });

  test('a disk download moves to memory: the partial is gone and the stream carries on', () async {
    final origin = await _Origin.start(32 * _mib);
    final backend = Aria2FfiBackend();
    addTearDown(backend.stop);
    final path = '${work.path}/m.partial';
    var fullCalls = 0;
    final id = await backend.addDownload(
      spec(origin),
      path,
      totalBytes: 32 * _mib,
      initialWindow: const ByteRange(0, 4 * _mib - 1),
      onDiskFull: () => fullCalls++,
    );
    await backend.changeWindow(id, const ByteRange(0, 4 * _mib - 1));
    for (var i = 0; i < 100; i++) {
      final status = await backend.status(id);
      if (status.available.containsRange(const ByteRange(0, 2 * _mib - 1)))
        break;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(File(path).existsSync(), isTrue);
    final store = await backend.moveToRam(id, _ring);
    expect(File(path).existsSync(), isFalse);
    expect(File('$path.aria2').existsSync(), isFalse);
    expect(backend.ramStore(id), same(store));
    await backend.changeWindow(id, const ByteRange(16 * _mib, 20 * _mib - 1));
    BackendStatus status;
    do {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      status = await backend.status(id);
    } while (!status.available.containsRange(
      const ByteRange(16 * _mib, 17 * _mib - 1),
    ));
    expect(store.read(16 * _mib, _mib), _bytes(16 * _mib, _mib));
    expect(File(path).existsSync(), isFalse);
    expect(fullCalls, 0);
    await backend.remove(id);
    expect(store.bytes, 0);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('an unsized memory download leaves no file and no control file, and frees on remove', () async {
    final origin = await _Origin.start(
      48 * _mib,
      pause: const Duration(milliseconds: 40),
    );
    final backend = Aria2FfiBackend();
    addTearDown(backend.stop);
    final path = '${work.path}/u.ram';
    final id = await backend.addDownload(
      spec(origin),
      path,
      ramRingBytes: _ring,
    );
    final store = backend.ramStore(id)!;
    while (store.bytes < 2 * _mib) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(File(path).existsSync(), isFalse);
    await backend.remove(id);
    expect(store.bytes, 0);
    expect(File(path).existsSync(), isFalse);
    expect(File('$path.aria2').existsSync(), isFalse);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('close and dispose free the memory', () async {
    final origin = await _Origin.start(32 * _mib);
    final s = source();
    final handle = await s.open(spec(origin));
    expect(await _read(handle.playbackUri, 0, _mib - 1), _bytes(0, _mib));
    final store = (s.httpBackend! as Aria2FfiBackend).ramStore('bounded-0')!;
    expect(store.bytes, greaterThan(0));
    await handle.dispose();
    expect(store.bytes, 0);
    final second = await s.open(spec(origin));
    expect(await _read(second.playbackUri, 0, _mib - 1), _bytes(0, _mib));
    final again = (s.httpBackend! as Aria2FfiBackend).ramStore('bounded-1')!;
    await s.dispose();
    expect(again.bytes, 0);
    expect(cacheNames().where((n) => n.startsWith('aria2-window-')), isEmpty);
  });
}
