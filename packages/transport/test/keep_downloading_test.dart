import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:contracts/contracts.dart';
import 'package:contracts/fakes/fake_repositories.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';

const _mib = 1024 * 1024;

void main() {
  late Directory root;
  late HttpServer origin;
  late HttpClient client;
  late FakeTransportStateRepository state;
  late StreamSourceImpl source;
  var total = 12 * _mib;

  SourceSpec spec() => SourceSpec(
    kind: SourceKind.httpUrl,
    uri: Uri.parse('http://127.0.0.1:${origin.port}/movie.bin'),
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('keep-dl-');
    total = 12 * _mib;
    client = HttpClient();
    state = FakeTransportStateRepository();
    origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin.listen((req) async {
      final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(req.headers.value('range') ?? '');
      final start = m == null ? 0 : int.parse(m[1]!);
      final end = m == null || m[2]!.isEmpty ? total - 1 : int.parse(m[2]!).clamp(0, total - 1);
      req.response.headers.set('accept-ranges', 'bytes');
      if (m != null) {
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set('content-range', 'bytes $start-$end/$total');
      }
      req.response.contentLength = end - start + 1;
      if (req.method != 'HEAD') {
        try {
          for (var at = start; at <= end; at += _mib) {
            req.response.add(Uint8List((end - at + 1).clamp(0, _mib)));
            await req.response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 60));
          }
        } on Object {
          // client closed mid-range
        }
      }
      await req.response.close().catchError((Object _) => req.response);
    });
    source = StreamSourceImpl(exactCacheLimit: true, measureDiskSpeed: false, logger: MemoryLogger(), cacheDir: Directory('${root.path}/c'), state: state);
  });

  tearDown(() async {
    await source.dispose();
    client.close(force: true);
    await origin.close(force: true);
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<StreamHandle> play() async {
    final handle = await source.open(spec(), options: const TransportOptions(cacheLimitBytes: 64 * _mib));
    final req = await client.getUrl(handle.playbackUri);
    req.headers.set('range', 'bytes=0-${_mib - 1}');
    await (await req.close()).drain<void>();
    return handle;
  }

  test('a kept download finishes after the player closed, then stops holding the stream', () async {
    final key = deriveSourceKey(spec());
    final handle = await play();
    expect(await source.keepDownloading(spec()), isTrue);
    expect(source.keeping.keys, [key]);
    await handle.dispose(); // the player closes
    final deadline = DateTime.now().add(const Duration(seconds: 40));
    while (source.keeping.isNotEmpty) {
      expect(DateTime.now().isBefore(deadline), isTrue, reason: 'never finished: ${source.keeping[key]?.have}');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    var have = 0;
    for (var i = 0; i < 50 && have < total; i++) {
      have = (await source.cachedBytes(key)).have;
      if (have < total) await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(have, total);
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('a file larger than the cache limit is not kept', () async {
    final handle = await source.open(spec(), options: const TransportOptions(cacheLimitBytes: 4 * _mib));
    expect(await source.keepDownloading(spec()), isFalse);
    expect(source.keeping, isEmpty);
    await handle.dispose();
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('delete refuses a playing stream; a closed one loses its files and record', () async {
    final key = deriveSourceKey(spec());
    final handle = await play();
    expect(await source.deleteCached(key), isNull);
    await handle.dispose();
    expect((await source.cachedBytes(key)).have, greaterThan(0));
    final freed = await source.deleteCached(key);
    expect(freed, greaterThan(0));
    expect((await source.cachedBytes(key)).have, 0);
    expect(await state.get(key), isNull);
    final left = Directory('${root.path}/c').listSync().map((e) => e.path).where((p) => p.contains('.partial'));
    expect(left, isEmpty);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('delete stops a kept download first', () async {
    final key = deriveSourceKey(spec());
    final handle = await play();
    await source.keepDownloading(spec());
    await handle.dispose();
    expect(await source.deleteCached(key), isNotNull);
    expect(source.keeping, isEmpty);
    expect((await source.cachedBytes(key)).have, 0);
  }, timeout: const Timeout(Duration(seconds: 60)));
}
