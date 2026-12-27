import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../http/http_options.dart';
import '../http/origin_lane.dart';

final RegExp _uriAttribute = RegExp(r'(?<![A-Z0-9-])URI="([^"]*)"');
final RegExp _byteRangeAttribute = RegExp(r',?BYTERANGE="([^"]*)"');

/// Tags whose URI is another playlist (everything else with a URI is a file: segment, init section, key).
const _playlistTags = {
  '#EXT-X-MEDIA',
  '#EXT-X-I-FRAME-STREAM-INF',
  '#EXT-X-RENDITION-REPORT',
};

String? _range(String size, int? offset) =>
    offset == null ? null : 'bytes=$offset-${offset + int.parse(size) - 1}';

/// Rewrites every URI of [text] (a playlist fetched from [base]) to what [toLoopback] returns for its
/// absolute origin URL. `#EXT-X-BYTERANGE` and `BYTERANGE=` are removed and handed to [toLoopback] as a
/// `Range` header value, so mpv sees whole files.
String rewritePlaylist(
  String text,
  Uri base,
  Uri Function(Uri origin, {String? range, required bool playlist, String media}) toLoopback,
) {
  final master = text.contains('#EXT-X-STREAM-INF');
  final out = <String>[];
  String? pendingSize;
  int? pendingOffset;
  Uri? lastTarget;
  var lastEnd = 0;

  // `n[@o]`: no offset continues after the previous range of the same file.
  (String, int?) parse(String spec, Uri target) {
    final parts = spec.split('@');
    final offset = parts.length > 1
        ? int.tryParse(parts[1])
        : (target == lastTarget ? lastEnd : null);
    return (parts[0], offset);
  }

  for (final line in const LineSplitter().convert(text)) {
    final t = line.trim();
    if (t.isEmpty) {
      out.add(line);
    } else if (t.startsWith('#EXT-X-BYTERANGE:')) {
      final parts = t.substring('#EXT-X-BYTERANGE:'.length).split('@');
      pendingSize = parts[0];
      pendingOffset = parts.length > 1 ? int.tryParse(parts[1]) : null;
    } else if (t.startsWith('#')) {
      final tag = t.split(':').first;
      var rewritten = t;
      final uri = _uriAttribute.firstMatch(t)?[1];
      if (uri != null && !uri.startsWith('data:')) {
        final target = base.resolve(uri);
        final byteRange = _byteRangeAttribute.firstMatch(t)?[1];
        String? range;
        if (byteRange != null) {
          final (size, offset) = parse(byteRange, target);
          range = _range(size, offset);
          if (range != null) {
            lastTarget = target;
            lastEnd = offset! + int.parse(size);
          }
        }
        final mapped = toLoopback(
          target,
          range: range,
          playlist: _playlistTags.contains(tag),
          media: tag != '#EXT-X-MEDIA'
              ? ''
              : t.contains('TYPE=SUBTITLES')
                  ? 'subtitles'
                  : t.contains('TYPE=AUDIO')
                      ? 'audio'
                      : '',
        );
        rewritten = t
            .replaceAll(_byteRangeAttribute, '')
            .replaceFirstMapped(_uriAttribute, (_) => 'URI="$mapped"');
      }
      out.add(rewritten);
    } else {
      final target = base.resolve(t);
      String? range;
      if (pendingSize != null) {
        final offset = pendingOffset ?? (target == lastTarget ? lastEnd : null);
        range = _range(pendingSize, offset);
        if (offset != null) {
          lastTarget = target;
          lastEnd = offset + int.parse(pendingSize);
        }
        pendingSize = null;
        pendingOffset = null;
      }
      out.add(toLoopback(target, range: range, playlist: master).toString());
    }
  }
  return '${out.join('\n')}\n';
}

class _Entry {
  _Entry(this.uri, this.range, this.playlist, this.media);
  final Uri uri;
  final String? range;
  final bool playlist;

  /// The rewritten body of a finished playlist (`#EXT-X-ENDLIST`): it cannot change, so it is kept for
  /// the life of the stream and a quality switch does not fetch it again.
  List<int>? finished;
  Set<String> children = const {};
  int metadataBytes = 0;

  /// The rendition this playlist or segment belongs to: `audio`, `subtitles`, or '' for the main video.
  final String media;

  /// The origin connection (lane) it is fetched on: one per kind, so a playlist or an audio piece never
  /// waits behind a video piece (and the other way round).
  String get lane => media == 'subtitles' ? 'subtitles' : playlist ? 'playlists' : media == 'audio' ? 'audio' : 'video';
}

class _Load {
  final Stopwatch clock = Stopwatch()..start();
  int? total;
  int loaded = 0;
  Duration? firstByte;
}

class _Registration {
  _Registration(
    this.headers,
    this.options,
    this.ram,
    this.release, {
    required this.generation,
  });
  final int generation;
  final int? ram;
  final void Function()? release;
  late final String root;
  int active = 0;
  int playlists = 0;
  int retained = 0;
  bool closing = false;
  bool _released = false;
  final Set<void Function()> activeAborts = <void Function()>{};

  void releaseOnce() {
    if (_released) return;
    _released = true;
    release?.call();
  }

  // Keep the entire published playlist graph, including discontinuity tags,
  // keys and alternate renditions. Active responses hold their own entry.
  void prune() {
    final live = <String>{};
    final pending = [root];
    while (pending.isNotEmpty) {
      final token = pending.removeLast();
      if (live.add(token)) pending.addAll(entries[token]!.children);
    }
    entries.removeWhere((token, entry) {
      if (live.contains(token)) return false;
      retained -= entry.metadataBytes + (entry.finished?.length ?? 0);
      return true;
    });
    tokens.removeWhere((_, token) => !live.contains(token));
  }

  void close() {
    closing = true;
    unawaited(samples.close());
    if (active == 0) releaseOnce();
  }

  /// Hard generational teardown: aborts every active loopback response and
  /// releases the RAM lease immediately so generation `N + 1` starts clean.
  void forceClose() {
    closing = true;
    unawaited(samples.close());
    for (final abort in activeAborts.toList(growable: false)) {
      abort();
    }
    activeAborts.clear();
    releaseOnce();
  }

  final Map<String, String> headers;
  final TransportOptions options;

  /// The origin's last refusal ("host answered HTTP 525"), for the error text.
  String? lastFailure;

  /// One event per finished media file; [HlsThroughputSource.samples].
  // ignore: close_sinks (closed by HlsProxy.unregister)
  final StreamController<HlsSample> samples = StreamController<HlsSample>.broadcast(sync: true);

  /// The media files being sent now, oldest first.
  final List<_Load> loads = [];

  final Map<String, _Entry> entries = {};
  final Map<String, String> tokens = {};
}

/// Serves HLS to mpv on loopback: every playlist is fetched through the origin lane and its URIs are
/// rewritten to this server, so segments, init sections, keys and subtitle playlists use the lane's one
/// kept-alive connection too. Responses are passed through whole at demand priority; nothing is stored
/// (mpv keeps its own cache), playlists are re-fetched on every read (live playlists refresh).
class HlsProxy {
  HlsProxy._(this._server, this._logger, this._serverLogger)
    : _port = _server.port,
      _address = _server.address;

  static final Set<HlsProxy> _instances = <HlsProxy>{};

  /// Highest registration generation observed across all live [HlsProxy]
  /// instances in this isolate.
  static int get currentMaxGeneration {
    var highest = 0;
    for (final instance in _instances) {
      if (instance._nextGeneration > highest) {
        highest = instance._nextGeneration;
      }
    }
    return highest;
  }

  /// Deterministically revokes all registrations belonging to generation
  /// `<= generation` across all live [HlsProxy] instances.
  static int revokeAllThrough(int generation) {
    var revoked = 0;
    for (final instance in _instances.toList(growable: false)) {
      revoked += instance.revokeThrough(generation);
    }
    return revoked;
  }

  HttpServer _server;
  int _port;
  InternetAddress _address;
  final AppLogger? _logger;
  final AppLogger? _serverLogger;
  StreamSubscription<HttpRequest>? _subscription;
  Future<void>? _rebindInFlight;
  bool _listening = true;
  final Map<String, _Registration> _registrations = {};
  final Set<Future<void>> _inFlight = {};
  bool _closed = false;
  int _nextGeneration = 0;
  int _revokedGeneration = 0;

  int get port => _port;
  InternetAddress get address => _address;
  int get currentGeneration => _nextGeneration;
  int get revokedGeneration => _revokedGeneration;
  int get activeRegistrationCount => _registrations.length;
  int get activeSocketCount =>
      _registrations.values.fold(0, (sum, reg) => sum + reg.active);

  /// WebVTT files are tiny and a film has about 1,200 per language: they use up to this many origin
  /// connections (lanes `subtitles0`..), taken in turn, so the app's 6 loader workers run side by side.
  static const subtitleConnections = 6;

  /// The most bytes of one answer the relay holds for a slow client before it waits for it (a playlist
  /// that points at one huge file must not fill the memory of a TV box).
  // No completed segments are cached. Split the grant across two playlist
  // rewrites, the URL index, and simultaneous backpressured media responses.
  static const _mib = 1024 * 1024;
  static const _metadataLimit = 4 * _mib;
  static const _rewriteBudget = 4 * _mib;
  static const minimumRam = 12 * _mib;
  static const _streams = subtitleConnections + 4;
  static const maxBufferedAnswer = 32 * 1024 * 1024;
  int _subtitleTurn = 0;

  static Future<HttpServer> _bindLoopback() async {
    try {
      return await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    } on SocketException {
      return HttpServer.bind(InternetAddress.loopbackIPv6, 0);
    }
  }

  static Future<HlsProxy> start({AppLogger? logger}) async {
    final server = await _bindLoopback();
    final proxy = HlsProxy._(
      server,
      logger?.scoped('transport.hls'),
      logger?.scoped('transport.server'),
    );
    _instances.add(proxy);
    proxy._attach(server);
    proxy._serverLogger?.info(
      'transport.server bound',
      data: <String, Object?>{
        'kind': 'hls',
        'previousPort': null,
        'port': server.port,
        'reason': 'initial',
      },
    );
    return proxy;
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

  /// Verifies the loopback listening socket still accepts connections and
  /// transparently rebinds a fresh socket when OS suspension closed it.
  Future<void> ensureListening({String reason = 'pre_open_rebind'}) {
    if (_closed) throw StateError('HlsProxy is closed');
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
        'kind': 'hls',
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

  static String _random() => base64UrlEncode(
    List<int>.generate(12, (_) => Random.secure().nextInt(256)),
  ).replaceAll('=', '');

  Uri _url(String id, String token, Uri origin) {
    final name = origin.pathSegments.isEmpty || origin.pathSegments.last.isEmpty
        ? 'x'
        : origin.pathSegments.last;
    return Uri(
      scheme: 'http',
      host: _address.address,
      port: _port,
      pathSegments: ['hls', id, token, name],
    );
  }

  Uri _tokenFor(
    String id,
    _Registration reg,
    Uri origin, {
    String? range,
    required bool playlist,
    String media = '',
  }) {
    final key = '$origin|$range|$media|$playlist';
    final token = reg.tokens.putIfAbsent(key, () {
      final t = _random();
      final cost = 192 + key.length * 4;
      if (reg.retained + cost > _metadataLimit) {
        throw const FormatException('HLS playlist index exceeds memory limit');
      }
      reg.entries[t] = _Entry(origin, range, playlist, media)..metadataBytes = cost;
      reg.retained += cost;
      return t;
    });
    return _url(id, token, origin);
  }

  /// The loopback URL of the HLS playlist [spec] points to; give it to mpv instead of [SourceSpec.uri].
  Uri register(SourceSpec spec, TransportOptions options, {
    int? ram,
    void Function()? release,
    int? generation,
  }) {
    if (_closed) throw StateError('HlsProxy is closed');
    if (ram != null && ram < minimumRam) throw ArgumentError.value(ram, 'ram');
    final int regGen;
    if (generation == null) {
      regGen = ++_nextGeneration;
    } else {
      if (generation <= _revokedGeneration) {
        throw StateError(
          'HLS registration generation $generation was revoked '
          '(revokedThrough=$_revokedGeneration)',
        );
      }
      if (generation > _nextGeneration) _nextGeneration = generation;
      regGen = generation;
    }
    final id = _random();
    final reg = _Registration(
      originHeaders(spec, options),
      options,
      ram,
      release,
      generation: regGen,
    );
    final uri = _tokenFor(id, reg, spec.uri, playlist: true);
    reg.root = uri.pathSegments[2];
    _registrations[id] = reg;
    return uri;
  }

  /// Deterministically revokes all registrations belonging to generation
  /// `<= generation`, aborting active loopback sockets and releasing their
  /// RAM leases immediately.
  int revokeThrough(int generation) {
    if (generation > _revokedGeneration) _revokedGeneration = generation;
    if (generation > _nextGeneration) _nextGeneration = generation;
    final doomedIds = _registrations.entries
        .where((e) => e.value.generation <= generation)
        .map((e) => e.key)
        .toList(growable: false);
    for (final id in doomedIds) {
      _registrations.remove(id)?.forceClose();
    }
    return doomedIds.length;
  }

  void unregister(Uri uri) {
    if (uri.pathSegments.length > 1) _registrations.remove(uri.pathSegments[1])?.close();
  }

  void _handle(HttpRequest request) {
    final work = _serve(request);
    _inFlight.add(work);
    unawaited(work.whenComplete(() => _inFlight.remove(work)));
  }

  static String _originFailureText(String host, Object error) {
    final cause = error is TransportFailure ? '${error.cause}' : '${error.runtimeType}';
    final status = RegExp(r'returned (\d{3})').firstMatch(cause)?.group(1);
    return status == null ? '$host: $cause' : '$host answered HTTP $status';
  }

  Stream<HlsSample> samples(Uri uri) =>
      (uri.pathSegments.length > 1 ? _registrations[uri.pathSegments[1]]?.samples.stream : null) ?? const Stream.empty();

  HlsLoad? loading(Uri uri) {
    final load = (uri.pathSegments.length > 1 ? _registrations[uri.pathSegments[1]]?.loads : null)?.firstOrNull;
    return load == null
        ? null
        : HlsLoad(loaded: load.loaded, total: load.total, elapsed: load.clock.elapsed, firstByte: load.firstByte);
  }

  /// [originFailure] of the stream registered at [uri], or null.
  String? originFailure(Uri uri) =>
      uri.pathSegments.length > 1 ? _registrations[uri.pathSegments[1]]?.lastFailure : null;

  Future<void> _fail(HttpRequest request, int status) async {
    try {
      request.response.statusCode = status;
      await request.response.close();
    } on Object {
      // The client is gone; nothing left to answer.
    }
  }

  Future<void> _serve(HttpRequest request) async {
    final segments = request.uri.pathSegments;
    final reg = segments.length >= 4 && segments[0] == 'hls'
        ? _registrations[segments[1]]
        : null;
    final entry = reg?.entries[segments[2]];
    if (reg == null || entry == null) return _fail(request, 404);
    if (request.method != 'GET') return _fail(request, 405);
    if (entry.playlist ? reg.playlists >= 2 : reg.active - reg.playlists >= _streams) {
      return _fail(request, 503);
    }
    reg.active++;
    if (entry.playlist) reg.playlists++;
    try {
      await _relay(request, reg, entry, segments[1]);
    } finally {
      if (entry.playlist) reg.playlists--;
      if (--reg.active == 0 && reg.closing) reg.releaseOnce();
    }
  }

  Future<void> _relay(HttpRequest request, _Registration reg, _Entry entry, String id) async {
    final kept = entry.finished;
    if (kept != null) {
      try {
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType('application', 'vnd.apple.mpegurl')
          ..contentLength = kept.length
          ..add(kept);
        await request.response.close();
      } on Object {
        // The client is gone.
      }
      return;
    }
    final load = _Load();
    final (answer, body) = OriginLane.fetch(
      entry.uri,
      options: reg.options,
      headers: reg.headers,
      range: entry.range,
      what: entry.playlist ? 'hls playlist' : 'hls file',
      lane: entry.lane == 'subtitles' ? 'subtitles${_subtitleTurn++ % subtitleConnections}' : entry.lane,
      logger: _logger,
    );
    final response = request.response;
    OriginAnswer got;
    try {
      got = await answer;
    } on Object catch (error) {
      // The URL can carry a signed token or a key location: log the host only.
      _logger?.warn(
        'HLS ${entry.playlist ? 'playlist' : 'file'} from ${entry.uri.host} failed: '
        '${error is TransportFailure ? error.cause : error.runtimeType}',
      );
      unawaited(body.listen(null, onError: (Object _) {}).cancel());
      reg.lastFailure = _originFailureText(entry.uri.host, error);
      return _fail(request, 502);
    }
    load
      ..firstByte = load.clock.elapsed
      ..total = got.contentLength;
    if (!entry.playlist) reg.loads.add(load);
    var bodyTaken = false;
    try {
      if (entry.playlist) {
        bodyTaken = true;
        final decoded = got.contentEncoding?.toLowerCase() == 'gzip'
            ? gzip.decoder.bind(body)
            : body;
        var length = 0;
        final bytes = await readAll(decoded.map((chunk) {
          length += chunk.length;
          if (length > _mib) throw const FormatException('HLS playlist too large');
          return chunk;
        }));
        if (reg.entries[request.uri.pathSegments[2]] != entry) {
          return await _fail(request, 404);
        }
        final children = <String>{};
        late final List<int> data;
        try {
          final text = rewritePlaylist(
            utf8.decode(bytes, allowMalformed: true),
            got.uri,
            (origin, {range, required playlist, media = ''}) {
              final url = _tokenFor(
                id, reg, origin, range: range, playlist: playlist,
                media: media.isEmpty ? entry.media : media,
              );
              children.add(url.pathSegments[2]);
              return url;
            },
          );
          data = utf8.encode(text);
          if (data.length > 2 * _mib) throw const FormatException('HLS rewrite too large');
          entry.children = children;
          if (text.contains('#EXT-X-ENDLIST') && entry.finished == null &&
              reg.retained + data.length <= _metadataLimit) {
            entry.finished = data;
            reg.retained += data.length;
          }
        } finally {
          reg.prune();
        }
        response
          ..statusCode = 200
          ..headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
          )
          ..contentLength = data.length
          ..add(data);
        await response.close();
        return;
      }
      response.statusCode = 200;
      if (got.contentType != null) {
        response.headers.set(HttpHeaders.contentTypeHeader, got.contentType!);
      }
      if (got.contentEncoding != null) {
        response.headers.set(
          HttpHeaders.contentEncodingHeader,
          got.contentEncoding!,
        );
      }
      if (got.contentLength != null) {
        response.contentLength = got.contentLength!;
      }
      bodyTaken = true;
      // Never wait for mpv to drain its socket: the lane serves one response at a time, and mpv can stop reading
      // this one while it waits for the next file's headers (ffmpeg opens the next segment before the current one
      // is read to the end), which would deadlock the two. The response buffers here; a gone client ends the copy.
      var gone = false;
      final clientGone = Completer<void>();
      void abortClient() {
        gone = true;
        if (!clientGone.isCompleted) clientGone.complete();
        try {
          unawaited(
            response.detachSocket().then(
              (socket) => socket.destroy(),
              onError: (Object _) {},
            ),
          );
        } on Object {
          // Headers already sent or socket already closed.
        }
      }
      reg.activeAborts.add(abortClient);
      // done completes (with or without an error) before close() only when the client hung up.
      unawaited(
        response.done.then(
          (_) {
            gone = true;
            if (!clientGone.isCompleted) clientGone.complete();
          },
          onError: (Object _) {
            gone = true;
            if (!clientGone.isCompleted) clientGone.complete();
          },
        ),
      );
      final cap = reg.ram == null
          ? maxBufferedAnswer
          : (reg.ram! - _metadataLimit - _rewriteBudget) ~/ _streams;
      var pending = 0;
      final iterator = StreamIterator<List<int>>(body);
      try {
        while (true) {
          final next = iterator.moveNext();
          final hasNext = await Future.any<bool>([
            next,
            clientGone.future.then((_) {
              unawaited(next.catchError((Object _) => false));
              return false;
            }),
          ]);
          if (gone) throw const SocketException('client gone');
          if (!hasNext) break;
          final chunk = iterator.current;
          load.loaded += chunk.length;
          for (var start = 0; start < chunk.length;) {
            final end = min(chunk.length, start + cap - pending);
            response.add(
              start == 0 && end == chunk.length
                  ? chunk
                  : chunk.sublist(start, end),
            );
            pending += end - start;
            start = end;
            if (pending == cap) {
              await response.flush();
              if (gone) throw const SocketException('client gone');
              pending = 0;
            }
          }
        }
      } finally {
        reg.activeAborts.remove(abortClient);
        unawaited(iterator.cancel().catchError((Object _) {}));
      }
      await response.close();
      // Init sections and keys say nothing about the link.
      if (load.loaded >= 16 * 1024 && !reg.samples.isClosed) {
        reg.samples.add(HlsSample(bytes: load.loaded, duration: load.clock.elapsed, firstByte: load.firstByte!));
      }
    } on Object catch (error) {
      // mpv hung up (a seek) or the origin failed mid-file; the lane finishes and discards the rest.
      // (A body that was already read from is finished or cancelled by that read.)
      if (!bodyTaken) unawaited(body.listen(null, onError: (Object _) {}).cancel());
      _logger?.debug(
        'HLS response ended early (${entry.uri.host}): ${error.runtimeType}',
      );
      if (entry.playlist && error is FormatException) {
        reg.lastFailure = 'HLS playlist exceeds the supported memory budget';
        return _fail(request, 502);
      }
      try {
        (await response.detachSocket()).destroy();
      } on Object {
        // Already closed.
      }
    } finally {
      reg.loads.remove(load);
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _listening = false;
    _instances.remove(this);
    for (final reg in _registrations.values) {
      reg.close();
    }
    _registrations.clear();
    await _subscription?.cancel();
    _subscription = null;
    await _server.close(force: true);
    await Future.wait(_inFlight.toList());
  }
}

/// A stream whose origin the app reads through a loopback relay: what the origin last refused with, so
/// the error screen names the real link and never the relay's address.
abstract interface class OriginFailureSource {
  String? get lastOriginFailure;
}

/// One finished media file of an HLS stream: [bytes] took [duration] from the request to the last byte,
/// the first byte after [firstByte].
class HlsSample {
  const HlsSample({required this.bytes, required this.duration, required this.firstByte});
  final int bytes;
  final Duration duration;
  final Duration firstByte;
}

/// A media file being sent now: [loaded] of [total] bytes (null when unknown) after [elapsed].
class HlsLoad {
  const HlsLoad({required this.loaded, required this.total, required this.elapsed, required this.firstByte});
  final int loaded;
  final int? total;
  final Duration elapsed;
  final Duration? firstByte;
}

/// A stream read through the HLS relay: what its media files cost, for choosing a variant.
abstract interface class HlsThroughputSource {
  /// One sample per finished media file.
  Stream<HlsSample> get samples;

  /// The oldest media file still being sent, null between files.
  HlsLoad? get loading;
}

/// What the app gets for an HLS source: the loopback playlist URL. Disposing it forgets the stream's URLs.
final class HlsProxyHandle implements StreamHandle, OriginFailureSource, HlsThroughputSource {
  HlsProxyHandle(this._proxy, this._uri);

  final HlsProxy _proxy;
  final Uri _uri;
  bool _disposed = false;
  final SourceStatus _ready = SourceStatus(
    state: SourceState.ready,
    available: RangeSet.empty(),
    totalBytes: null,
    bytesPerSecond: 0,
    peersOrConnections: 0,
  );

  @override
  Uri get playbackUri {
    _check();
    return _uri;
  }

  @override
  String? get lastOriginFailure => _proxy.originFailure(_uri);

  @override
  Stream<HlsSample> get samples => _proxy.samples(_uri);

  @override
  HlsLoad? get loading => _proxy.loading(_uri);

  @override
  int? get totalBytes {
    _check();
    return null;
  }

  @override
  Stream<SourceStatus> get status =>
      _disposed ? const Stream.empty() : Stream.value(_ready);

  @override
  Future<void> seekHint(int byteOffset) async {
    _check();
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _proxy.unregister(_uri);
  }

  void _check() {
    if (_disposed) throw StateError('stream handle is disposed');
  }
}
