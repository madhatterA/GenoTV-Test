import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/http/origin_lane.dart';

const _mib = 1024 * 1024;

Uint8List _bytes(int start, int count) => Uint8List.fromList([
  for (var i = start; i < start + count; i++) (i * 31 + (i >> 8)) & 0xff,
]);

/// A range origin that counts what the client does to it.
class _Origin {
  _Origin(this.size);
  final int size;
  Duration chunkDelay = Duration.zero;
  bool closeEach = false;
  bool ignoreRange = false;
  bool unknownTotal = false;
  Uri? redirectTo;
  int dropRequest = -1;
  final List<(int, int)> ranges = [];
  final Set<int> ports = {};
  int requests = 0;
  int active = 0;
  int peak = 0;
  int aborted = 0;
  int completed = 0;
  int sockets = 0;
  late HttpServer server;

  Uri get uri => Uri.parse('http://127.0.0.1:${server.port}/m.bin');

  static Future<_Origin> start(int size) async {
    final origin = _Origin(size);
    origin.server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => origin.server.close(force: true));
    origin.server.listen(origin._handle);
    return origin;
  }

  Future<void> _handle(HttpRequest req) async {
    final index = requests++;
    ports.add(req.connectionInfo!.remotePort);
    final info = server.connectionsInfo();
    sockets = math.max(sockets, info.total);
    final res = req.response;
    if (redirectTo != null) {
      res
        ..statusCode = HttpStatus.found
        ..headers.set(HttpHeaders.locationHeader, redirectTo.toString());
      await res.close();
      return;
    }
    final header = req.headers.value(HttpHeaders.rangeHeader);
    final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(header ?? '');
    var start = 0;
    var end = size - 1;
    if (m != null && !ignoreRange) {
      start = int.parse(m[1]!);
      end = math.min(size - 1, m[2]!.isEmpty ? size - 1 : int.parse(m[2]!));
      ranges.add((start, end));
      res
        ..statusCode = HttpStatus.partialContent
        ..headers.set(
          'content-range',
          'bytes $start-$end/${unknownTotal ? '*' : size}',
        );
    } else {
      ranges.add((start, end));
    }
    if (closeEach) res.headers.set(HttpHeaders.connectionHeader, 'close');
    res.contentLength = end - start + 1;
    active++;
    peak = math.max(peak, active);
    try {
      if (index == dropRequest) {
        final socket = await res.detachSocket(writeHeaders: false);
        socket
          ..write(
            'HTTP/1.1 206 Partial Content\r\ncontent-range: bytes $start-$end/$size\r\n'
            'content-length: ${end - start + 1}\r\n\r\n',
          )
          ..add(_bytes(start, 1000));
        await socket.flush();
        socket.destroy();
        aborted++;
        return;
      }
      for (var at = start; at <= end; at += 64 * 1024) {
        res.add(_bytes(at, math.min(64 * 1024, end - at + 1)));
        if (chunkDelay > Duration.zero) {
          await res.flush();
          await Future<void>.delayed(chunkDelay);
        }
      }
      await res.close();
      completed++;
    } on Object {
      aborted++;
    } finally {
      active--;
    }
  }
}

Stream<List<int>> _read(
  _Origin origin,
  int start,
  int end, {
  int priority = LanePriority.readAhead,
  int Function()? limit,
  MemoryLogger? logger,
  Uri? uri,
}) => OriginLane.read(
  uri ?? origin.uri,
  options: const TransportOptions(),
  headers: const {},
  start: start,
  endInclusive: end,
  priority: (_) => priority,
  limit: limit,
  logger: logger,
);

Future<Uint8List> _all(Stream<List<int>> s) => readAll(s);

void main() {
  tearDown(OriginLane.closeAll);

  test('open, far seek and seek back: one connection, one request at a time, bounded ranges', () async {
    final origin = await _Origin.start(900 * _mib);
    final head = await _all(
      _read(origin, 0, _mib - 1, priority: LanePriority.open),
    );
    expect(head, _bytes(0, _mib));
    final tail = await _all(
      _read(
        origin,
        900 * _mib - 64 * 1024,
        900 * _mib - 1,
        priority: LanePriority.open,
      ),
    );
    expect(tail, _bytes(900 * _mib - 64 * 1024, 64 * 1024));
    expect(
      await _all(_read(origin, 5785, 5785 + 4 * _mib - 1)),
      _bytes(5785, 4 * _mib),
    );
    expect(
      await _all(_read(origin, 600 * _mib, 600 * _mib + 8 * _mib - 1)),
      _bytes(600 * _mib, 8 * _mib),
    );
    expect(
      await _all(_read(origin, 10 * _mib, 10 * _mib + 8 * _mib - 1)),
      _bytes(10 * _mib, 8 * _mib),
    );
    expect(origin.ports.length, 1);
    expect(origin.peak, 1);
    expect(origin.aborted, 0);
    for (final (a, b) in origin.ranges) {
      expect(b - a + 1, lessThanOrEqualTo(16 * _mib));
    }
    expect(origin.ranges.first, (0, _mib - 1));
  });

  test('a demand queued behind read-ahead is sent next', () async {
    final origin = await _Origin.start(64 * _mib)
      ..chunkDelay = const Duration(milliseconds: 20);
    final first = _all(_read(origin, 0, 3 * _mib - 1));
    final second = _all(_read(origin, 20 * _mib, 22 * _mib - 1));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final demand = _all(
      _read(origin, 40 * _mib, 41 * _mib - 1, priority: LanePriority.demand),
    );
    await Future.wait([first, second, demand]);
    final starts = origin.ranges.map((r) => r.$1).toList();
    // The first read's current piece finishes, then the demand, then the read-ahead continues.
    expect(starts[0], 0);
    expect(starts[1], 40 * _mib);
    expect(starts.indexOf(40 * _mib), lessThan(starts.indexOf(20 * _mib)));
    expect(origin.ports.length, 1);
    expect(origin.peak, 1);
    expect(origin.aborted, 0);
  });

  test('a seek during a piece: the piece completes, the next request is the seek target', () async {
    final origin = await _Origin.start(64 * _mib)
      ..chunkDelay = const Duration(milliseconds: 15);
    final sub = _read(origin, 0, 8 * _mib - 1).listen((_) {});
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await sub.cancel();
    final bytes = await _all(
      _read(
        origin,
        30 * _mib,
        30 * _mib + _mib - 1,
        priority: LanePriority.demand,
      ),
    );
    expect(bytes, _bytes(30 * _mib, _mib));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(origin.ranges.map((r) => r.$1), [0, 30 * _mib]);
    expect(origin.completed, 2);
    expect(origin.aborted, 0);
    expect(origin.ports.length, 1);
  });

  test(
    'a dropped connection: the next read reconnects, never two connections',
    () async {
      final origin = await _Origin.start(16 * _mib)
        ..dropRequest = 0;
      await expectLater(_all(_read(origin, 0, _mib - 1)), throwsA(anything));
      expect(await _all(_read(origin, 0, _mib - 1)), _bytes(0, _mib));
      expect(origin.ports.length, 2);
      expect(origin.sockets, lessThanOrEqualTo(2));
      expect(origin.peak, 1);
    },
  );

  test('a server that closes after each response: still one connection at a time, logged once', () async {
    final origin = await _Origin.start(16 * _mib)
      ..closeEach = true;
    final logger = MemoryLogger();
    for (var i = 0; i < 4; i++) {
      expect(
        await _all(_read(origin, i * _mib, (i + 1) * _mib - 1, logger: logger)),
        _bytes(i * _mib, _mib),
      );
    }
    expect(origin.peak, 1);
    expect(
      logger.records.where(
        (r) => r.message.contains('server closes after each response'),
      ),
      hasLength(1),
    );
  });

  test('a server that ignores Range fails plainly; an unknown size is reported as unknown', () async {
    final plain = await _Origin.start(_mib)
      ..ignoreRange = true;
    await expectLater(
      _all(_read(plain, 0, 1023)),
      throwsA(
        isA<TransportFailure>().having(
          (e) => '${e.cause}',
          'cause',
          contains('no 206'),
        ),
      ),
    );
    final unknown = await _Origin.start(_mib)
      ..unknownTotal = true;
    OriginAnswer? answer;
    final bytes = await _all(
      OriginLane.read(
        unknown.uri,
        options: const TransportOptions(),
        headers: const {},
        start: 0,
        endInclusive: 1023,
        priority: (_) => LanePriority.open,
        onAnswer: (a) => answer = a,
      ),
    );
    expect(bytes, _bytes(0, 1024));
    expect(answer!.total, isNull);
    expect(unknown.ports.length, 1);
  });

  test(
    'a redirect to a second host: the following requests use that host\'s lane',
    () async {
      final target = await _Origin.start(8 * _mib);
      final front = await _Origin.start(8 * _mib)
        ..redirectTo = target.uri;
      expect(await _all(_read(front, 0, _mib - 1)), _bytes(0, _mib));
      expect(await _all(_read(front, _mib, 2 * _mib - 1)), _bytes(_mib, _mib));
      expect(front.requests, 1);
      expect(target.ranges.map((r) => r.$1), [0, _mib]);
      expect(target.ports.length, 1);
    },
  );

  test('the cap paces every origin byte', () async {
    final origin = await _Origin.start(8 * _mib);
    final watch = Stopwatch()..start();
    await _all(_read(origin, 0, 512 * 1024 - 1, limit: () => _mib));
    expect(watch.elapsedMilliseconds, inInclusiveRange(400, 1500));
  });
}
