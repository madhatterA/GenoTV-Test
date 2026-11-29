// Proof harness for the aria2 memory writer (not part of the suite: no _test
// suffix). Run: flutter test --no-pub test/harness/aria2_ram_proof.dart
// A 300 MiB random file is served from a temp dir; aria2 downloads it into a
// memory store; 20 MiB are read at 0, at 250 MiB and at 0 again and compared by
// sha256 with the source slice. Everything printed goes to stdout (proof.log).
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/http/aria2_backend.dart';
import 'package:transport/src/http/ffi/aria2_ffi_backend.dart';
import 'package:transport/src/http/ffi/aria2_ffi_session.dart';

const _mib = 1024 * 1024;
const _size = 300 * _mib;
const _slice = 20 * _mib;

void main() {
  test('aria2 downloads 300 MiB into memory', () async {
    final work = await Directory.systemTemp.createTemp('aria2-ram-proof-');
    addTearDown(() => work.delete(recursive: true));
    final source = File('${work.path}/source.bin');
    final random = Random.secure();
    final sink = source.openWrite();
    for (var i = 0; i < _size ~/ _mib; i++) {
      sink.add(
        Uint8List.fromList(
          List<int>.generate(_mib, (_) => random.nextInt(256)),
        ),
      );
    }
    await sink.close();
    final out = Directory('${work.path}/out')..createSync();
    final server = await _serve(source);
    addTearDown(() => server.close(force: true));

    final session = Aria2FfiSession(openAria2Library());
    addTearDown(session.dispose);
    final store = session.ramStore(7);
    store.register('${out.path}/movie.partial', ringBytes: 512 * _mib);
    final gid = await _retryBusy(
      () => session.addUri(
        Uri.parse('http://127.0.0.1:${server.port}/movie'),
        directory: out.path,
        output: 'movie.partial',
        options: aria2StreamingOptions,
      ),
    );
    final watch = Stopwatch()..start();
    final done = await _wait(session, gid);
    _say(
      'download state=${done.state} completed=${done.completedLength} '
      'total=${done.totalLength} seconds=${watch.elapsedMilliseconds / 1000}',
    );
    expect(done.state, 3);

    final raf = source.openSync();
    addTearDown(raf.closeSync);
    for (final offset in <int>[0, 250 * _mib, 0]) {
      raf.setPositionSync(offset);
      final want = sha256.convert(raf.readSync(_slice)).toString();
      final got = sha256.convert(store.read(offset, _slice)).toString();
      _say(
        'read offset=${offset ~/ _mib}MiB len=20MiB sha256=$got '
        'source=$want match=${got == want}',
      );
      expect(got, want);
    }

    final du = Process.runSync('du', <String>[
      '-sk',
      out.path,
    ]).stdout.toString().trim();
    final duKb = int.parse(du.split(RegExp(r'\s+')).first);
    _say('du -sk output dir: $du (limit 64) files=${out.listSync().length}');
    expect(duKb, lessThan(64));

    final written = done.completedLength;
    _say('store bytes=${store.bytes} written=$written dropped=0');
    expect(store.bytes, written);
    final freed = store.drop(0, 100 * _mib);
    _say(
      'drop 0..100MiB freed=$freed store bytes=${store.bytes} '
      'written-dropped=${written - freed}',
    );
    expect(store.bytes, written - freed);
    store.release();
    _say('after release store bytes=${store.bytes}');
    expect(store.bytes, 0);
  }, timeout: const Timeout(Duration(minutes: 3)));
}

void _say(String line) => stdout.writeln(line);

Future<HttpServer> _serve(File file) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    final length = file.lengthSync();
    var start = 0;
    var end = length;
    final range = request.headers.value(HttpHeaders.rangeHeader);
    final match = range == null
        ? null
        : RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
    request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    if (match != null) {
      start = int.parse(match.group(1)!);
      if (match.group(2)!.isNotEmpty) end = int.parse(match.group(2)!) + 1;
      request.response.statusCode = HttpStatus.partialContent;
      request.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-${end - 1}/$length',
      );
    }
    request.response.contentLength = end - start;
    try {
      await request.response.addStream(file.openRead(start, end));
      await request.response.close();
    } on Object {
      // The client closed early; nothing to serve any more.
    }
  });
  return server;
}

Future<T> _retryBusy<T>(T Function() operation) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (true) {
    try {
      return operation();
    } on Aria2FfiException catch (error) {
      if (error.code != -3 || DateTime.now().isAfter(deadline)) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }
}

Future<Aria2FfiStatus> _wait(Aria2FfiSession session, int gid) async {
  final deadline = DateTime.now().add(const Duration(minutes: 2));
  while (DateTime.now().isBefore(deadline)) {
    final status = await _retryBusy(() => session.status(gid));
    if (status.state >= 3) return status;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw TimeoutException('aria2 download did not finish');
}
