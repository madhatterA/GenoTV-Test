import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import 'http_options.dart';

/// The origin asked the client to slow down (HTTP 429/503 with Retry-After).
/// [retryAfter] is the wait it asked for, capped at [maxRetryAfter], or null.
class OriginRateLimited extends HttpException {
  OriginRateLimited(super.message, {super.uri, this.retryAfter});
  static const Duration maxRetryAfter = Duration(seconds: 60);
  final Duration? retryAfter;

  /// Retry-After is delta-seconds or an HTTP date; anything else is ignored.
  static Duration? parse(String? value) {
    if (value == null) return null;
    final seconds = int.tryParse(value.trim());
    Duration? wait;
    if (seconds != null) {
      wait = Duration(seconds: seconds);
    } else {
      try {
        wait = HttpDate.parse(value).difference(DateTime.now());
      } on HttpException {
        return null;
      } on FormatException {
        return null;
      }
    }
    if (wait.isNegative) return null;
    return wait > maxRetryAfter ? maxRetryAfter : wait;
  }
}

/// The origin dropped the socket before a full response header arrived.
bool isConnectionClosed(Object error) =>
    (error is HttpException && error.message.contains('Connection closed')) ||
    (error is SocketException &&
        RegExp(
          'reset|broken pipe|closed',
          caseSensitive: false,
        ).hasMatch(error.message + (error.osError?.message ?? '')));

/// True when an HTTP status code represents a permanent authorization/access failure.
bool isPermanentAuthStatus(int status) =>
    status == HttpStatus.unauthorized || status == HttpStatus.forbidden;

/// True when an error/message represents a permanent HTTP 401/403 authorization failure.
bool isPermanentAuthCause(Object? cause) {
  if (cause == null) return false;
  final text = cause.toString().toLowerCase();
  return text.contains('returned 401') ||
      text.contains('returned 403') ||
      text.contains('http error 401') ||
      text.contains('http error 403') ||
      text.contains('status 401') ||
      text.contains('status 403') ||
      text.contains('401 unauthorized') ||
      text.contains('403 forbidden');
}

/// Order in which waiting reads are served (lower first): the bytes the player waits for right now, the
/// open sequence, read-ahead after the play head, the far tail prefetch.
abstract final class LanePriority {
  static const int demand = 1;
  static const int open = 2;
  static const int readAhead = 3;
  static const int tail = 4;
}

/// What the first answer of a read said (the probe needs it).
class OriginAnswer {
  const OriginAnswer({
    required this.uri,
    required this.total,
    required this.validator,
    this.status = HttpStatus.partialContent,
    this.contentType,
    this.contentEncoding,
    this.contentLength,
  });

  /// The server the bytes come from, after redirects.
  final Uri uri;

  /// File size from `Content-Range`, or null when the server did not say.
  final int? total;
  final String? validator;

  /// Whole-response reads only ([OriginLane.fetch]): the origin's status and the headers worth passing on.
  final int status;
  final String? contentType;
  final String? contentEncoding;
  final int? contentLength;
}

class _Read {
  _Read({
    required this.uri,
    required this.headers,
    required this.next,
    required this.end,
    required this.priority,
    required this.limit,
    required this.answerTimeout,
    required this.seq,
    required this.options,
    required this.what,
    required this.single,
    this.whole = false,
    this.range,
  }) {
    out = StreamController<List<int>>(
      onResume: _wake,
      onCancel: () {
        cancelled = true;
        _wake();
      },
    );
  }
  Uri uri;
  final Map<String, String> headers;
  int next;
  final int end;
  final int Function(int next) priority;
  final int Function() limit;
  final Duration answerTimeout;
  final int seq;
  final TransportOptions options;
  final String what;
  final bool single;

  /// One whole response with no piece split (an HLS playlist, segment, key); [range] is an optional
  /// `Range` header value for it (`#EXT-X-BYTERANGE`).
  final bool whole;
  final String? range;
  // ignore: close_sinks
  late final StreamController<List<int>> out;
  final Completer<OriginAnswer> answer = Completer<OriginAnswer>();
  bool cancelled = false;
  void Function()? interrupt;

  // Explicit watchdog cancellation differs from a routine seek, which
  // drains the current piece to keep the healthy connection reusable.
  void abort() {
    cancelled = true;
    _wake();
    interrupt?.call();
    if (!out.isClosed) unawaited(out.close());
  }

  int redirects = 0;
  Completer<void>? _resumed;

  void _wake() {
    final waiting = _resumed;
    if (waiting != null && !waiting.isCompleted) waiting.complete();
  }

  Future<void> waitResume() {
    _resumed = Completer<void>();
    return _resumed!.future;
  }
}

/// Every HTTP/HTTPS byte the app downloads from a server goes through that server's lane: one `HttpClient`
/// with one kept-alive connection, asked for bounded `Range` pieces one at a time. Reads wait in a priority
/// queue ([LanePriority]); the lane hands the client one piece at a time itself, so the order holds and a
/// response is always read to its end (the socket is reused, never aborted for a seek). It also paces all
/// bytes to the download cap.
final class OriginLane {
  OriginLane._(this.host, this._options, this._logger) {
    _client = _newClient();
  }

  static final Map<String, OriginLane> _lanes = <String, OriginLane>{};
  static final Map<String, Uri> _resolved = <String, Uri>{};
  static int _seq = 0;

  static const int firstPiece = 1024 * 1024;
  static const int maxPiece = 16 * 1024 * 1024;
  static const Duration idleTimeout = Duration(seconds: 15);
  static const int _maxRedirects = 5;

  final String host;
  final TransportOptions _options;
  AppLogger? _logger;
  late HttpClient _client;
  final List<_Read> _queue = [];
  final Stopwatch _clock = Stopwatch()..start();
  bool _running = false;
  bool _closeNoted = false;
  int? _port;
  int _paceFree = 0;
  double _speed = 0;
  int _lastPiece = 0;
  int _inFlight = 0;

  /// TCP connections this lane has seen answer (a lane normally has one).
  int connections = 0;

  /// Requests being served right now (0 or 1).
  int get inFlight => _inFlight;

  static String _keyOf(Uri uri, TransportOptions o) =>
      '${uri.scheme}://${uri.host}:${uri.port}|${o.proxy}|${o.verifyTls}|${o.userAgent}|${o.connectTimeoutSeconds}';

  /// The lane for [uri]'s server under [options]'s proxy and TLS settings.
  /// A named [lane] is a second connection to the same server (HLS subtitle renditions, like hls.js's
  /// separate subtitle loader), so a slow side stream never queues in front of the video.
  static OriginLane forServer(
    Uri uri,
    TransportOptions options, [
    AppLogger? logger,
    String lane = '',
  ]) => _lanes.putIfAbsent(
    '${_keyOf(uri, options)}|$lane',
    () => OriginLane._(uri.host, options, null),
  ).._logger ??= logger?.scoped('transport.http.lane');

  /// Requests the server of [uri] has running now (the stall log line).
  static int inFlightFor(Uri uri) => _lanes.entries
      .where(
        (e) => e.key.startsWith('${uri.scheme}://${uri.host}:${uri.port}|'),
      )
      .fold(0, (sum, e) => sum + e.value._inFlight);

  /// Closes every lane (idle sockets included). Reads still waiting are dropped.
  static void closeAll() {
    for (final lane in _lanes.values.toList()) {
      lane._close();
    }
    _lanes.clear();
    _resolved.clear();
  }

  HttpClient _newClient() {
    final client =
        configureOriginClient(HttpClient()..autoUncompress = false, _options)
          ..maxConnectionsPerHost = 1
          ..idleTimeout = const Duration(seconds: 60);
    return client;
  }

  /// Closes the client, and with it a socket that stopped answering, before any new connection is made.
  void _reset() {
    _port = null;
    _client.close(force: true);
    _client = _newClient();
  }

  void _close() {
    for (final read in _queue) {
      read.cancelled = true;
      unawaited(read.out.close());
    }
    _queue.clear();
    _client.close(force: true);
  }

  /// Reads bytes [start]..[endInclusive] of [uri] as a stream of chunks, in pieces of the lane's choosing.
  /// [priority] is asked again before each piece with the next byte to fetch. Cancel the subscription to
  /// drop the read: a ranged piece already on the wire is finished (and discarded), not aborted.
  /// Explicit [abort] interrupts the active socket on a watchdog restart or teardown.
  /// [single] ends the read after its first piece, whatever the server returned (the probe).
  static Stream<List<int>> read(
    Uri uri, {
    required TransportOptions options,
    required Map<String, String> headers,
    required int start,
    required int endInclusive,
    required int Function(int next) priority,
    int Function()? limit,
    Duration answerTimeout = idleTimeout,
    String what = 'origin',
    bool single = false,
    AppLogger? logger,
    void Function(OriginAnswer)? onAnswer,
    RequestCancelToken? abort,
  }) {
    final target = _resolved[uri.toString()] ?? uri;
    final read = _Read(
      uri: target,
      headers: headers,
      next: start,
      end: endInclusive,
      priority: priority,
      limit: limit ?? () => downloadLimit(options),
      answerTimeout: answerTimeout,
      seq: _seq++,
      options: options,
      what: what,
      single: single,
    );
    if (onAnswer != null) {
      read.answer.future.then(onAnswer, onError: (Object _) {});
    }
    // An unlistened answer future must not report its failure as unhandled.
    read.answer.future.ignore();
    if (abort != null) {
      final unregister = abort.onCancel(read.abort);
      unawaited(read.out.done.then((_) => unregister()));
    }
    forServer(target, options, logger)._enqueue(read);
    return read.out.stream;
  }

  /// One whole response of [uri] at demand priority (HLS playlists, segments, init sections, keys), as the
  /// origin's answer and its body. The answer completes with the final server's status and headers after
  /// redirects; cancel the body to drop the read (what is on the wire is finished and discarded when under
  /// [abortRemainder] bytes are left; otherwise the connection is closed).
  static (Future<OriginAnswer>, Stream<List<int>>) fetch(
    Uri uri, {
    required TransportOptions options,
    required Map<String, String> headers,
    String? range,
    String what = 'hls',
    String lane = '',
    AppLogger? logger,
  }) {
    final read = _Read(
      uri: _resolved[uri.toString()] ?? uri,
      headers: headers,
      next: 0,
      end: 0,
      priority: (_) => LanePriority.demand,
      limit: () => downloadLimit(options),
      answerTimeout: idleTimeout,
      seq: _seq++,
      options: options,
      what: what,
      single: true,
      whole: true,
      range: range,
    );
    read.answer.future.ignore();
    forServer(read.uri, options, logger, lane)._enqueue(read);
    return (read.answer.future, read.out.stream);
  }

  void _enqueue(_Read read) {
    _queue.add(read);
    if (_running) return;
    _running = true;
    unawaited(_pump());
  }

  _Read _best() {
    var best = _queue.first;
    var bestPriority = best.priority(best.next);
    for (final read in _queue.skip(1)) {
      final p = read.priority(read.next);
      if (p < bestPriority || (p == bestPriority && read.seq < best.seq)) {
        best = read;
        bestPriority = p;
      }
    }
    return best;
  }

  Future<void> _pump() async {
    try {
      while (true) {
        _queue.removeWhere((read) {
          if (read.cancelled && !read.out.isClosed) unawaited(read.out.close());
          return read.cancelled;
        });
        if (_queue.isEmpty) return;
        final read = _best();
        _queue.remove(read);
        _inFlight = 1;
        var handedOver = false;
        try {
          final interrupt = _reset;
          read.interrupt = interrupt;
          try {
            handedOver = await _piece(read);
          } finally {
            if (identical(read.interrupt, interrupt)) read.interrupt = null;
          }
        } catch (error, stack) {
          _inFlight = 0;
          if (!read.answer.isCompleted) read.answer.completeError(error, stack);
          if (!read.out.isClosed) {
            read.out.addError(error, stack);
            unawaited(read.out.close());
          }
          continue;
        }
        _inFlight = 0;
        if (handedOver) continue;
        if (read.cancelled || read.next > read.end) {
          if (!read.out.isClosed) unawaited(read.out.close());
        } else {
          _queue.add(read);
        }
      }
    } finally {
      _running = false;
      _inFlight = 0;
      if (_queue.isNotEmpty) {
        _running = true;
        unawaited(_pump());
      }
    }
  }

  /// One second of the last piece's speed, at most twice the last piece (a fast piece does not jump to the
  /// maximum), between 1 and 16 MiB.
  int get _pieceBytes => math.max(
    firstPiece,
    math.min(maxPiece, math.min(_speed.round(), 2 * _lastPiece)),
  );

  /// Fetches one piece of [read]. Returns true when the read moved to another server's lane (a redirect).
  Future<bool> _piece(_Read read) async {
    final whole = read.whole;
    final from = read.next;
    final to = whole ? 0 : math.min(read.end, from + _pieceBytes - 1);
    final watch = Stopwatch()..start();
    HttpClientResponse? got;
    for (var attempt = 1; ; attempt++) {
      try {
        final request = await _client.getUrl(read.uri);
        request.followRedirects = false;
        read.headers.forEach(request.headers.set);
        request.headers
          ..set(HttpHeaders.acceptEncodingHeader, 'identity')
          ..removeAll(HttpHeaders.rangeHeader);
        if (!whole) {
          request.headers.set(HttpHeaders.rangeHeader, 'bytes=$from-$to');
        } else if (read.range != null) {
          request.headers.set(HttpHeaders.rangeHeader, read.range!);
        }
        got = await request.close().timeout(read.answerTimeout);
        break;
      } on TimeoutException {
        _reset();
        throw TransportFailure.httpUnreachable(
          cause: 'origin did not answer within ${_seconds(read.answerTimeout)}',
        );
      } catch (error, stack) {
        if (!read.cancelled && attempt == 1 && isConnectionClosed(error)) {
          continue;
        }
        throw TransportFailure.httpUnreachable(
          cause: isConnectionClosed(error)
              ? 'the server closed the connection ($error)'
              : error,
          stack: stack,
        );
      }
    }
    final response = got;
    final port = response.connectionInfo?.localPort;
    if (port != null && port != _port) {
      _port = port;
      connections++;
      _logger?.info('origin lane connected $host');
    }
    if (!response.persistentConnection && !_closeNoted) {
      _closeNoted = true;
      _logger?.info('origin lane: server closes after each response ($host)');
    }
    final status = response.statusCode;
    if (response.isRedirect &&
        response.headers.value(HttpHeaders.locationHeader) != null) {
      await response.drain<void>();
      if (++read.redirects > _maxRedirects) {
        throw TransportFailure.httpUnreachable(cause: 'too many redirects');
      }
      final location = read.uri.resolve(
        response.headers.value(HttpHeaders.locationHeader)!,
      );
      _remember(read, location);
      read.uri = location;
      forServer(location, read.options, _logger)._enqueue(read);
      return true;
    }
    if (const {408, 429, 500, 502, 503, 504}.contains(status)) {
      await response.drain<void>();
      final retry = response.headers.value(HttpHeaders.retryAfterHeader);
      throw OriginRateLimited(
        '${read.what} returned $status (retry-after $retry)',
        uri: read.uri,
        retryAfter: OriginRateLimited.parse(retry),
      );
    }
    if (status >= 400 && status != HttpStatus.requestedRangeNotSatisfiable) {
      await response.drain<void>();
      throw TransportFailure.httpUnreachable(
        cause: '${read.what} returned $status',
      );
    }
    if (whole) return _whole(read, response);
    final range = RegExp(
      r'^bytes (\d+)-(\d+)/(\d+|\*)$',
    ).firstMatch(response.headers.value(HttpHeaders.contentRangeHeader) ?? '');
    final first = range == null ? -1 : int.parse(range[1]!);
    final last = range == null ? -1 : int.parse(range[2]!);
    final total = range == null ? null : int.tryParse(range[3]!);
    if (status != HttpStatus.partialContent || first != from || last > to) {
      (await response.detachSocket()).destroy();
      throw TransportFailure.httpNoRangeSupport(
        cause: status == HttpStatus.partialContent
            ? 'invalid range response: asked bytes=$from-$to, got '
                  '${response.headers.value(HttpHeaders.contentRangeHeader)}'
            : 'no 206: asked bytes=$from-$to, got $status',
      );
    }
    if (!read.answer.isCompleted) {
      final etag =
          response.headers.value('etag') ??
          response.headers.value('last-modified');
      read.answer.complete(
        OriginAnswer(uri: read.uri, total: total, validator: etag),
      );
    }
    final lastByte = last;
    var received = 0;
    try {
      await for (final chunk in response.timeout(idleTimeout)) {
        received += chunk.length;
        await _pace(read, chunk.length);
        if (read.cancelled) continue;
        read.out.add(chunk);
        if (read.out.isPaused) await read.waitResume();
      }
    } on TimeoutException {
      // A half-open connection never errors: no bytes for this long is an outage.
      _reset();
      throw TransportFailure.httpUnreachable(
        cause: 'origin sent nothing for ${_seconds(idleTimeout)}',
      );
    }
    if (received != lastByte - from + 1) {
      throw TransportFailure.httpUnreachable(
        cause:
            'origin sent $received of ${lastByte - from + 1} bytes of bytes=$from-$lastByte',
      );
    }
    read.next = read.single ? read.end + 1 : lastByte + 1;
    final seconds = math.max(watch.elapsedMicroseconds, 1) / 1e6;
    _speed = received / seconds;
    _lastPiece = received;
    return false;
  }

  /// A dropped whole response with more than this left is aborted (connection closed); less is read to its end
  /// and discarded, which keeps the connection.
  static const abortRemainder = 250 * 1024;

  /// Passes one whole response (status 200, or 206 when a range was asked) on to [read], to its end.
  Future<bool> _whole(_Read read, HttpClientResponse response) async {
    final status = response.statusCode;
    final wanted = read.range == null
        ? HttpStatus.ok
        : HttpStatus.partialContent;
    if (status != wanted) {
      await response.drain<void>();
      throw TransportFailure.httpUnreachable(
        cause: '${read.what} returned $status',
      );
    }
    final headers = response.headers;
    if (!read.answer.isCompleted) {
      read.answer.complete(
        OriginAnswer(
          uri: read.uri,
          total: null,
          validator: null,
          status: status,
          contentType: headers.contentType?.toString(),
          contentEncoding: headers.value(HttpHeaders.contentEncodingHeader),
          contentLength: response.contentLength < 0
              ? null
              : response.contentLength,
        ),
      );
    }
    var received = 0;
    try {
      await for (final chunk in response.timeout(idleTimeout)) {
        received += chunk.length;
        await _pace(read, chunk.length);
        if (read.cancelled) {
          // Dropped (a seek): with a lot still to come, leave the loop; cancelling the response closes this
          // connection and the next read opens a new one (under a second) instead of downloading unwanted bytes.
          final left = response.contentLength < 0
              ? 0
              : response.contentLength - received;
          if (left > abortRemainder) return false;
          continue;
        }
        read.out.add(chunk);
        if (read.out.isPaused) await read.waitResume();
      }
    } on TimeoutException {
      _reset();
      throw TransportFailure.httpUnreachable(
        cause: 'origin sent nothing for ${_seconds(idleTimeout)}',
      );
    }
    if (response.contentLength >= 0 && received != response.contentLength) {
      throw TransportFailure.httpUnreachable(
        cause: 'origin sent $received of ${response.contentLength} bytes',
      );
    }
    read.next = read.end + 1;
    return false;
  }

  /// A signed link that redirected once keeps pointing at its final server for the next reads.
  void _remember(_Read read, Uri location) {
    if (_resolved.length > 64) _resolved.remove(_resolved.keys.first);
    _resolved[read.uri.toString()] = location;
  }

  /// All origin bytes of the lane are paced to the cap: the lowest of the stream limit and the global one.
  Future<void> _pace(_Read read, int bytes) async {
    final cap = read.limit();
    if (cap <= 0) return;
    final now = _clock.elapsedMicroseconds;
    _paceFree = math.max(_paceFree, now) + bytes * 1000000 ~/ cap;
    if (_paceFree > now) {
      await Future<void>.delayed(Duration(microseconds: _paceFree - now));
    }
  }

  static String _seconds(Duration d) => d.inMilliseconds % 1000 == 0
      ? '${d.inSeconds} s'
      : '${d.inMilliseconds} ms';
}

/// The bytes of one read, collected (the probe, the tail prefetch).
Future<Uint8List> readAll(Stream<List<int>> chunks) async {
  final out = BytesBuilder(copy: false);
  await for (final chunk in chunks) {
    out.add(chunk);
  }
  return out.takeBytes();
}
