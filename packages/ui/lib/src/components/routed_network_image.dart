import 'dart:async';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;
import 'dart:ui' as ui;

import 'package:core/core.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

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

  /// A poster grid must not open dozens of secure connections at once on a
  /// slow box; the rest wait for a free (kept-alive) one.
  static const int maxConnectionsPerHost = 6;
  static const Duration connectTimeout = Duration(seconds: 5);

  @visibleForTesting
  static HttpClient newClient() => HttpClient()
    ..connectionTimeout = connectTimeout
    ..maxConnectionsPerHost = maxConnectionsPerHost;
  static final HttpClient _client = newClient();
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

  static Future<List<int>> _fetchUriAttempt(
    HttpClient client,
    Uri uri, {
    required RequestCancelToken attemptCancel,
    required bool requireImageContentType,
    required NegativeCache negativeCache,
    required String negativeCacheKey,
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
      if (abandoned || attemptCancel.isCancelled) {
        opened.abort();
        throw const RequestCancelledException();
      }
      final response = await opened.close();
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
          negativeCache.mark(negativeCacheKey);
        }
        throw HttpStatusException(
          response.statusCode,
          retryAfter: retryAfter,
          uri: uri,
          message: 'HTTP ${response.statusCode}',
        );
      }
      if (requireImageContentType &&
          response.headers.contentType?.primaryType != 'image') {
        await response.drain<void>();
        throw const HttpException('Invalid image response');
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
      if (bytes.isEmpty) {
        throw const HttpException('Empty image response');
      }
      return bytes.takeBytes();
    } finally {
      unregister();
    }
  }

  static Future<List<int>> fetchTmdb(
    HttpClient client,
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
        final watch = Stopwatch()..start();
        try {
          final bytes = await activeScheduler.run<List<int>>(
            host: uri.authority.isEmpty ? route : uri.authority,
            coalesceKey: uri.toString(),
            priority: priority,
            cancel: cancel,
            policy: effectivePolicy,
            task: (attemptCancel) => _fetchUriAttempt(
              client,
              uri,
              attemptCancel: attemptCancel,
              requireImageContentType: true,
              negativeCache: negCache,
              negativeCacheKey: path,
            ),
          );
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
      await file.setLastModified(DateTime.now());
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
          ? await fetchTmdb(
              _client,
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
