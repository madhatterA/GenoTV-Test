import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../open_timing.dart';
import 'range_parser.dart';
import 'sparse_source.dart';
import 'demand.dart';

const int rangeChunkSize = 256 * 1024;
const int rangeServeWindow = 4 * 1024 * 1024;
const Duration rangeWaitTimeout = Duration(minutes: 10);

class RangeServer {
  RangeServer._(this._server, this._logger)
    : _serverLogger = _logger?.scoped('transport.server'),
      _port = _server.port,
      _address = _server.address;

  HttpServer _server;
  int _port;
  InternetAddress _address;
  final AppLogger? _logger;
  final AppLogger? _serverLogger;
  StreamSubscription<HttpRequest>? _subscription;
  Future<void>? _rebindInFlight;
  bool _listening = true;
  final Map<String, _Registration> _streams = <String, _Registration>{};
  // Tokens unregistered a moment ago: mpv reconnects to one right after its player closes.
  final Map<String, DateTime> _recentlyClosed = <String, DateTime>{};
  static const Duration _lateReconnect = Duration(seconds: 5);
  final Set<Future<void>> _inFlight = <Future<void>>{};
  final Map<String, Set<void Function()>> _activeByToken =
      <String, Set<void Function()>>{};
  final DemandRegistry _demands = DemandRegistry();
  bool _closed = false;
  int _requestId = 0;

  static Future<HttpServer> _bindLoopback() async {
    try {
      return await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    } on SocketException {
      return HttpServer.bind(InternetAddress.loopbackIPv6, 0);
    }
  }

  static Future<RangeServer> start({AppLogger? logger}) async {
    final server = await _bindLoopback();
    final result = RangeServer._(server, logger);
    result._attach(server);
    result._serverLogger?.info(
      'transport.server bound',
      data: <String, Object?>{
        'kind': 'range',
        'previousPort': null,
        'port': server.port,
        'reason': 'initial',
      },
    );
    return result;
  }

  void _attach(HttpServer server) {
    _server = server;
    _port = server.port;
    _address = server.address;
    _listening = true;
    _subscription = server.listen(
      _handle,
      onError: (Object error, StackTrace stack) {
        if (!identical(_server, server) || _closed) return;
        _listening = false;
        _serverLogger?.warn(
          'transport.server socket error',
          error: error,
          stack: stack,
        );
      },
      onDone: () {
        if (!identical(_server, server) || _closed) return;
        _listening = false;
      },
    );
  }

  int get port => _port;
  InternetAddress get address => _address;

  /// Verifies the loopback listening socket still accepts connections and
  /// transparently rebinds a fresh socket when OS suspension closed it.
  Future<void> ensureListening({String reason = 'pre_open_rebind'}) {
    if (_closed) throw StateError('RangeServer is closed');
    return _rebindInFlight ??= _ensureListening(reason).whenComplete(
      () => _rebindInFlight = null,
    );
  }

  Future<void> _ensureListening(String reason) async {
    if (_closed) return;
    if (_listening && await _probeSocket(_address, _port)) {
      return;
    }
    final previousPort = _port;
    final oldSub = _subscription;
    final oldServer = _server;
    _subscription = null;
    try {
      await oldSub?.cancel();
    } on Object {
      // Old subscription may already be closed.
    }
    try {
      await oldServer.close(force: true);
    } on Object {
      // Old socket may already be reclaimed by OS.
    }
    if (_closed) return;
    final fresh = await _bindLoopback();
    if (_closed) {
      await fresh.close(force: true);
      return;
    }
    _attach(fresh);
    _serverLogger?.info(
      'transport.server rebound',
      data: <String, Object?>{
        'kind': 'range',
        'previousPort': previousPort,
        'port': fresh.port,
        'reason': reason,
      },
    );
  }

  static Future<bool> _probeSocket(InternetAddress address, int port) async {
    try {
      final socket = await Socket.connect(
        address,
        port,
        timeout: const Duration(milliseconds: 500),
      );
      socket.destroy();
      return true;
    } on Object {
      return false;
    }
  }

  /// Test helper simulating OS suspension closing the listening socket without
  /// calling [close].
  @visibleForTesting
  Future<void> closeSocketForTesting() => _server.close(force: true);

  Uri register(
    SparseSource source, {
    String? filename,
    String? contentType,
    OpenTiming? timing,
  }) {
    if (_closed) throw StateError('RangeServer is closed');
    final bytes = List<int>.generate(16, (_) => Random.secure().nextInt(256));
    final token = base64UrlEncode(bytes).replaceAll('=', '');
    final name = filename == null || filename.isEmpty ? 'stream' : filename;
    _streams[token] = _Registration(
      source,
      contentType ?? _guessType(name),
      timing,
    );
    return Uri(
      scheme: 'http',
      host: _address.address,
      port: _port,
      path: '/s/$token/$name',
    );
  }

  void unregister(Uri uri) {
    final token = _token(uri.pathSegments);
    if (token == null) return;
    if (_streams.remove(token) != null) {
      final now = DateTime.now();
      _recentlyClosed.removeWhere(
        (_, at) => now.difference(at) > _lateReconnect,
      );
      _recentlyClosed[token] = now;
    }
    final active = _activeByToken.remove(token);
    if (active != null) {
      for (final cancel in List<void Function()>.of(active)) {
        cancel();
      }
    }
  }

  Future<void> _handle(HttpRequest request) {
    final requestId = ++_requestId;
    final work = _serve(request, requestId);
    _inFlight.add(work);
    unawaited(
      work.then(
        (_) => _inFlight.remove(work),
        onError: (Object error, StackTrace stack) {
          _inFlight.remove(work);
          _logger?.error(
            'Transport request failed',
            error: {
              'request': requestId,
              'type': error.runtimeType.toString(),
              'reason': 'cleanup',
            },
          );
        },
      ),
    );
    return work;
  }

  Future<void> _serve(HttpRequest request, int requestId) async {
    // The source/cancellation error below remains responsible for reporting.
    unawaited(request.response.done.then((_) {}, onError: (Object _) {}));
    final token = _token(request.uri.pathSegments);
    final registration = token == null ? null : _streams[token];
    if (registration == null) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      final closedAt = token == null ? null : _recentlyClosed[token];
      if (closedAt != null &&
          DateTime.now().difference(closedAt) <= _lateReconnect) {
        _logger?.debug(
          'Late request for a closed transport stream',
          data: {'request': requestId},
        );
      } else {
        _logger?.warn(
          'Unknown transport stream token',
          error: {'request': requestId},
        );
      }
      return;
    }
    if (request.method != 'GET' && request.method != 'HEAD') {
      request.response.statusCode = HttpStatus.methodNotAllowed;
      request.response.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
      await request.response.close();
      return;
    }

    final source = registration.source;
    final size = source.totalBytes;
    if (size == null) {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      request.response.headers.set(HttpHeaders.retryAfterHeader, '1');
      await request.response.close();
      return;
    }
    final parsed = parseRange(
      request.headers.value(HttpHeaders.rangeHeader),
      size,
    );
    if (parsed.kind == RangeParseKind.unsatisfiable) {
      const failure = TransportFailure.rangeUnsatisfiable();
      _logger?.warn('Unsatisfiable transport range', error: failure);
      request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      request.response.headers.set('Content-Range', 'bytes */$size');
      await request.response.close();
      return;
    }
    final range = parsed.kind == RangeParseKind.valid
        ? parsed.range!
        : ByteRange(0, size - 1);
    final partial = parsed.kind == RangeParseKind.valid;
    final response = request.response;
    response.statusCode = partial ? HttpStatus.partialContent : HttpStatus.ok;
    response.headers
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.contentTypeHeader, registration.contentType)
      ..set(HttpHeaders.contentLengthHeader, range.length);
    if (partial) {
      response.headers.set(
        'Content-Range',
        'bytes ${range.start}-${range.endInclusive}/$size',
      );
    }
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }

    final tokenObject = _demands.register(range);
    final aborted = Completer<void>();
    void abortRequest() {
      if (!aborted.isCompleted) aborted.complete();
    }

    final activeForToken = _activeByToken.putIfAbsent(
      token!,
      () => <void Function()>{},
    );
    activeForToken.add(abortRequest);
    var sourceFailed = false;
    var sourceDemandReleased = false;
    try {
      // Start with one disk-read chunk; read() waits for subsequent chunks.
      // Keep the larger read stream so its cache reader tracks progress.
      for (var start = range.start; start <= range.endInclusive;) {
        if (aborted.isCompleted) throw const SparseSourceDisposed();
        final end = min(start + rangeServeWindow - 1, range.endInclusive);
        final window = ByteRange(start, end);
        await Future.any<void>([
          source
              .waitFor(ByteRange(start, min(start + rangeChunkSize - 1, end)))
              .timeout(rangeWaitTimeout)
              .onError((Object error, StackTrace stack) {
                sourceFailed = true;
                Error.throwWithStackTrace(error, stack);
              }),
          aborted.future,
        ]);
        if (aborted.isCompleted) throw const SparseSourceDisposed();
        final pulled = await _copyWindow(
          response,
          source.read(window).timeout(rangeWaitTimeout),
          () => sourceFailed = true,
          onFirstChunk: () => registration.timing?.markOnce(
            'first byte served to the player (range ${range.start}-)',
          ),
          aborted: aborted.future,
        );
        // A closed client socket cancels the source stream and write returns
        // early, so a short read means the client is gone.
        if (pulled < window.length) throw const _ClientDisconnected();
        start = end + 1;
      }
      _demands.release(tokenObject);
      sourceDemandReleased = true;
      source.releaseDemand(tokenObject);
      await response.close();
    } catch (error) {
      if (!sourceDemandReleased) {
        sourceDemandReleased = true;
        try {
          source.releaseDemand(tokenObject);
        } catch (_) {
          _demands.release(tokenObject);
          await _abort(response);
          rethrow;
        }
      }
      _demands.release(tokenObject);
      // A client that drops the connection mid-body (normal on seek) makes
      // the socket write fail; a disposed source ends the wait. Neither is a
      // failure; origin/disk errors (sourceFailed) and timeouts still are.
      final disconnected =
          error is _ClientDisconnected ||
          (!sourceFailed &&
              (error is HttpException || error is SocketException));
      if (disconnected || error is SparseSourceDisposed) {
        _logger?.info(
          disconnected
              ? 'Transport client disconnected mid-response'
              : 'Transport source disposed mid-response',
          data: <String, Object?>{
            'range': range.toString(),
            'request': requestId,
            'reason': error is SparseSourceSuperseded
                ? 'seek'
                : _closed
                ? 'shutdown'
                : !_streams.containsKey(token)
                ? 'unregistered'
                : disconnected
                ? 'client disconnected'
                : 'unknown',
          },
        );
        // The failed write also fails response.done; consume it here so it
        // cannot escape as an unhandled async error.
        unawaited(response.done.then((_) {}, onError: (Object _) {}));
        if (error is SparseSourceDisposed) await _abort(response);
        return;
      }
      // Exception messages, causes and URIs may contain stream credentials.
      _logger?.error(
        'Transport range response failed',
        error: {
          'request': requestId,
          'reason': error is TimeoutException
              ? 'timeout'
              : sourceFailed
              ? 'upstream'
              : 'unknown',
          'type': error.runtimeType.toString(),
          if (error is TransportFailure) 'code': error.code,
        },
      );
      await _abort(response);
    } finally {
      activeForToken.remove(abortRequest);
      if (activeForToken.isEmpty &&
          identical(_activeByToken[token], activeForToken)) {
        _activeByToken.remove(token);
      }
    }
  }

  // Drops the connection. Once the body has started, detachSocket throws and
  // close() fails on the short body (which also destroys the socket); that
  // failure is the abort itself, the cause is logged by the caller.
  Future<int> _copyWindow(
    HttpResponse response,
    Stream<List<int>> source,
    void Function() onSourceError, {
    void Function()? onFirstChunk,
    Future<void>? aborted,
  }) async {
    final chunks = StreamController<List<int>>();
    late StreamSubscription<List<int>> reader;
    Future<void>? cancellation;
    (Object, StackTrace)? sourceFailure, cleanupFailure, responseFailure;
    var cancelled = false;
    Future<void> cancelRead() => cancellation ??= () async {
      try {
        await reader.cancel().timeout(
          const Duration(milliseconds: 200),
          onTimeout: () {},
        );
      } catch (error, stack) {
        if (error is! SparseSourceDisposed) onSourceError();
        cleanupFailure = (error, stack);
      }
    }();

    var pulled = 0;
    reader = source.listen(
      (chunk) {
        if (pulled == 0) onFirstChunk?.call();
        pulled += chunk.length;
        if (!chunks.isClosed) chunks.add(chunk);
      },
      onError: (Object error, StackTrace stack) {
        if (error is! SparseSourceDisposed) onSourceError();
        sourceFailure ??= (error, stack);
        if (!chunks.isClosed) chunks.addError(error, stack);
      },
      onDone: () {
        if (!chunks.isClosed) unawaited(chunks.close());
      },
      cancelOnError: false,
    );
    chunks
      ..onPause = reader.pause
      ..onResume = reader.resume
      ..onCancel = cancelRead;
    var writeDone = false;
    final write = response.addStream(chunks.stream).whenComplete(() {
      writeDone = true;
    });
    try {
      if (aborted == null) {
        await write;
      } else {
        await Future.any<void>([
          write,
          aborted.then((_) {
            if (!writeDone) cancelled = true;
          }),
        ]);
      }
    } catch (error, stack) {
      responseFailure = (error, stack);
    } finally {
      await cancelRead();
      if (!chunks.isClosed) {
        await chunks.close().timeout(
          const Duration(milliseconds: 200),
          onTimeout: () {},
        );
      }
      if (!writeDone) {
        await write
            .then<void>((_) {}, onError: (Object _) {})
            .timeout(const Duration(milliseconds: 200), onTimeout: () {});
      }
    }
    if (cancelled) {
      sourceFailure ??= (const SparseSourceDisposed(), StackTrace.current);
    }
    // A normal disposal during cleanup must not replace a genuine read error.
    final failure =
        sourceFailure ??
        (cleanupFailure?.$1 is SparseSourceDisposed
            ? responseFailure ?? cleanupFailure
            : cleanupFailure ?? responseFailure);
    if (failure != null) Error.throwWithStackTrace(failure.$1, failure.$2);
    return pulled;
  }

  Future<void> _abort(HttpResponse response) async {
    try {
      await response
          .detachSocket(writeHeaders: false)
          .then((socket) => socket.destroy());
    } catch (_) {
      try {
        await response
            .close()
            .then((_) {}, onError: (Object _) {})
            .timeout(const Duration(milliseconds: 200), onTimeout: () {});
      } catch (_) {}
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _listening = false;
    for (final active in _activeByToken.values.toList()) {
      for (final cancel in List<void Function()>.of(active)) {
        cancel();
      }
    }
    _activeByToken.clear();
    await _subscription?.cancel();
    _subscription = null;
    await _server.close(force: true);
    await Future.wait(_inFlight, eagerError: false);
    _streams.clear();
  }

  String? _token(List<String> segments) =>
      segments.length >= 2 && segments.first == 's' ? segments[1] : null;

  static String _guessType(String filename) {
    final extension = filename.split('.').last.toLowerCase();
    const types = <String, String>{
      'mp4': 'video/mp4',
      'm4v': 'video/mp4',
      'mkv': 'video/x-matroska',
      'webm': 'video/webm',
      'mov': 'video/quicktime',
      'mp3': 'audio/mpeg',
      'm4a': 'audio/mp4',
    };
    return types[extension] ?? 'application/octet-stream';
  }
}

class _ClientDisconnected implements Exception {
  const _ClientDisconnected();
}

class _Registration {
  const _Registration(this.source, this.contentType, this.timing);
  final SparseSource source;
  final String contentType;
  final OpenTiming? timing;
}
