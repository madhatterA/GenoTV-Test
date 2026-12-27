import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'cancel_token.dart';
import 'geno_routes.dart';
import 'route_table.dart';

/// The app's one network rule (owner, 2026-10-29): every connection tries
/// https first, falls back to http when https cannot connect, and is never
/// refused because of a certificate. Dart code gets it by calling
/// [installNetworkPolicy] once per isolate that opens connections; engines
/// that dial by themselves (aria2, mpv) take [httpsFirstUri] and
/// [verifyCertificates].
const bool verifyCertificates = false;

/// How long an https attempt may take before the plain http URL is used.
const Duration httpsConnectTimeout = Duration(seconds: 4);

/// Test/diagnostic hook: called with the URL asked for and the URL the
/// connection actually used (https, or http after a fallback).
void Function(Uri requested, Uri used)? networkPolicyObserver;

/// Hosts that never speak a real https certificate chain (this machine, the
/// LAN): left on their own scheme, no probe delay.
bool isLocalHost(String host) {
  if (host == 'localhost' || host.endsWith('.local')) return true;
  final ip = InternetAddress.tryParse(host);
  if (ip == null) return false;
  if (ip.isLoopback || ip.isLinkLocal) return true;
  if (ip.type == InternetAddressType.IPv4) {
    final b = ip.rawAddress;
    return b[0] == 10 ||
        (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
        (b[0] == 192 && b[1] == 168);
  }
  return (ip.rawAddress[0] & 0xfe) == 0xfc; // fc00::/7
}

// host:port -> when https last failed to connect; skipped for a while so one
// http-only host costs one failed attempt, not one per request.
final Map<String, DateTime> _httpsFailedAt = <String, DateTime>{};
const Duration _httpsRetryAfter = Duration(minutes: 10);

bool _eligible(Uri url, bool Function(String) isLocal) {
  if (url.scheme != 'http' || url.host.isEmpty || isLocal(url.host)) {
    return false;
  }
  final failed = _httpsFailedAt['${url.host}:${url.port}'];
  return failed == null || DateTime.now().difference(failed) > _httpsRetryAfter;
}

void _markFailed(Uri url) =>
    _httpsFailedAt['${url.host}:${url.port}'] = DateTime.now();

/// The https form of an http URL, same host and port. The default http port
/// maps to 443.
Uri _upgrade(Uri url) => url.replace(
  scheme: 'https',
  port: url.hasPort && url.port != 80 ? url.port : null,
);

/// For engines that open the connection themselves: the https URL when the
/// host accepts a TLS connection (any certificate), else [url] unchanged.
Future<Uri> httpsFirstUri(
  Uri url, {
  bool Function(String host) isLocal = isLocalHost,
}) async {
  if (!_eligible(url, isLocal)) return url;
  final https = _upgrade(url);
  try {
    final socket = await SecureSocket.connect(
      https.host,
      https.port,
      timeout: httpsConnectTimeout,
      onBadCertificate: (_) => true,
    );
    socket.destroy();
    return https;
  } on Object {
    _markFailed(url);
    return url;
  }
}

// Active pooled clients registered by [_PolicyOverrides] so resume after OS
// sleep can close stale idle keep-alive sockets without killing active work.
final List<WeakReference<_HttpsFirstClient>> _activeClients =
    <WeakReference<_HttpsFirstClient>>[];

/// Closes idle keep-alive sockets across every live [HttpClient] managed by
/// [installNetworkPolicy] and clears stale HTTPS fallback timestamps so post-
/// sleep requests open fresh TCP/TLS connections immediately.
///
/// Returns the number of live clients whose idle pools were recycled.
int resetIdleHttpConnections() {
  _httpsFailedAt.clear();
  var recycled = 0;
  _activeClients.removeWhere((ref) {
    final client = ref.target;
    if (client == null || client._closed) return true;
    client.resetIdleConnections();
    recycled++;
    return false;
  });
  return recycled;
}

/// Default GenoTV endpoints warmed after the first interactive frame so cold
/// DNS + TLS handshakes finish before the viewer's first click or search.
final List<Uri> defaultGenoWarmEndpoints = List<Uri>.unmodifiable(<Uri>[
  Uri.parse('https://meta.genotv.net/healthz'),
  Uri.parse('https://direct.genotv.net/healthz'),
  Uri.parse('https://img.genotv.net/healthz'),
  Uri.parse('https://proxy.genotv.net/healthz'),
]);

/// Default timeout per warm-up `HEAD /healthz` probe.
const Duration connectionWarmTimeout = Duration(seconds: 3);

/// Returns GenoTV `/healthz` endpoints to warm, honoring [routes] ordering
/// while strictly limiting targets to GenoTV origins (`*.genotv.net`).
List<Uri> genoWarmEndpoints({RouteTable? routes}) {
  final ordered = <Uri>[];
  final seen = <String>{};
  void addHost(Uri uri) {
    final host = uri.host.toLowerCase();
    if (host != 'genotv.net' && !host.endsWith('.genotv.net')) return;
    final target = Uri(
      scheme: 'https',
      host: host,
      port: uri.hasPort && uri.port != 443 ? uri.port : null,
      path: '/healthz',
    );
    if (seen.add(target.authority)) ordered.add(target);
  }

  if (routes != null) {
    for (final raw in routes.routesFor(metaTarget)) {
      final parsed = Uri.tryParse(raw);
      if (parsed != null) addHost(parsed);
    }
    for (final raw in routes.routesFor(imgTarget)) {
      final parsed = Uri.tryParse(raw);
      if (parsed != null) addHost(parsed);
    }
  }
  for (final endpoint in defaultGenoWarmEndpoints) {
    addHost(endpoint);
  }
  return List<Uri>.unmodifiable(ordered);
}

Uri _warmProbeUri(Uri endpoint) {
  if (endpoint.path.isEmpty || endpoint.path == '/') {
    return endpoint.replace(path: '/healthz');
  }
  return endpoint;
}

Future<void> _warmSingleEndpoint(
  HttpClient client,
  Uri endpoint, {
  required Duration timeout,
  RequestCancelToken? cancel,
}) async {
  if (cancel?.isCancelled == true) return;
  final target = _warmProbeUri(endpoint);
  HttpClientRequest? activeRequest;
  var cancelled = false;
  final unregister = cancel?.onCancel(() {
    cancelled = true;
    try {
      activeRequest?.abort();
    } on Object {
      // Best-effort abort during teardown/cancellation.
    }
  });
  try {
    final requestFuture = client.headUrl(target);
    final request = await (cancel == null
        ? requestFuture.timeout(timeout)
        : Future.any<HttpClientRequest?>([
            requestFuture.timeout(timeout),
            cancel.whenCancelled.then<HttpClientRequest?>((_) => null),
          ]));
    if (request == null || cancelled || cancel?.isCancelled == true) {
      try {
        request?.abort();
      } on Object {
        // Ignore abort errors after cancellation.
      }
      return;
    }
    activeRequest = request;
    request.followRedirects = false;
    final responseFuture = request.close();
    final response = await (cancel == null
        ? responseFuture.timeout(timeout)
        : Future.any<HttpClientResponse?>([
            responseFuture.timeout(timeout),
            cancel.whenCancelled.then<HttpClientResponse?>((_) => null),
          ]));
    if (response == null || cancelled || cancel?.isCancelled == true) return;
    await response.drain<void>().timeout(timeout);
  } on Object {
    // Offline/airplane mode, timeouts, or aborted sockets fail silently so
    // post-frame warm-up never surfaces error toasts or trips circuits.
  } finally {
    unregister?.call();
  }
}

/// Issues concurrent lightweight `HEAD /healthz` requests across [endpoints]
/// over [client] (or a temporary pooled [HttpClient] when omitted) to warm
/// DNS + TLS + HTTP/2 sessions. Fails silently on offline/timeout/cancel.
Future<void> warmConnections(
  List<Uri> endpoints, {
  HttpClient? client,
  Duration timeout = connectionWarmTimeout,
  RequestCancelToken? cancel,
}) async {
  if (endpoints.isEmpty || cancel?.isCancelled == true) return;
  if (client is _HttpsFirstClient) {
    await client.warmConnections(endpoints, timeout: timeout, cancel: cancel);
    return;
  }
  final owned = client == null;
  final effective = client ?? HttpClient()
    ..connectionTimeout = timeout;
  final unregister = owned
      ? cancel?.onCancel(() => effective.close(force: true))
      : null;
  try {
    await Future.wait<void>(
      <Future<void>>[
        for (final endpoint in endpoints)
          _warmSingleEndpoint(
            effective,
            endpoint,
            timeout: timeout,
            cancel: cancel,
          ),
      ],
    );
  } finally {
    unregister?.call();
    if (owned) effective.close(force: true);
  }
}

/// Manages a shared pooled [HttpClient] for post-frame TLS connection warm-up
/// with deterministic cancellation on [dispose].
class NetworkConnectionWarmer {
  NetworkConnectionWarmer({HttpClient? client})
    : _ownedClient = client == null,
      _client = client ?? HttpClient();

  final bool _ownedClient;
  final HttpClient _client;
  final RequestCancelToken _disposeCancel = RequestCancelToken();
  bool _disposed = false;

  bool get isDisposed => _disposed;

  Future<void> warmConnections(
    List<Uri> endpoints, {
    Duration timeout = connectionWarmTimeout,
    RequestCancelToken? cancel,
  }) async {
    if (_disposed || endpoints.isEmpty || cancel?.isCancelled == true) return;
    final linked = RequestCancelToken();
    final u1 = _disposeCancel.onCancel(linked.cancel);
    final u2 = cancel?.onCancel(linked.cancel);
    try {
      await Future.wait<void>(
        <Future<void>>[
          for (final endpoint in endpoints)
            _warmSingleEndpoint(
              _client,
              endpoint,
              timeout: timeout,
              cancel: linked,
            ),
        ],
      );
    } finally {
      u1();
      u2?.call();
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _disposeCancel.cancel();
    if (_ownedClient) {
      _client.close(force: true);
    }
  }
}

/// Installs the rule for every `HttpClient` (and `package:http`) created in
/// this isolate afterwards. Pass [isLocal] or [upgrade] only in tests.
void installNetworkPolicy({
  bool Function(String host) isLocal = isLocalHost,
  Uri Function(Uri url) upgrade = _upgrade,
}) {
  HttpOverrides.global = _PolicyOverrides(isLocal, upgrade);
}

class _PolicyOverrides extends HttpOverrides {
  _PolicyOverrides(this._isLocal, this._upgradeUri);
  final bool Function(String) _isLocal;
  final Uri Function(Uri) _upgradeUri;
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    HttpClient makeInner() {
      final inner = super.createHttpClient(context);
      if (!verifyCertificates) inner.badCertificateCallback = (_, _, _) => true;
      return inner;
    }

    final client = _HttpsFirstClient(
      makeInner(),
      _isLocal,
      _upgradeUri,
      makeInner,
    );
    _activeClients.removeWhere((ref) {
      final target = ref.target;
      return target == null || target._closed;
    });
    _activeClients.add(WeakReference<_HttpsFirstClient>(client));
    return client;
  }
}

/// Forwards everything to [_inner]; only `openUrl` (which every get/post/...
/// ends in) tries https first. Supports [resetIdleConnections] to drop stale
/// keep-alive sockets after OS sleep without aborting active transfers.
class _HttpsFirstClient implements HttpClient {
  _HttpsFirstClient(
    this._inner,
    this._isLocal,
    this._upgradeUri,
    this._createInner,
  );
  HttpClient _inner;
  final bool Function(String) _isLocal;
  final Uri Function(Uri) _upgradeUri;
  final HttpClient Function() _createInner;
  bool _closed = false;

  // Mirror caller-configured options so recreated inner clients keep identical
  // timeouts, proxies, credentials, and callbacks.
  Duration? _idleTimeout;
  Duration? _connectionTimeout;
  bool _connectionTimeoutSet = false;
  int? _maxConnectionsPerHost;
  bool _maxConnectionsSet = false;
  bool? _autoUncompress;
  String? _userAgent;
  bool _userAgentSet = false;
  Future<ConnectionTask<Socket>> Function(Uri, String?, int?)?
  _connectionFactory;
  Function(String line)? _keyLog;
  Future<bool> Function(Uri, String, String?)? _authenticate;
  Future<bool> Function(String, int, String, String?)? _authenticateProxy;
  String Function(Uri)? _findProxy;
  final List<(Uri, String, HttpClientCredentials)> _credentials = [];
  final List<(String, int, String, HttpClientCredentials)> _proxyCredentials =
      [];

  /// Gracefully closes idle keep-alive sockets on the current inner client and
  /// swaps in a fresh pooled [HttpClient] for subsequent requests.
  void resetIdleConnections() {
    if (_closed) return;
    final previous = _inner;
    final fresh = _createInner();
    if (_idleTimeout != null) fresh.idleTimeout = _idleTimeout!;
    if (_connectionTimeoutSet) fresh.connectionTimeout = _connectionTimeout;
    if (_maxConnectionsSet) {
      fresh.maxConnectionsPerHost = _maxConnectionsPerHost;
    }
    if (_autoUncompress != null) fresh.autoUncompress = _autoUncompress!;
    if (_userAgentSet) fresh.userAgent = _userAgent;
    if (_connectionFactory != null) {
      fresh.connectionFactory = _connectionFactory;
    }
    if (_keyLog != null) fresh.keyLog = _keyLog;
    if (_authenticate != null) fresh.authenticate = _authenticate;
    if (_authenticateProxy != null) {
      fresh.authenticateProxy = _authenticateProxy;
    }
    if (_findProxy != null) fresh.findProxy = _findProxy;
    for (final (url, realm, cred) in _credentials) {
      fresh.addCredentials(url, realm, cred);
    }
    for (final (host, port, realm, cred) in _proxyCredentials) {
      fresh.addProxyCredentials(host, port, realm, cred);
    }
    _inner = fresh;
    previous.close(force: false);
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final request = await _open(method, url);
    networkPolicyObserver?.call(url, request.uri);
    return request;
  }

  Future<HttpClientRequest> _open(String method, Uri url) async {
    if (!_eligible(url, _isLocal)) return _inner.openUrl(method, url);
    try {
      final upgraded = await _inner
          .openUrl(method, _upgradeUri(url))
          .timeout(httpsConnectTimeout);
      final upper = method.toUpperCase();
      if (upper == 'GET' || upper == 'HEAD') {
        return _HttpsFallbackRequest(
          upgraded,
          () => _inner,
          method,
          url,
        );
      }
      return upgraded;
    } on Object {
      _markFailed(url);
      return _inner.openUrl(method, url);
    }
  }

  Uri _url(String host, int port, String path) => Uri(
    scheme: 'http',
    host: host,
    port: port,
    path: path.startsWith('/') ? path : '/$path',
  );
  @override
  Future<HttpClientRequest> open(String m, String h, int p, String path) =>
      openUrl(m, _url(h, p, path));
  @override
  Future<HttpClientRequest> get(String h, int p, String path) =>
      open('get', h, p, path);
  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('get', url);
  @override
  Future<HttpClientRequest> post(String h, int p, String path) =>
      open('post', h, p, path);
  @override
  Future<HttpClientRequest> postUrl(Uri url) => openUrl('post', url);
  @override
  Future<HttpClientRequest> put(String h, int p, String path) =>
      open('put', h, p, path);
  @override
  Future<HttpClientRequest> putUrl(Uri url) => openUrl('put', url);
  @override
  Future<HttpClientRequest> delete(String h, int p, String path) =>
      open('delete', h, p, path);
  @override
  Future<HttpClientRequest> deleteUrl(Uri url) => openUrl('delete', url);
  @override
  Future<HttpClientRequest> patch(String h, int p, String path) =>
      open('patch', h, p, path);
  @override
  Future<HttpClientRequest> patchUrl(Uri url) => openUrl('patch', url);
  @override
  Future<HttpClientRequest> head(String h, int p, String path) =>
      open('head', h, p, path);
  @override
  Future<HttpClientRequest> headUrl(Uri url) => openUrl('head', url);

  @override
  Duration get idleTimeout => _inner.idleTimeout;
  @override
  set idleTimeout(Duration v) {
    _idleTimeout = v;
    _inner.idleTimeout = v;
  }

  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;
  @override
  set connectionTimeout(Duration? v) {
    _connectionTimeout = v;
    _connectionTimeoutSet = true;
    _inner.connectionTimeout = v;
  }

  @override
  int? get maxConnectionsPerHost => _inner.maxConnectionsPerHost;
  @override
  set maxConnectionsPerHost(int? v) {
    _maxConnectionsPerHost = v;
    _maxConnectionsSet = true;
    _inner.maxConnectionsPerHost = v;
  }

  @override
  bool get autoUncompress => _inner.autoUncompress;
  @override
  set autoUncompress(bool v) {
    _autoUncompress = v;
    _inner.autoUncompress = v;
  }

  @override
  String? get userAgent => _inner.userAgent;
  @override
  set userAgent(String? v) {
    _userAgent = v;
    _userAgentSet = true;
    _inner.userAgent = v;
  }

  @override
  set connectionFactory(
    Future<ConnectionTask<Socket>> Function(Uri, String?, int?)? f,
  ) {
    _connectionFactory = f;
    _inner.connectionFactory = f;
  }

  @override
  set keyLog(Function(String line)? callback) {
    _keyLog = callback;
    _inner.keyLog = callback;
  }

  @override
  void addCredentials(Uri url, String realm, HttpClientCredentials c) {
    _credentials.add((url, realm, c));
    _inner.addCredentials(url, realm, c);
  }

  @override
  void addProxyCredentials(
    String h,
    int p,
    String realm,
    HttpClientCredentials c,
  ) {
    _proxyCredentials.add((h, p, realm, c));
    _inner.addProxyCredentials(h, p, realm, c);
  }

  @override
  set authenticate(Future<bool> Function(Uri, String, String?)? f) {
    _authenticate = f;
    _inner.authenticate = f;
  }

  @override
  set authenticateProxy(
    Future<bool> Function(String, int, String, String?)? f,
  ) {
    _authenticateProxy = f;
    _inner.authenticateProxy = f;
  }

  // Certificates never block (see [verifyCertificates]); callers' callbacks
  // are accepted and ignored.
  @override
  set badCertificateCallback(
    bool Function(X509Certificate, String, int)? callback,
  ) {}

  @override
  set findProxy(String Function(Uri)? f) {
    _findProxy = f;
    _inner.findProxy = f;
  }

  @override
  void close({bool force = false}) {
    _closed = true;
    _inner.close(force: force);
  }

  /// Issues concurrent lightweight `HEAD /healthz` requests over this client's
  /// shared connection pool, ignoring offline/network errors silently.
  Future<void> warmConnections(
    List<Uri> endpoints, {
    Duration timeout = connectionWarmTimeout,
    RequestCancelToken? cancel,
  }) async {
    if (endpoints.isEmpty || cancel?.isCancelled == true) return;
    await Future.wait<void>(
      <Future<void>>[
        for (final endpoint in endpoints)
          _warmSingleEndpoint(
            this,
            endpoint,
            timeout: timeout,
            cancel: cancel,
          ),
      ],
    );
  }
}

/// Wraps an auto-upgraded `GET`/`HEAD` request so that if port 443 accepts TLS
/// (e.g. an unrelated vhost with a mismatched cert accepted under
/// [verifyCertificates] == false) but answers with an HTTP error (such as 404)
/// or fails while closing, the request transparently falls back to the
/// original plain HTTP URL and caches the host as HTTP-only when HTTP succeeds.
class _HttpsFallbackRequest implements HttpClientRequest {
  _HttpsFallbackRequest(
    this._upgraded,
    this._client,
    this._method,
    this._originalUrl,
  ) : _active = _upgraded {
    _done.future.ignore();
  }

  final HttpClientRequest _upgraded;
  HttpClientRequest _active;
  final HttpClient Function() _client;
  final String _method;
  final Uri _originalUrl;
  final Completer<HttpClientResponse> _done = Completer<HttpClientResponse>();
  bool _hasBody = false;
  bool _aborted = false;

  Future<HttpClientResponse> _replayHttp({
    required Map<String, List<String>> savedHeaders,
    required bool savedFollowRedirects,
    required int savedMaxRedirects,
    required bool savedPersistentConnection,
    required bool savedBufferOutput,
    required int savedContentLength,
    required List<Cookie> savedCookies,
  }) async {
    final fallback = await _client()
        .openUrl(_method, _originalUrl)
        .timeout(httpsConnectTimeout);
    _active = fallback;
    fallback
      ..followRedirects = savedFollowRedirects
      ..maxRedirects = savedMaxRedirects
      ..persistentConnection = savedPersistentConnection
      ..bufferOutput = savedBufferOutput;
    if (savedContentLength >= 0) {
      fallback.contentLength = savedContentLength;
    }
    savedHeaders.forEach((name, values) {
      if (name.toLowerCase() == HttpHeaders.hostHeader) return;
      fallback.headers.removeAll(name);
      for (final value in values) {
        fallback.headers.add(name, value);
      }
    });
    if (savedCookies.isNotEmpty) {
      fallback.cookies.addAll(savedCookies);
    }
    return fallback.close().timeout(httpsConnectTimeout);
  }

  @override
  Future<HttpClientResponse> close() async {
    final savedHeaders = <String, List<String>>{};
    _upgraded.headers.forEach((name, values) {
      savedHeaders[name] = List<String>.from(values);
    });
    final savedFollowRedirects = _upgraded.followRedirects;
    final savedMaxRedirects = _upgraded.maxRedirects;
    final savedPersistentConnection = _upgraded.persistentConnection;
    final savedBufferOutput = _upgraded.bufferOutput;
    final savedContentLength = _upgraded.contentLength;
    final savedCookies = List<Cookie>.from(_upgraded.cookies);

    HttpClientResponse response;
    try {
      response = await _upgraded.close();
    } catch (error, stack) {
      if (_hasBody || _aborted) {
        if (!_done.isCompleted) _done.completeError(error, stack);
        rethrow;
      }
      try {
        final fallback = await _replayHttp(
          savedHeaders: savedHeaders,
          savedFollowRedirects: savedFollowRedirects,
          savedMaxRedirects: savedMaxRedirects,
          savedPersistentConnection: savedPersistentConnection,
          savedBufferOutput: savedBufferOutput,
          savedContentLength: savedContentLength,
          savedCookies: savedCookies,
        );
        _markFailed(_originalUrl);
        networkPolicyObserver?.call(_originalUrl, _originalUrl);
        if (!_done.isCompleted) _done.complete(fallback);
        return fallback;
      } catch (_) {
        if (!_done.isCompleted) _done.completeError(error, stack);
        rethrow;
      }
    }

    final shouldTryHttp =
        !_hasBody &&
        !_aborted &&
        response.statusCode >= 400 &&
        response.statusCode != HttpStatus.requestedRangeNotSatisfiable;
    if (shouldTryHttp) {
      try {
        final fallback = await _replayHttp(
          savedHeaders: savedHeaders,
          savedFollowRedirects: savedFollowRedirects,
          savedMaxRedirects: savedMaxRedirects,
          savedPersistentConnection: savedPersistentConnection,
          savedBufferOutput: savedBufferOutput,
          savedContentLength: savedContentLength,
          savedCookies: savedCookies,
        );
        if (fallback.statusCode < 400) {
          unawaited(response.drain<void>().catchError((Object _) {}));
          _markFailed(_originalUrl);
          networkPolicyObserver?.call(_originalUrl, _originalUrl);
          if (!_done.isCompleted) _done.complete(fallback);
          return fallback;
        }
        unawaited(fallback.drain<void>().catchError((Object _) {}));
      } on Object {
        // Plain HTTP unreachable or timed out: return the HTTPS response as-is.
      }
    }

    if (!_done.isCompleted) _done.complete(response);
    return response;
  }

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {
    _aborted = true;
    _active.abort(exception, stackTrace);
  }

  @override
  bool get bufferOutput => _upgraded.bufferOutput;
  @override
  set bufferOutput(bool value) => _upgraded.bufferOutput = value;

  @override
  int get contentLength => _upgraded.contentLength;
  @override
  set contentLength(int value) => _upgraded.contentLength = value;

  @override
  bool get followRedirects => _upgraded.followRedirects;
  @override
  set followRedirects(bool value) => _upgraded.followRedirects = value;

  @override
  int get maxRedirects => _upgraded.maxRedirects;
  @override
  set maxRedirects(int value) => _upgraded.maxRedirects = value;

  @override
  bool get persistentConnection => _upgraded.persistentConnection;
  @override
  set persistentConnection(bool value) =>
      _upgraded.persistentConnection = value;

  @override
  Encoding get encoding => _upgraded.encoding;
  @override
  set encoding(Encoding value) => _upgraded.encoding = value;

  @override
  HttpHeaders get headers => _upgraded.headers;

  @override
  List<Cookie> get cookies => _upgraded.cookies;

  @override
  HttpConnectionInfo? get connectionInfo => _active.connectionInfo;

  @override
  String get method => _upgraded.method;

  @override
  Uri get uri => _upgraded.uri;

  @override
  Future<HttpClientResponse> get done => _done.future;

  @override
  void add(List<int> data) {
    _hasBody = true;
    _upgraded.add(data);
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    _hasBody = true;
    _upgraded.addError(error, stackTrace);
  }

  @override
  Future addStream(Stream<List<int>> stream) {
    _hasBody = true;
    return _upgraded.addStream(stream);
  }

  @override
  Future flush() => _upgraded.flush();

  @override
  void write(Object? object) {
    _hasBody = true;
    _upgraded.write(object);
  }

  @override
  void writeAll(Iterable objects, [String separator = '']) {
    _hasBody = true;
    _upgraded.writeAll(objects, separator);
  }

  @override
  void writeCharCode(int charCode) {
    _hasBody = true;
    _upgraded.writeCharCode(charCode);
  }

  @override
  void writeln([Object? object = '']) {
    _hasBody = true;
    _upgraded.writeln(object);
  }
}
