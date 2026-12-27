import 'dart:io';
import 'dart:typed_data';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

Uint8List _makePayload(int length) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = (i * 31 + (i >> 8)) & 0xff;
  }
  return out;
}

({int start, int end})? _parseRequestRange(String? raw, int total) {
  if (raw == null) return null;
  final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(raw.trim());
  if (m == null) return null;
  final start = int.parse(m.group(1)!);
  final endStr = m.group(2)!;
  final requestedEnd = endStr.isEmpty ? total - 1 : int.parse(endStr);
  final end = requestedEnd >= total ? total - 1 : requestedEnd;
  return (start: start, end: end);
}

void main() {
  setUpAll(() {
    HttpOverrides.global = null;
  });

  test(
    'small image (<= 48 KB) returning 206 completes in 1 request with Connection: close',
    () async {
      final payload = _makePayload(12 * 1024);
      final requests = <({String? range, String? connection})>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        requests.add((
          range: req.headers.value(HttpHeaders.rangeHeader),
          connection: req.headers.value(HttpHeaders.connectionHeader),
        ));
        final r = _parseRequestRange(
          req.headers.value(HttpHeaders.rangeHeader),
          payload.length,
        )!;
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.contentType = ContentType('image', 'jpeg');
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes ${r.start}-${r.end}/${payload.length}',
        );
        req.response.add(payload.sublist(r.start, r.end + 1));
        await req.response.close();
      });

      final client = RoutedNetworkImage.newClient();
      addTearDown(() => client.close(force: true));
      final table = RouteTable()
        ..define(imgTarget, ['http://127.0.0.1:${server.port}']);

      final got = await RoutedNetworkImage.fetchTmdb(
        client,
        '/t/p/w185/small.jpg',
        table: table,
        scheduler: ResilientHttpScheduler.images(sleep: (_) async {}),
      );

      expect(got, orderedEquals(payload));
      expect(requests, hasLength(1));
      expect(requests.single.range, 'bytes=0-49151');
      expect(requests.single.connection?.toLowerCase(), 'close');
    },
  );

  test(
    'large image (~110 KB) returning 206 fetches 3 parallel chunks and reassembles byte-for-byte',
    () async {
      final payload = _makePayload(110 * 1024); // 112640 bytes -> 3 chunks
      final ranges = <String>[];
      final connections = <String?>[];
      var tailInFlight = 0;
      var peakTailInFlight = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final rawRange = req.headers.value(HttpHeaders.rangeHeader)!;
        ranges.add(rawRange);
        connections.add(req.headers.value(HttpHeaders.connectionHeader));
        final r = _parseRequestRange(rawRange, payload.length)!;
        if (r.start > 0) {
          tailInFlight++;
          if (tailInFlight > peakTailInFlight) peakTailInFlight = tailInFlight;
          await Future<void>.delayed(const Duration(milliseconds: 60));
          tailInFlight--;
        }
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.contentType = ContentType('image', 'jpeg');
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes ${r.start}-${r.end}/${payload.length}',
        );
        req.response.add(payload.sublist(r.start, r.end + 1));
        await req.response.close();
      });

      final client = RoutedNetworkImage.newClient();
      addTearDown(() => client.close(force: true));
      final table = RouteTable()
        ..define(imgTarget, ['http://127.0.0.1:${server.port}']);

      final got = await RoutedNetworkImage.fetchTmdb(
        client,
        '/t/p/w1280/backdrop.jpg',
        table: table,
        scheduler: ResilientHttpScheduler.images(sleep: (_) async {}),
      );

      expect(got, orderedEquals(payload));
      expect(ranges, hasLength(3));
      expect(ranges.first, 'bytes=0-49151');
      expect(
        ranges.skip(1).toSet(),
        equals({'bytes=49152-98303', 'bytes=98304-112639'}),
      );
      expect(peakTailInFlight, 2, reason: 'Remaining chunks fetch in parallel');
      expect(
        connections.every((c) => c?.toLowerCase() == 'close'),
        isTrue,
        reason: 'Each chunk uses an independent TCP connection',
      );
    },
  );

  test(
    'server returning 200 OK (no Range support) returns full bytes in 1 request',
    () async {
      final payload = _makePayload(90 * 1024);
      var hits = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        hits++;
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType('image', 'jpeg');
        req.response.add(payload);
        await req.response.close();
      });

      final client = RoutedNetworkImage.newClient();
      addTearDown(() => client.close(force: true));
      final table = RouteTable()
        ..define(imgTarget, ['http://127.0.0.1:${server.port}']);

      final got = await RoutedNetworkImage.fetchTmdb(
        client,
        '/t/p/w500/full.jpg',
        table: table,
        scheduler: ResilientHttpScheduler.images(sleep: (_) async {}),
      );

      expect(got, orderedEquals(payload));
      expect(hits, 1);
    },
  );

  test(
    'stalled 48 KB chunk splits into 32 KB sub-chunks and succeeds byte-for-byte',
    () async {
      final payload = _makePayload(110 * 1024);
      final seenRanges = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final rawRange = req.headers.value(HttpHeaders.rangeHeader)!;
        seenRanges.add(rawRange);
        final r = _parseRequestRange(rawRange, payload.length)!;
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.contentType = ContentType('image', 'jpeg');
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes ${r.start}-${r.end}/${payload.length}',
        );
        // Simulate Iranian ISP 32 KB flow cap stalling the second 48 KB chunk.
        if (rawRange == 'bytes=49152-98303') {
          req.response.contentLength = r.end - r.start + 1;
          req.response.add(payload.sublist(r.start, r.start + 8192));
          await req.response.flush();
          return;
        }
        req.response.add(payload.sublist(r.start, r.end + 1));
        await req.response.close();
      });

      final client = RoutedNetworkImage.newClient();
      addTearDown(() => client.close(force: true));
      final table = RouteTable()
        ..define(imgTarget, ['http://127.0.0.1:${server.port}']);

      final got = await RoutedNetworkImage.fetchTmdb(
        client,
        '/t/p/w500/capped.jpg',
        table: table,
        scheduler: ResilientHttpScheduler.images(sleep: (_) async {}),
        policy: BoundedRetryPolicy(
          maxRetries: 2,
          attemptTimeout: const Duration(milliseconds: 250),
          wallTimeout: const Duration(seconds: 5),
          baseDelay: Duration.zero,
        ),
      );

      expect(got, orderedEquals(payload));
      expect(seenRanges, contains('bytes=0-49151'));
      expect(seenRanges, contains('bytes=49152-98303'));
      expect(seenRanges, contains('bytes=49152-81919'));
      expect(seenRanges, contains('bytes=81920-98303'));
      expect(seenRanges, contains('bytes=98304-112639'));
    },
  );

  test(
    'HTTP 416 Range Not Satisfiable falls back to plain GET without Range header',
    () async {
      final payload = _makePayload(16 * 1024);
      final seenRanges = <String?>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final range = req.headers.value(HttpHeaders.rangeHeader);
        seenRanges.add(range);
        if (range != null) {
          req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType('image', 'png');
        req.response.add(payload);
        await req.response.close();
      });

      final client = RoutedNetworkImage.newClient();
      addTearDown(() => client.close(force: true));
      final table = RouteTable()
        ..define(imgTarget, ['http://127.0.0.1:${server.port}']);

      final got = await RoutedNetworkImage.fetchTmdb(
        client,
        '/t/p/w342/no-range.png',
        table: table,
        scheduler: ResilientHttpScheduler.images(sleep: (_) async {}),
      );

      expect(got, orderedEquals(payload));
      expect(seenRanges, ['bytes=0-49151', null]);
    },
  );

  test(
    'fetchTmdbWithClient preserves 48 KB Range chunking and 32 KB stall fallback via native client factory',
    () async {
      final payload = _makePayload(110 * 1024);
      final seenRanges = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final rawRange = req.headers.value(HttpHeaders.rangeHeader)!;
        seenRanges.add(rawRange);
        final r = _parseRequestRange(rawRange, payload.length)!;
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.contentType = ContentType('image', 'jpeg');
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes ${r.start}-${r.end}/${payload.length}',
        );
        if (rawRange == 'bytes=49152-98303') {
          req.response.contentLength = r.end - r.start + 1;
          req.response.add(payload.sublist(r.start, r.start + 8192));
          await req.response.flush();
          return;
        }
        req.response.add(payload.sublist(r.start, r.end + 1));
        await req.response.close();
      });

      final client = RoutedNetworkImage.newNativeClient();
      addTearDown(client.close);
      final table = RouteTable()
        ..define(imgTarget, ['http://127.0.0.1:${server.port}']);

      final got = await RoutedNetworkImage.fetchTmdbWithClient(
        client,
        '/t/p/w500/native-capped.jpg',
        table: table,
        scheduler: ResilientHttpScheduler.images(sleep: (_) async {}),
        policy: BoundedRetryPolicy(
          maxRetries: 2,
          attemptTimeout: const Duration(milliseconds: 250),
          wallTimeout: const Duration(seconds: 5),
          baseDelay: Duration.zero,
        ),
      );

      expect(got, orderedEquals(payload));
      expect(seenRanges, contains('bytes=0-49151'));
      expect(seenRanges, contains('bytes=49152-81919'));
      expect(seenRanges, contains('bytes=81920-98303'));
      expect(seenRanges, contains('bytes=98304-112639'));
    },
  );
}
