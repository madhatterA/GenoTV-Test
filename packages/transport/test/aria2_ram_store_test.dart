import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/http/aria2_backend.dart';
import 'package:transport/src/http/ffi/aria2_ffi_backend.dart';
import 'package:transport/src/http/ffi/aria2_ffi_session.dart';

const _mib = 1024 * 1024;
const _complete = 3;

void main() {
  late HttpServer server;
  late Directory directory;
  late Aria2FfiSession session;
  final payloads = <String, Uint8List>{};
  var nextStore = 100;

  setUp(() async {
    payloads
      ..['/a'] = _bytes(3 * _mib, 1)
      ..['/b'] = _bytes(_mib, 2)
      ..['/big'] = _bytes(6 * _mib, 3);
    server = await _serve(payloads);
    directory = await Directory.systemTemp.createTemp('aria2-ram-');
    session = Aria2FfiSession(openAria2Library());
  });

  tearDown(() async {
    session.dispose();
    await server.close(force: true);
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  Future<int> download(String path, String output) => _retryBusy(
    () => session.addUri(
      Uri.parse('http://127.0.0.1:${server.port}$path'),
      directory: directory.path,
      output: output,
      options: aria2StreamingOptions,
    ),
  );

  test('a registered path downloads into memory, not onto disk', () async {
    final store = session.ramStore(nextStore++);
    addTearDown(store.release);
    final out = '${directory.path}/main.partial';
    store.register(out, ringBytes: 8 * _mib);
    final gid = await download('/a', 'main.partial');
    final done = await _waitForStatus(
      session,
      gid,
      (s) => s.state >= _complete,
    );
    expect(done.state, _complete);
    expect(store.read(0, 3 * _mib), payloads['/a']);
    expect(store.bytes, 3 * _mib);
    expect(
      directory.listSync(),
      isEmpty,
      reason: 'no file, no .1, no control file',
    );
  });

  test('two registrations share one store at their own base', () async {
    final store = session.ramStore(nextStore++);
    addTearDown(store.release);
    store.register('${directory.path}/main.partial', ringBytes: 8 * _mib);
    store.register(
      '${directory.path}/window.bin',
      base: 4 * _mib,
      ringBytes: 8 * _mib,
    );
    final main = await download('/a', 'main.partial');
    final window = await download('/b', 'window.bin');
    await _waitForStatus(session, main, (s) => s.state == _complete);
    await _waitForStatus(session, window, (s) => s.state == _complete);
    expect(store.read(4 * _mib, _mib), payloads['/b']);
    expect(store.read(0, 3 * _mib), payloads['/a']);
    expect(store.read(3 * _mib, 10), isEmpty, reason: 'gap is not stored');
  });

  test('drop frees whole chunks only; a dropped range reads short', () async {
    final store = session.ramStore(nextStore++);
    store.register('${directory.path}/main.partial', ringBytes: 8 * _mib);
    final gid = await download('/a', 'main.partial');
    await _waitForStatus(session, gid, (s) => s.state == _complete);
    expect(store.drop(_mib ~/ 2, _mib), 0, reason: 'covers no whole chunk');
    expect(store.bytes, 3 * _mib);
    expect(store.drop(_mib, _mib), _mib);
    expect(store.bytes, 2 * _mib);
    expect(store.read(_mib, 10), isEmpty);
    expect(store.read(0, 2 * _mib).length, _mib, reason: 'stops at the hole');
    expect(store.read(2 * _mib, _mib), payloads['/a']!.sublist(2 * _mib));
    store.release();
    expect(store.bytes, 0);
    expect(() => store.read(0, 1), throwsA(isA<Aria2FfiException>()));
  });

  test('a write past 2 x ring fails the download with an error', () async {
    final store = session.ramStore(nextStore++);
    addTearDown(store.release);
    store.register('${directory.path}/main.partial', ringBytes: _mib);
    final gid = await download('/big', 'main.partial');
    final done = await _waitForStatus(
      session,
      gid,
      (s) => s.state >= _complete,
    );
    expect(done.failure, isA<Aria2FfiException>());
    expect(store.bytes, lessThanOrEqualTo(2 * _mib));
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('write puts bytes at an offset and refuses past the cap', () {
    final store = session.ramStore(nextStore++);
    addTearDown(store.release);
    store.register('${directory.path}/main.partial', ringBytes: _mib);
    final data = _bytes(_mib + 5, 9);
    store.write(3 * _mib - 7, data);
    expect(store.read(3 * _mib - 7, data.length), data);
    expect(store.bytes, data.length);
    expect(
      () => store.write(10 * _mib, _bytes(2 * _mib, 4)),
      throwsA(isA<Aria2FfiException>()),
    );
    expect(store.bytes, data.length);
  });

  test('an unregistered path still downloads to disk', () async {
    final gid = await download('/a', 'plain.bin');
    final done = await _waitForStatus(
      session,
      gid,
      (s) => s.state >= _complete,
    );
    expect(done.state, _complete);
    expect(
      File('${directory.path}/plain.bin').readAsBytesSync(),
      payloads['/a'],
    );
  });
}

Uint8List _bytes(int count, int seed) {
  final random = Random(seed);
  return Uint8List.fromList(
    List<int>.generate(count, (_) => random.nextInt(256)),
  );
}

Future<HttpServer> _serve(Map<String, Uint8List> payloads) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    final data = payloads[request.uri.path];
    if (data == null) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    var start = 0;
    var end = data.length;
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
        'bytes $start-${end - 1}/${data.length}',
      );
    }
    request.response.contentLength = end - start;
    try {
      request.response.add(data.sublist(start, end));
      await request.response.close();
    } on Object {
      // aria2 aborted the transfer (cap test); nothing to serve any more.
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

Future<Aria2FfiStatus> _waitForStatus(
  Aria2FfiSession session,
  int gid,
  bool Function(Aria2FfiStatus status) predicate,
) async {
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (DateTime.now().isBefore(deadline)) {
    final status = await _retryBusy(() => session.status(gid));
    if (predicate(status)) return status;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  throw TimeoutException('aria2 status condition was not reached');
}
