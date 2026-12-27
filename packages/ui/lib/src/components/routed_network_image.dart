import 'dart:async';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;
import 'dart:ui' as ui;

import 'package:core/core.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:http/http.dart' as http;

import '../navigation/input_timing.dart';

/// Routes TMDB artwork through the Cloudflare-fronted first-party `img` host.
/// Other image URLs retain the existing BackupRouter behavior.
///
/// All artwork loads share a [ResilientHttpScheduler.images] pre-timeout
/// concurrency bulkhead, [BoundedRetryPolicy.images] bounded retries, in-flight
/// coalescing, viewport/dispose cancellation via [RequestCancelToken], a 1h
/// [NegativeCache] for HTTP 404 responses, and [RouteTable] circuit-breaker
/// half-open recovery.
@immutable
class RoutedNetworkImage extends ImageProvider<RoutedNetworkImage> {
  const RoutedNetworkImage(this.url, {this.scale = 1, this.priority = 0});

  final String url;
  final double scale;
  final int priority;

  /// Computes a DPR-scaled pixel decode bound rounded up to a 50 px bucket so
  /// slightly varying card slots reuse one decoded cache entry (`S37`).
  static int? decodeDimension(double? logicalPx, double devicePixelRatio) {
    if (logicalPx == null || !logicalPx.isFinite || logicalPx <= 0) return null;
    if (!devicePixelRatio.isFinite || devicePixelRatio <= 0) return null;
    return (logicalPx * devicePixelRatio / 50).ceil() * 50;
  }

  /// Wraps a [RoutedNetworkImage] with [ResizeImage.resizeIfNeeded] when
  /// [decodeWidth] or [decodeHeight] is supplied so decoded bitmaps stay
  /// bounded to card/hero pixel dimensions (`S37`).
  static ImageProvider sized(
    String url, {
    int? decodeWidth,
    int? decodeHeight,
    double scale = 1,
    int priority = 0,
  }) => ResizeImage.resizeIfNeeded(
    decodeWidth,
    decodeHeight,
    RoutedNetworkImage(url, scale: scale, priority: priority),
  );

  /// Returns a DPR-resized [ImageProvider] wrapping this image when either
  /// dimension is specified, or `this` unchanged when both are null.
  ImageProvider resized({int? decodeWidth, int? decodeHeight}) =>
      ResizeImage.resizeIfNeeded(decodeWidth, decodeHeight, this);

  /// A poster grid must not open dozens of secure connections at once on a
  /// slow box; the rest wait for a free (kept-alive) one.
  static const int maxConnectionsPerHost = 8;
  static const Duration connectTimeout = Duration(seconds: 3);

  /// Initial HTTP `Range` chunk size (`48 KB`) to stay beneath Iran DPI
  /// single-flow stalls on Cloudflare (`~58–82 KB`).
  static const int rangeChunkSize = 48 * 1024;

  /// Fallback sub-range size (`32 KB`) when a `48 KB` chunk times out or stalls.
  static const int rangeFallbackChunkSize = 32 * 1024;

  static final RegExp _contentRangePattern = RegExp(
    r'^bytes\s+(\d+)-(\d+)/(\d+)$',
    caseSensitive: false,
  );

  static ({int start, int end, int total})? _parseContentRange(String? raw) {
    if (raw == null) return null;
    final match = _contentRangePattern.firstMatch(raw.trim());
    if (match == null) return null;
    final start = int.tryParse(match.group(1)!);
    final end = int.tryParse(match.group(2)!);
    final total = int.tryParse(match.group(3)!);
    if (start == null || end == null || total == null) return null;
    if (start < 0 || end < start || total <= 0 || end >= total) return null;
    return (start: start, end: end, total: total);
  }

  static bool _isChunkStallError(Object error) =>
      error is TimeoutException ||
      error is SocketException ||
      error is TlsException ||
      error is OSError ||
      error is HttpException ||
      error is http.ClientException;

  @visibleForTesting
  static HttpClient newClient() => HttpClient()
    ..connectionTimeout = connectTimeout
    ..maxConnectionsPerHost = maxConnectionsPerHost;

  @visibleForTesting
  static http.Client newNativeClient() => createNativeHttpClient(
    connectTimeout: connectTimeout,
    maxConnectionsPerHost: maxConnectionsPerHost,
  );

  static final HttpClient _client = newClient();
  static final http.Client _nativeClient = newNativeClient();
  static final BackupRouter _router = BackupRouter();
  static RouteTable _routes = RouteTable()..define(imgTarget, imageRoutes);
  static void Function(String, String)? _routeFailed;
  static ResilientHttpScheduler _scheduler = ResilientHttpScheduler.images(
    maxConcurrentPerHost: maxConnectionsPerHost,
  );
  static NegativeCache _negativeCache = NegativeCache(
    defaultTtl: const Duration(hours: 1),
  );

  @visibleForTesting
  static ResilientHttpScheduler get scheduler => _scheduler;

  @visibleForTesting
  static NegativeCache get negativeCache => _negativeCache;

  @visibleForTesting
  static void useScheduler(ResilientHttpScheduler scheduler) {
    _scheduler = scheduler;
  }

  @visibleForTesting
  static void useNegativeCache(NegativeCache cache) {
    _negativeCache = cache;
  }

  @visibleForTesting
  static void resetResilienceForTesting({
    ResilientHttpScheduler? scheduler,
    NegativeCache? negativeCache,
  }) {
    _scheduler =
        scheduler ??
        ResilientHttpScheduler.images(
          maxConcurrentPerHost: maxConnectionsPerHost,
        );
    _negativeCache =
        negativeCache ?? NegativeCache(defaultTtl: const Duration(hours: 1));
    fetchTimeout = BoundedRetryPolicy.images.attemptTimeout;
  }

  static void useRoutes(
    RouteTable routes, {
    void Function(String, String)? onFailed,
  }) {
    _routes = routes;
    _routeFailed = onFailed;
  }

  static String? _picturePath(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.host != 'img.genotv.net' ||
        uri.hasQuery ||
        uri.hasFragment) {
      return null;
    }
    return _tmdbPicture.hasMatch(uri.path) ? uri.path : null;
  }

  static BoundedRetryPolicy _effectivePolicy(
    ResilientHttpScheduler activeScheduler,
    BoundedRetryPolicy? explicit,
  ) {
    if (explicit != null) return explicit;
    final base = activeScheduler.policy;
    if (fetchTimeout == base.attemptTimeout) return base;
    final wall = fetchTimeout > base.wallTimeout
        ? fetchTimeout
        : base.wallTimeout;
    return BoundedRetryPolicy(
      maxRetries: base.maxRetries,
      attemptTimeout: fetchTimeout,
      wallTimeout: wall,
      baseDelay: base.baseDelay,
      backoffMultiplier: base.backoffMultiplier,
      maxConcurrentRetriesPerHost: base.maxConcurrentRetriesPerHost,
    );
  }

  static Future<_RangeOutcome> _fetchRangeAttempt(
    HttpClient client,
    Uri uri, {
    required int start,
    required int end,
    required bool sendRange,
    required RequestCancelToken attemptCancel,
    required bool requireImageContentType,
    required NegativeCache negativeCache,
    required String negativeCacheKey,
    void Function(({int start, int end, int total}) range)? onPartialHeaders,
  }) async {
    if (attemptCancel.isCancelled) {
      throw const RequestCancelledException();
    }
    HttpClientRequest? request;
    StreamIterator<List<int>>? body;
    var abandoned = false;
    final unregister = attemptCancel.onCancel(() {
      abandoned = true;
      request?.abort();
      final reading = body;
      if (reading != null) {
        unawaited(
          reading.cancel().catchError((Object error) {
            _log?.debug(
              'Artwork body cancellation failed',
              data: error.runtimeType.toString(),
            );
          }),
        );
      }
    });
    try {
      final opened = await client.getUrl(uri);
      request = opened;
      if (sendRange) {
        opened.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
        opened.headers.set(HttpHeaders.connectionHeader, 'close');
        // Independent socket per chunk so Iran DPI cannot sum cumulative bytes
        // across a keep-alive TCP flow.
        opened.persistentConnection = false;
      }
      if (abandoned || attemptCancel.isCancelled) {
        opened.abort();
        throw const RequestCancelledException();
      }
      final response = await opened.close();
      if (abandoned || attemptCancel.isCancelled) {
        unawaited(response.listen(null).cancel().catchError((Object _) {}));
        throw const RequestCancelledException();
      }
      final status = response.statusCode;
      if (sendRange && status == HttpStatus.requestedRangeNotSatisfiable) {
        await response.drain<void>();
        return const _RangeOutcome.unsatisfiable();
      }
      if (status != HttpStatus.ok &&
          !(sendRange && status == HttpStatus.partialContent)) {
        final retryAfter = parseRetryAfter(
          response.headers.value(HttpHeaders.retryAfterHeader),
        );
        await response.drain<void>();
        if (status == HttpStatus.notFound) {
          negativeCache.mark(negativeCacheKey);
        }
        throw HttpStatusException(
          status,
          retryAfter: retryAfter,
          uri: uri,
          message: 'HTTP $status',
        );
      }
      if (requireImageContentType &&
          response.headers.contentType?.primaryType != 'image') {
        await response.drain<void>();
        throw const HttpException('Invalid image response');
      }
      ({int start, int end, int total})? rangeInfo;
      if (status == HttpStatus.partialContent) {
        rangeInfo = _parseContentRange(
          response.headers.value(HttpHeaders.contentRangeHeader),
        );
        if (rangeInfo == null) {
          await response.drain<void>();
          throw const HttpException('Invalid Content-Range header');
        }
        if (rangeInfo.start != start) {
          await response.drain<void>();
          throw HttpException(
            'Unexpected Content-Range start ${rangeInfo.start} (expected $start)',
          );
        }
        onPartialHeaders?.call(rangeInfo);
      }
      // abort() only affects the request before headers arrive. Cancel the
      // response subscription too so a stalled body frees its slot.
      final chunks = StreamIterator<List<int>>(response);
      body = chunks;
      if (abandoned || attemptCancel.isCancelled) {
        await chunks.cancel();
        throw const RequestCancelledException();
      }
      final bytes = BytesBuilder(copy: false);
      while (await chunks.moveNext()) {
        if (abandoned || attemptCancel.isCancelled) {
          await chunks.cancel();
          throw const RequestCancelledException();
        }
        bytes.add(chunks.current);
      }
      if (abandoned || attemptCancel.isCancelled) {
        throw const RequestCancelledException();
      }
      final data = bytes.takeBytes();
      if (data.isEmpty) {
        throw const HttpException('Empty image response');
      }
      if (rangeInfo != null) {
        final expectedLen = rangeInfo.end - rangeInfo.start + 1;
        if (data.length != expectedLen) {
          throw HttpException(
            'Truncated range response: got ${data.length} of $expectedLen bytes',
          );
        }
        return _RangeOutcome.partial(
          data,
          start: rangeInfo.start,
          end: rangeInfo.end,
          total: rangeInfo.total,
        );
      }
      return _RangeOutcome.full(data);
    } finally {
      unregister();
    }
  }

  static Future<_RangeOutcome> _fetchRangeAttemptHttp(
    http.Client client,
    Uri uri, {
    required int start,
    required int end,
    required bool sendRange,
    required RequestCancelToken attemptCancel,
    required bool requireImageContentType,
    required NegativeCache negativeCache,
    required String negativeCacheKey,
    void Function(({int start, int end, int total}) range)? onPartialHeaders,
  }) async {
    if (attemptCancel.isCancelled) {
      throw const RequestCancelledException();
    }
    final abort = Completer<void>();
    StreamIterator<List<int>>? body;
    var abandoned = false;
    final unregister = attemptCancel.onCancel(() {
      abandoned = true;
      if (!abort.isCompleted) abort.complete();
      final reading = body;
      if (reading != null) {
        unawaited(
          reading.cancel().catchError((Object error) {
            _log?.debug(
              'Artwork body cancellation failed',
              data: error.runtimeType.toString(),
            );
          }),
        );
      }
    });
    try {
      final opened = http.AbortableRequest('GET', uri, abortTrigger: abort.future);
      if (sendRange) {
        opened.headers[HttpHeaders.rangeHeader] = 'bytes=$start-$end';
        opened.headers[HttpHeaders.connectionHeader] = 'close';
        // Independent socket per chunk so Iran DPI cannot sum cumulative bytes
        // across a keep-alive TCP flow.
        opened.persistentConnection = false;
      }
      if (abandoned || attemptCancel.isCancelled) {
        if (!abort.isCompleted) abort.complete();
        throw const RequestCancelledException();
      }
      final response = await client.send(opened);
      if (abandoned || attemptCancel.isCancelled) {
        unawaited(
          response.stream.listen(null).cancel().catchError((Object _) {}),
        );
        throw const RequestCancelledException();
      }
      final status = response.statusCode;
      if (sendRange && status == HttpStatus.requestedRangeNotSatisfiable) {
        await response.stream.listen(null).cancel();
        return const _RangeOutcome.unsatisfiable();
      }
      if (status != HttpStatus.ok &&
          !(sendRange && status == HttpStatus.partialContent)) {
        final retryAfter = parseRetryAfter(
          response.headers[HttpHeaders.retryAfterHeader],
        );
        await response.stream.listen(null).cancel();
        if (status == HttpStatus.notFound) {
          negativeCache.mark(negativeCacheKey);
        }
        throw HttpStatusException(
          status,
          retryAfter: retryAfter,
          uri: uri,
          message: 'HTTP $status',
        );
      }
      final contentType = response.headers[HttpHeaders.contentTypeHeader];
      final primaryType = contentType == null
          ? null
          : ContentType.parse(contentType).primaryType;
      if (requireImageContentType && primaryType != 'image') {
        await response.stream.listen(null).cancel();
        throw const HttpException('Invalid image response');
      }
      ({int start, int end, int total})? rangeInfo;
      if (status == HttpStatus.partialContent) {
        rangeInfo = _parseContentRange(
          response.headers[HttpHeaders.contentRangeHeader],
        );
        if (rangeInfo == null) {
          await response.stream.listen(null).cancel();
          throw const HttpException('Invalid Content-Range header');
        }
        if (rangeInfo.start != start) {
          await response.stream.listen(null).cancel();
          throw HttpException(
            'Unexpected Content-Range start ${rangeInfo.start} (expected $start)',
          );
        }
        onPartialHeaders?.call(rangeInfo);
      }
      final chunks = StreamIterator<List<int>>(response.stream);
      body = chunks;
      if (abandoned || attemptCancel.isCancelled) {
        await chunks.cancel();
        throw const RequestCancelledException();
      }
      final bytes = BytesBuilder(copy: false);
      while (await chunks.moveNext()) {
        if (abandoned || attemptCancel.isCancelled) {
          await chunks.cancel();
          throw const RequestCancelledException();
        }
        bytes.add(chunks.current);
      }
      if (abandoned || attemptCancel.isCancelled) {
        throw const RequestCancelledException();
      }
      final data = bytes.takeBytes();
      if (data.isEmpty) {
        throw const HttpException('Empty image response');
      }
      if (rangeInfo != null) {
        final expectedLen = rangeInfo.end - rangeInfo.start + 1;
        if (data.length != expectedLen) {
          throw HttpException(
            'Truncated range response: got ${data.length} of $expectedLen bytes',
          );
        }
        return _RangeOutcome.partial(
          data,
          start: rangeInfo.start,
          end: rangeInfo.end,
          total: rangeInfo.total,
        );
      }
      return _RangeOutcome.full(data);
    } finally {
      unregister();
    }
  }

  static Future<List<int>> _fetchRangeChunk(
    _RangeAttemptFn attempt,
    Uri uri, {
    required String host,
    required int start,
    required int end,
    required ResilientHttpScheduler scheduler,
    required BoundedRetryPolicy policy,
    required RequestCancelToken? cancel,
    required int priority,
    required NegativeCache negativeCache,
    required String negativeCacheKey,
  }) async {
    final chunkLen = end - start + 1;
    final canSplit = chunkLen > rangeFallbackChunkSize;
    Future<List<int>> runSlice(
      int s,
      int e, {
      bool Function(Object error)? isRetryable,
    }) async {
      final outcome = await scheduler.run<_RangeOutcome>(
        host: host,
        coalesceKey: '$uri#range=$s-$e',
        priority: priority,
        cancel: cancel,
        policy: policy,
        isRetryable: isRetryable,
        task: (attemptCancel) => attempt(
          uri,
          start: s,
          end: e,
          sendRange: true,
          attemptCancel: attemptCancel,
          requireImageContentType: true,
          negativeCache: negativeCache,
          negativeCacheKey: negativeCacheKey,
        ),
      );
      if (outcome.fullBytes != null) {
        final full = outcome.fullBytes!;
        if (full.length > e) return full.sublist(s, e + 1);
        throw const HttpException('Short non-ranged response for chunk');
      }
      if (outcome.unsatisfiable || outcome.partialBytes == null) {
        throw HttpException('Range $s-$e not satisfiable');
      }
      return outcome.partialBytes!;
    }

    try {
      return await runSlice(
        start,
        end,
        isRetryable: canSplit
            ? (error) => _isChunkStallError(error)
                  ? false
                  : BoundedRetryPolicy.isTransientError(error)
            : null,
      );
    } on RequestCancelledException {
      rethrow;
    } on Object catch (error) {
      if (!canSplit || !_isChunkStallError(error)) rethrow;
      if (cancel?.isCancelled == true) throw const RequestCancelledException();
      final subRanges = <(int, int)>[];
      for (
        var offset = start;
        offset <= end;
        offset += rangeFallbackChunkSize
      ) {
        final subEnd = (offset + rangeFallbackChunkSize - 1).clamp(offset, end);
        subRanges.add((offset, subEnd));
      }
      final parts = await Future.wait([
        for (final (s, e) in subRanges) runSlice(s, e),
      ]);
      final builder = BytesBuilder(copy: false);
      for (final part in parts) {
        builder.add(part);
      }
      final assembled = builder.takeBytes();
      if (assembled.length != chunkLen) {
        throw HttpException(
          'Incomplete split chunk: got ${assembled.length} of $chunkLen bytes',
        );
      }
      return assembled;
    }
  }

  /// Fetches a TMDB artwork path using a platform-native [http.Client]
  /// (`cupertino_http` / `cronet_http` / [IOClient]), preserving 48 KB HTTP
  /// `Range` chunking and 32 KB stall fallback.
  static Future<List<int>> fetchTmdbWithClient(
    http.Client client,
    String path, {
    RouteTable? table,
    ResilientHttpScheduler? scheduler,
    BoundedRetryPolicy? policy,
    RequestCancelToken? cancel,
    int priority = 0,
    NegativeCache? negativeCache,
  }) => _fetchTmdbWithAttempt(
    (
      uri, {
      required start,
      required end,
      required sendRange,
      required attemptCancel,
      required requireImageContentType,
      required negativeCache,
      required negativeCacheKey,
      onPartialHeaders,
    }) => _fetchRangeAttemptHttp(
      client,
      uri,
      start: start,
      end: end,
      sendRange: sendRange,
      attemptCancel: attemptCancel,
      requireImageContentType: requireImageContentType,
      negativeCache: negativeCache,
      negativeCacheKey: negativeCacheKey,
      onPartialHeaders: onPartialHeaders,
    ),
    path,
    table: table,
    scheduler: scheduler,
    policy: policy,
    cancel: cancel,
    priority: priority,
    negativeCache: negativeCache,
  );

  static Future<List<int>> fetchTmdb(
    HttpClient client,
    String path, {
    RouteTable? table,
    ResilientHttpScheduler? scheduler,
    BoundedRetryPolicy? policy,
    RequestCancelToken? cancel,
    int priority = 0,
    NegativeCache? negativeCache,
  }) => _fetchTmdbWithAttempt(
    (
      uri, {
      required start,
      required end,
      required sendRange,
      required attemptCancel,
      required requireImageContentType,
      required negativeCache,
      required negativeCacheKey,
      onPartialHeaders,
    }) => _fetchRangeAttempt(
      client,
      uri,
      start: start,
      end: end,
      sendRange: sendRange,
      attemptCancel: attemptCancel,
      requireImageContentType: requireImageContentType,
      negativeCache: negativeCache,
      negativeCacheKey: negativeCacheKey,
      onPartialHeaders: onPartialHeaders,
    ),
    path,
    table: table,
    scheduler: scheduler,
    policy: policy,
    cancel: cancel,
    priority: priority,
    negativeCache: negativeCache,
  );

  static Future<List<int>> _fetchTmdbWithAttempt(
    _RangeAttemptFn attempt,
    String path, {
    RouteTable? table,
    ResilientHttpScheduler? scheduler,
    BoundedRetryPolicy? policy,
    RequestCancelToken? cancel,
    int priority = 0,
    NegativeCache? negativeCache,
  }) async {
    if (cancel?.isCancelled == true) {
      throw const RequestCancelledException();
    }
    final negCache = negativeCache ?? _negativeCache;
    if (negCache.contains(path)) {
      throw HttpStatusException(
        HttpStatus.notFound,
        uri: Uri.parse('https://img.genotv.net$path'),
        message: 'Artwork negatively cached as 404',
      );
    }
    final routes = table ?? _routes;
    final activeScheduler = scheduler ?? _scheduler;
    final effectivePolicy = _effectivePolicy(activeScheduler, policy);
    final acquired = routes.acquireRoutes(imgTarget, defaults: imageRoutes);
    final halfOpenProbeRoute = acquired.halfOpenProbeRoute;
    var probeSettled = false;
    Object? last;
    try {
      for (final route in acquired.routes) {
        if (cancel?.isCancelled == true) {
          throw const RequestCancelledException();
        }
        final uri = imageRouteUri(route, path);
        final host = uri.authority.isEmpty ? route : uri.authority;
        final watch = Stopwatch()..start();
        try {
          ({int start, int end, int total})? lastPartialHeader;
          _RangeOutcome first;
          try {
            first = await activeScheduler.run<_RangeOutcome>(
              host: host,
              coalesceKey: '$uri#head',
              priority: priority,
              cancel: cancel,
              policy: effectivePolicy,
              isRetryable: (error) =>
                  lastPartialHeader != null && _isChunkStallError(error)
                  ? false
                  : BoundedRetryPolicy.isTransientError(error),
              task: (attemptCancel) async {
                final outcome = await attempt(
                  uri,
                  start: 0,
                  end: rangeChunkSize - 1,
                  sendRange: true,
                  attemptCancel: attemptCancel,
                  requireImageContentType: true,
                  negativeCache: negCache,
                  negativeCacheKey: path,
                  onPartialHeaders: (info) => lastPartialHeader = info,
                );
                if (outcome.unsatisfiable) {
                  return attempt(
                    uri,
                    start: 0,
                    end: 0,
                    sendRange: false,
                    attemptCancel: attemptCancel,
                    requireImageContentType: true,
                    negativeCache: negCache,
                    negativeCacheKey: path,
                  );
                }
                return outcome;
              },
            );
          } on RequestCancelledException {
            rethrow;
          } on Object catch (error) {
            final header = lastPartialHeader;
            if (header == null ||
                header.end + 1 <= rangeFallbackChunkSize ||
                !_isChunkStallError(error)) {
              rethrow;
            }
            // Even the initial 48 KB chunk stalled after sending 206 headers;
            // fall back to 32 KB sub-chunks for the whole image.
            final total = header.total;
            final ranges = <(int, int)>[];
            for (
              var offset = 0;
              offset < total;
              offset += rangeFallbackChunkSize
            ) {
              final end = (offset + rangeFallbackChunkSize - 1).clamp(
                offset,
                total - 1,
              );
              ranges.add((offset, end));
            }
            final parts = await Future.wait([
              for (final (s, e) in ranges)
                _fetchRangeChunk(
                  attempt,
                  uri,
                  host: host,
                  start: s,
                  end: e,
                  scheduler: activeScheduler,
                  policy: effectivePolicy,
                  cancel: cancel,
                  priority: priority,
                  negativeCache: negCache,
                  negativeCacheKey: path,
                ),
            ]);
            final builder = BytesBuilder(copy: false);
            for (final part in parts) {
              builder.add(part);
            }
            final assembled = builder.takeBytes();
            if (assembled.length != total) {
              throw HttpException(
                'Incomplete ranged image response: got ${assembled.length} of $total bytes',
              );
            }
            if (route == halfOpenProbeRoute) probeSettled = true;
            routes.confirm(imgTarget, route, ms: watch.elapsedMilliseconds);
            return assembled;
          }

          final List<int> bytes;
          if (first.fullBytes != null) {
            bytes = first.fullBytes!;
          } else if (first.partialBytes != null &&
              first.end != null &&
              first.total != null) {
            final total = first.total!;
            if (first.end! + 1 >= total) {
              bytes = first.partialBytes!;
            } else {
              final remaining = <(int, int)>[];
              for (
                var offset = first.end! + 1;
                offset < total;
                offset += rangeChunkSize
              ) {
                final end = (offset + rangeChunkSize - 1).clamp(
                  offset,
                  total - 1,
                );
                remaining.add((offset, end));
              }
              final tail = await Future.wait([
                for (final (s, e) in remaining)
                  _fetchRangeChunk(
                    attempt,
                    uri,
                    host: host,
                    start: s,
                    end: e,
                    scheduler: activeScheduler,
                    policy: effectivePolicy,
                    cancel: cancel,
                    priority: priority,
                    negativeCache: negCache,
                    negativeCacheKey: path,
                  ),
              ]);
              final builder = BytesBuilder(copy: false)
                ..add(first.partialBytes!);
              for (final part in tail) {
                builder.add(part);
              }
              final assembled = builder.takeBytes();
              if (assembled.length != total) {
                throw HttpException(
                  'Incomplete ranged image response: got ${assembled.length} of $total bytes',
                );
              }
              bytes = assembled;
            }
          } else {
            throw const HttpException('Empty image response');
          }
          if (route == halfOpenProbeRoute) probeSettled = true;
          routes.confirm(imgTarget, route, ms: watch.elapsedMilliseconds);
          return bytes;
        } on RequestCancelledException {
          rethrow;
        } on HttpStatusException catch (error) {
          if (error.statusCode == HttpStatus.notFound) {
            negCache.mark(path);
            rethrow;
          }
          if (route == halfOpenProbeRoute) probeSettled = true;
          _log?.debug(
            'Artwork route failed',
            data: {
              'ms': watch.elapsedMilliseconds,
              'type': error.runtimeType.toString(),
              'status': error.statusCode,
            },
          );
          if (table != null || _routeFailed == null) {
            routes.markFailed(imgTarget, route);
          } else {
            _routeFailed!(imgTarget, route);
          }
          last = error;
        } on Object catch (error) {
          if (cancel?.isCancelled == true) {
            throw const RequestCancelledException();
          }
          if (route == halfOpenProbeRoute) probeSettled = true;
          _log?.debug(
            'Artwork route failed',
            data: {
              'ms': watch.elapsedMilliseconds,
              'type': error.runtimeType.toString(),
            },
          );
          if (table != null || _routeFailed == null) {
            routes.markFailed(imgTarget, route);
          } else {
            _routeFailed!(imgTarget, route);
          }
          last = error;
        }
      }
    } finally {
      if (halfOpenProbeRoute != null && !probeSettled) {
        routes.releaseHalfOpenProbe(imgTarget, halfOpenProbeRoute);
      }
    }
    throw last ?? StateError('No image routes');
  }

  /// Largest size the on-disk copy of the pictures may reach; the app sets
  /// it per device through [useDiskCache].
  static int diskCacheMaxBytes = 200 * 1024 * 1024;

  static Directory? _disk;
  static AppLogger? _log;

  /// Bytes in the folder, known after the first full trim and then kept up to
  /// date by every write, so a later trim lists nothing while under the limit.
  static int? _diskBytes;
  static int _tempCounter = 0;

  /// Keeps every downloaded picture as a file in [directory] (the app's
  /// cache directory) so scrolling back, or the next launch, never fetches it
  /// again. The oldest files (by modified time) go first once the folder
  /// passes [maxBytes] (default 200 MB). Null turns the disk copy off. Only
  /// sets the folder: the first trim walks every saved picture, so the app
  /// starts it with [pruneDiskCache] after its first frame.
  static void useDiskCache(
    Directory? directory, {
    AppLogger? logger,
    int? maxBytes,
  }) {
    _disk = directory;
    _log = logger;
    _diskBytes = null;
    if (maxBytes != null) diskCacheMaxBytes = maxBytes;
  }

  /// Bytes the saved pictures take on disk.
  static Future<int> diskBytes() async {
    final dir = _disk;
    if (dir == null || !await dir.exists()) return 0;
    var total = 0;
    await for (final e in dir.list()) {
      if (e is File) total += await e.length();
    }
    return _diskBytes = total;
  }

  /// Deletes every saved picture and returns the bytes freed.
  static Future<int> clearDisk() async {
    final dir = _disk;
    if (dir == null || !await dir.exists()) return 0;
    var freed = 0;
    await for (final e in dir.list()) {
      if (e is! File) continue;
      freed += await e.length();
      await e.delete();
    }
    _diskBytes = 0;
    return freed;
  }

  /// Trims the picture folder set by [useDiskCache] to [diskCacheMaxBytes],
  /// oldest first. Once the size is known and under the limit this lists nothing.
  static Future<void> pruneDiskCache() {
    final dir = _disk;
    if (dir == null ||
        (_diskBytes != null && _diskBytes! <= diskCacheMaxBytes)) {
      return Future<void>.value();
    }
    return _prune(dir);
  }

  /// The saved copy's name: a TMDB picture is named by its `/t/p/<size>/<file>`
  /// path, so it is found whichever host or route delivered it; any other
  /// picture by its full address. (Files named the old way age out.)
  static final _tmdbPicture = RegExp(r'/t/p/[^/]+/[^/?#]+$');

  static File? _fileFor(String url) {
    if (_disk == null) return null;
    final key =
        _picturePath(url) ??
        _tmdbPicture.firstMatch(Uri.tryParse(url)?.path ?? '')?.group(0) ??
        url;
    return File('${_disk!.path}/${sha1.convert(key.codeUnits)}');
  }

  static Future<void> _prune(Directory dir) async {
    try {
      final files = <(File, FileStat)>[];
      var total = 0;
      await for (final e in dir.list()) {
        if (e is! File) continue;
        final stat = await e.stat();
        files.add((e, stat));
        total += stat.size;
      }
      files.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
      for (final (file, stat) in files) {
        if (total <= diskCacheMaxBytes) break;
        await file.delete();
        total -= stat.size;
      }
      if (dir.path == _disk?.path) _diskBytes = total;
    } on Object catch (error, stack) {
      _log?.warn('Artwork disk cache prune failed', error: error, stack: stack);
    }
  }

  static Future<Uint8List?> _readDisk(String url) async {
    final file = _fileFor(url);
    if (file == null) return null;
    try {
      if (!await file.exists()) return null;
      final bytes = await file.readAsBytes();
      unawaited(
        file
            .setLastModified(DateTime.now())
            .then<void>(
              (_) {},
              onError: (Object error) {
                _log?.debug(
                  'Artwork disk mtime touch failed: $url',
                  data: error.runtimeType.toString(),
                );
              },
            ),
      );
      return bytes.isEmpty ? null : bytes;
    } on Object catch (error, stack) {
      _log?.warn('Artwork disk read failed: $url', error: error, stack: stack);
      return null;
    }
  }

  static Future<void> _writeDisk(String url, Uint8List bytes) async {
    final file = _fileFor(url);
    if (file == null) return;
    try {
      final previous = await file.exists() ? await file.length() : 0;
      // A unique temp name: two writers of one picture must not share a file.
      final temp = File('${file.path}.${_tempCounter++}.tmp');
      await temp.writeAsBytes(bytes, flush: true);
      await temp.rename(file.path);
      final known = _diskBytes;
      if (known != null) {
        _diskBytes = known + bytes.length - previous;
        if (_diskBytes! > diskCacheMaxBytes) unawaited(_prune(_disk!));
      }
    } on Object catch (error, stack) {
      _log?.warn('Artwork disk write failed: $url', error: error, stack: stack);
    }
  }

  @override
  Future<RoutedNetworkImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<RoutedNetworkImage>(this);

  @override
  ImageStreamCompleter loadImage(
    RoutedNetworkImage key,
    ImageDecoderCallback decode,
  ) {
    final cancel = RequestCancelToken();
    var completed = false;
    final completer = _CancellableImageStreamCompleter(
      codec: _load(decode, cancel: cancel).whenComplete(() {
        completed = true;
      }),
      scale: scale,
      cancel: cancel,
      debugLabel: url,
    );
    completer.addOnLastListenerRemovedCallback(() {
      if (!completed) {
        cancel.cancel();
        PaintingBinding.instance.imageCache.evict(key, includeLive: true);
      }
    });
    return completer;
  }

  /// Longest one try (headers and body) may take, and how many tries a picture gets.
  @visibleForTesting
  static Duration fetchTimeout = BoundedRetryPolicy.images.attemptTimeout;
  static const int fetchAttempts = BoundedRetryPolicy.hardMaxRetries + 1;

  Future<List<int>> _fetchNonTmdb(RequestCancelToken cancel) async {
    if (cancel.isCancelled) throw const RequestCancelledException();
    final uri = Uri.parse(url);
    if (_negativeCache.contains(url)) {
      throw HttpStatusException(
        HttpStatus.notFound,
        uri: uri,
        message: 'Artwork negatively cached as 404',
      );
    }
    final effectivePolicy = _effectivePolicy(_scheduler, null);
    return _scheduler.run<List<int>>(
      host: uri.authority.isEmpty ? url : uri.authority,
      coalesceKey: url,
      priority: priority,
      cancel: cancel,
      policy: effectivePolicy,
      task: (attemptCancel) async {
        final used = _client;
        StreamIterator<List<int>>? body;
        var abandoned = false;
        final unregister = attemptCancel.onCancel(() {
          abandoned = true;
          final reading = body;
          if (reading != null) {
            unawaited(
              reading.cancel().catchError((Object error) {
                _log?.debug(
                  'Artwork body cancellation failed',
                  data: error.runtimeType.toString(),
                );
              }),
            );
          }
        });
        try {
          final response = await _router.send(
            used,
            'GET',
            uri,
            const {},
            cancel: attemptCancel,
          );
          if (abandoned || attemptCancel.isCancelled) {
            unawaited(response.listen(null).cancel().catchError((Object _) {}));
            throw const RequestCancelledException();
          }
          if (response.statusCode != HttpStatus.ok) {
            final retryAfter = parseRetryAfter(
              response.headers.value(HttpHeaders.retryAfterHeader),
            );
            await response.drain<void>();
            if (response.statusCode == HttpStatus.notFound) {
              _negativeCache.mark(url);
            }
            throw HttpStatusException(
              response.statusCode,
              retryAfter: retryAfter,
              uri: uri,
              message: 'HTTP ${response.statusCode}',
            );
          }
          final chunks = StreamIterator<List<int>>(response);
          body = chunks;
          if (abandoned || attemptCancel.isCancelled) {
            await chunks.cancel();
            throw const RequestCancelledException();
          }
          final bytes = BytesBuilder(copy: false);
          while (await chunks.moveNext()) {
            if (abandoned || attemptCancel.isCancelled) {
              await chunks.cancel();
              throw const RequestCancelledException();
            }
            bytes.add(chunks.current);
          }
          if (abandoned || attemptCancel.isCancelled) {
            throw const RequestCancelledException();
          }
          if (bytes.isEmpty) {
            throw const HttpException('Empty image response');
          }
          return bytes.takeBytes();
        } finally {
          unregister();
        }
      },
    );
  }

  Future<ui.Codec> _load(
    ImageDecoderCallback decode, {
    required RequestCancelToken cancel,
  }) async {
    if (cancel.isCancelled) throw const RequestCancelledException();
    final cached = await _readDisk(url);
    if (cancel.isCancelled) throw const RequestCancelledException();
    if (cached != null) {
      return decode(await ui.ImmutableBuffer.fromUint8List(cached));
    }
    final requested = Stopwatch()..start();
    final picture = _picturePath(url);
    final List<int> bytes;
    try {
      bytes = picture != null
          ? await fetchTmdbWithClient(
              _nativeClient,
              picture,
              cancel: cancel,
              priority: priority,
            )
          : await _fetchNonTmdb(cancel);
    } on HttpStatusException catch (error) {
      throw NetworkImageLoadException(
        statusCode: error.statusCode,
        uri: error.uri ?? Uri.parse(url),
      );
    }
    if (cancel.isCancelled) throw const RequestCancelledException();
    if (bytes.isEmpty) {
      throw StateError('Empty artwork response: $url');
    }
    InputTiming.posterDone(requested.elapsedMilliseconds, bytes: bytes.length);
    final data = Uint8List.fromList(bytes);
    final codec = await decode(await ui.ImmutableBuffer.fromUint8List(data));
    unawaited(_writeDisk(url, data));
    return codec;
  }

  @override
  bool operator ==(Object other) =>
      other is RoutedNetworkImage && other.url == url && other.scale == scale;

  @override
  int get hashCode => Object.hash(url, scale);

  @override
  String toString() => 'RoutedNetworkImage("$url", scale: $scale)';
}

typedef _RangeAttemptFn =
    Future<_RangeOutcome> Function(
      Uri uri, {
      required int start,
      required int end,
      required bool sendRange,
      required RequestCancelToken attemptCancel,
      required bool requireImageContentType,
      required NegativeCache negativeCache,
      required String negativeCacheKey,
      void Function(({int start, int end, int total}) range)? onPartialHeaders,
    });

final class _RangeOutcome {
  const _RangeOutcome._({
    this.fullBytes,
    this.partialBytes,
    this.start,
    this.end,
    this.total,
    this.unsatisfiable = false,
  });

  const _RangeOutcome.full(List<int> bytes) : this._(fullBytes: bytes);

  const _RangeOutcome.partial(
    List<int> bytes, {
    required int start,
    required int end,
    required int total,
  }) : this._(partialBytes: bytes, start: start, end: end, total: total);

  const _RangeOutcome.unsatisfiable() : this._(unsatisfiable: true);

  final List<int>? fullBytes;
  final List<int>? partialBytes;
  final int? start;
  final int? end;
  final int? total;
  final bool unsatisfiable;
}

final class _CancellableImageStreamCompleter
    extends MultiFrameImageStreamCompleter {
  _CancellableImageStreamCompleter({
    required super.codec,
    required super.scale,
    required this.cancel,
    super.debugLabel,
  });

  final RequestCancelToken cancel;

  @override
  void reportError({
    DiagnosticsNode? context,
    required Object exception,
    StackTrace? stack,
    InformationCollector? informationCollector,
    bool silent = false,
  }) {
    if (cancel.isCancelled && exception is RequestCancelledException) {
      return;
    }
    super.reportError(
      context: context,
      exception: exception,
      stack: stack,
      informationCollector: informationCollector,
      silent: silent,
    );
  }
}
