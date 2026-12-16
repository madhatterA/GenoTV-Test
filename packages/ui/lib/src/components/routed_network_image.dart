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
@immutable
class RoutedNetworkImage extends ImageProvider<RoutedNetworkImage> {
  const RoutedNetworkImage(this.url, {this.scale = 1});

  final String url;
  final double scale;

  /// A poster grid must not open dozens of secure connections at once on a
  /// slow box; the rest wait for a free (kept-alive) one.
  static const int maxConnectionsPerHost = 6;

  @visibleForTesting
  static HttpClient newClient() => HttpClient()
    ..connectionTimeout = const Duration(seconds: 30)
    ..maxConnectionsPerHost = maxConnectionsPerHost;
  static HttpClient _client = newClient();
  static final BackupRouter _router = BackupRouter();
  static RouteTable _routes = RouteTable()..define(imgTarget, imageRoutes);
  static void Function(String, String)? _routeFailed;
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

  static Future<List<int>> fetchTmdb(
    HttpClient client,
    String path, {
    RouteTable? table,
  }) async {
    final routes = table ?? _routes;
    Object? last;
    for (final route in orderedRoutes(routes, imgTarget, imageRoutes)) {
      final uri = imageRouteUri(route, path);
      final watch = Stopwatch()..start();
      HttpClientRequest? request;
      StreamIterator<List<int>>? body;
      var abandoned = false;
      Future<List<int>> fetch() async {
        final opened = await client.getUrl(uri);
        request = opened;
        if (abandoned) {
          opened.abort();
          throw TimeoutException('image route timed out');
        }
        final response = await opened.close();
        if (abandoned ||
            response.statusCode != 200 ||
            response.headers.contentType?.primaryType != 'image') {
          await response.listen(null).cancel();
          throw const HttpException('Invalid image response');
        }
        // abort() only affects the request before headers arrive. Cancel
        // the response subscription too so a stalled body frees its slot.
        final chunks = StreamIterator<List<int>>(response);
        body = chunks;
        final bytes = BytesBuilder(copy: false);
        while (await chunks.moveNext()) {
          bytes.add(chunks.current);
        }
        if (bytes.isEmpty) {
          throw const HttpException('Empty image response');
        }
        return bytes.takeBytes();
      }

      final pending = fetch();
      try {
        final bytes = await pending.timeout(
          fetchTimeout < imageRouteAttemptTimeout
              ? fetchTimeout
              : imageRouteAttemptTimeout,
        );
        routes.confirm(imgTarget, route, ms: watch.elapsedMilliseconds);
        return bytes;
      } on Object catch (error) {
        abandoned = true;
        request?.abort();
        pending.ignore();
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
        _log?.debug(
          'Artwork route failed',
          data: {
            'ms': watch.elapsedMilliseconds,
            'type': error.runtimeType.toString(),
            'phase': reading != null
                ? 'body'
                : request == null
                ? 'connection'
                : 'headers',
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
  ) => MultiFrameImageStreamCompleter(
    codec: _load(decode),
    scale: scale,
    debugLabel: url,
  );

  /// Longest one try (headers and body) may take, and how many tries a picture gets.
  @visibleForTesting
  static Duration fetchTimeout = const Duration(seconds: 20);
  static const int fetchAttempts = 3;

  Future<List<int>> _fetch(HttpClient client) async {
    final picture = _picturePath(url);
    if (picture != null) {
      return fetchTmdb(client, picture);
    }
    final response = await _router.send(
      client,
      'GET',
      Uri.parse(url),
      const {},
    );
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>();
      throw NetworkImageLoadException(
        statusCode: response.statusCode,
        uri: Uri.parse(url),
      );
    }
    return consolidateHttpClientResponseBytes(response);
  }

  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    final cached = await _readDisk(url);
    if (cached != null) {
      return decode(await ui.ImmutableBuffer.fromUint8List(cached));
    }
    final requested = Stopwatch()..start();
    // A socket that dies mid-response (tvOS drops idle pooled sockets) never
    // completes the body future, which left the picture loading forever: bound
    // each try, retry on a fresh pool, then fail so the error widget shows.
    List<int>? bytes;
    final isTmdb = _picturePath(url) != null;
    for (var attempt = 1; bytes == null; attempt++) {
      final used = _client;
      try {
        bytes = isTmdb
            ? await _fetch(used)
            : await _fetch(used).timeout(fetchTimeout);
      } on NetworkImageLoadException {
        rethrow;
      } on Object {
        if (isTmdb) rethrow;
        // Also the recovery after a network drop: dead keep-alive sockets
        // would fail every later image (same as ProviderHttp). Only the pool
        // this try used is replaced: a load that failed because another one
        // already closed it must not close the fresh pool again (that made
        // every concurrent picture fail in turn: "Client is closed").
        if (identical(_client, used)) {
          used.close(force: true);
          _client = newClient();
        }
        if (attempt >= fetchAttempts) rethrow;
      }
    }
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
