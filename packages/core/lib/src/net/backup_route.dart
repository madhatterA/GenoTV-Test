import 'dart:async';
import 'dart:io';

import 'cancel_token.dart';
import 'geno_routes.dart';
import 'route_table.dart';

/// Provider proxy, with a direct-server door when Cloudflare is unavailable.
final Uri builtInBackupProxy = Uri.parse('https://proxy.genotv.net');
final Uri directBackupProxy = Uri.parse('https://direct.genotv.net/p');

Uri? _proxyOverride;

/// The proxy in use: the user's Title API "proxy" domain, else the built-in.
Uri get backupProxy => _proxyOverride ?? builtInBackupProxy;
set backupProxyOverride(Uri? value) => _proxyOverride = value;

const Duration directHeaderDeadline = Duration(seconds: 3);
const Duration idempotentPostDirectDeadline = Duration(seconds: 4);
const Duration _routeTimeout = Duration(seconds: 30);

/// Wait for response headers of an idempotent request (GET/HEAD); a dead
/// request is then resent on a fresh connection by the caller.
const Duration idempotentHeaderTimeout = Duration(seconds: 12);

final RegExp _mediaPath = RegExp(
  r'\.(mp4|mkv|avi|mov|webm|m4v|wmv|flv|ts|m2ts|m4s|m3u8?|mpd|'
  r'mp3|aac|m4a|flac|ogg|opus|wav|ac3|eac3|dts|mka)$',
  caseSensitive: false,
);

/// Video/audio never goes through the proxy: media file extensions and any
/// Range/If-Range request stay direct (the server refuses them too).
bool isMediaRequest(Uri uri, Map<String, String> headers) =>
    _mediaPath.hasMatch(uri.path) ||
    headers.keys.any((k) {
      final key = k.toLowerCase();
      return key == 'range' || key == 'if-range';
    });

/// `https://host/path?q` → `PROXY/host/path?q` (raw query unchanged). Null
/// when the proxy cannot express the target (non-https, explicit port).
Uri? proxyUriFor(Uri target, {Uri? proxy}) {
  final base = proxy ?? backupProxy;
  if (target.scheme != 'https' || target.hasPort && target.port != 443) {
    return null;
  }
  final path = target.path.isEmpty ? '/' : target.path;
  final query = target.hasQuery ? '?${target.query}' : '';
  return Uri.parse('${base.origin}${base.path}/${target.host}$path$query');
}

/// Maps a proxy URL (a same-origin redirect the proxy rewrote to its own
/// path, `/host/...`) back to the provider URL it stands for; the provider
/// keeps [original]'s scheme.
Uri _unproxied(Uri uri, Uri proxy, Uri original) {
  if (uri.origin != proxy.origin) return uri;
  final segments = uri.pathSegments.skip(proxy.pathSegments.length).toList();
  if (segments.isEmpty) return uri;
  final query = uri.hasQuery ? '?${uri.query}' : '';
  return Uri.parse(
    '${original.scheme}://${segments.first}/${segments.skip(1).join('/')}$query',
  );
}

const Set<String> _credentialHeaders = {
  'authorization',
  'cookie',
  'proxy-authorization',
};

/// Walks the route table (ROUTE_CHECK_PLAN.md 2.5). Each host is a target
/// with the routes `direct`, `proxy`, and `directProxy` in preference order. A route known to work goes first, an
/// untested one next, a failed one last, so a known-blocked direct goes to
/// the proxy at once and a known-good one never touches it.
/// - GET/HEAD: routes in table order; `direct` waits [deadline] for response
///   headers when another route follows, a network error or no headers moves
///   on. HTTP errors are real answers. Every try feeds the table;
/// - POST: a known route is used as is; an untested direct gets a HEAD
///   reachability probe first; the POST is sent exactly once;
/// - media and Range requests are direct only, never the proxy;
/// - redirects are followed here, each hop routed on its own, credentials
///   dropped when the origin changes.
class BackupRouter {
  BackupRouter({
    Uri? proxy,
    this.deadline = directHeaderDeadline,
    Duration? idempotentPostDeadline,
    this.routeTimeout = _routeTimeout,
    this.idempotentTimeout = idempotentHeaderTimeout,
    Uri? Function(Uri target)? proxyUriOf,
    RouteTable? table,
    void Function(String target, String route)? onRouteFailed,
    this.retryFailedAfter = const Duration(minutes: 10),
    DateTime Function()? now,
  }) : _proxy = proxy,
       idempotentPostDeadline =
           idempotentPostDeadline ??
           (deadline == directHeaderDeadline
               ? idempotentPostDirectDeadline
               : deadline),
       _proxyUriOf = proxyUriOf,
       table = table ?? RouteTable(),
       _now = now ?? DateTime.now {
    _failed = onRouteFailed ?? (t, r) => this.table.markFailed(t, r);
  }

  /// What is known about each host's routes; shared with the checker.
  final RouteTable table;
  late final void Function(String target, String route) _failed;
  final DateTime Function() _now;

  /// Until provider checks exist (RC6) nothing but live use updates a host,
  /// so a failed `direct` is tried again (with the short [deadline]) after this.
  final Duration retryFailedAfter;

  final Uri? _proxy;
  Uri get proxy => _proxy ?? backupProxy;
  final Duration deadline;

  /// Direct-route connect/header deadline for explicitly opted-in read-only
  /// `POST` requests (`idempotent: true`) before failing over to proxy.
  final Duration idempotentPostDeadline;

  /// Header wait for non-idempotent requests (POST).
  final Duration routeTimeout;

  /// Header wait for GET/HEAD on the routes that have no shorter [deadline].
  final Duration idempotentTimeout;

  /// Tests map local http targets; production uses [proxyUriFor].
  final Uri? Function(Uri target)? _proxyUriOf;

  Uri? _viaProxy(Uri target) =>
      (_proxyUriOf ?? (t) => proxyUriFor(t, proxy: proxy))(target);

  Future<HttpClientResponse> send(
    HttpClient client,
    String method,
    Uri uri,
    Map<String, String> headers, {
    List<int>? body,
    bool followRedirects = true,
    int maxRedirects = 5,
    RequestCancelToken? cancel,
    bool idempotent = false,
  }) async {
    var current = uri;
    var currentMethod = method;
    var currentBody = body;
    var currentHeaders = Map<String, String>.of(headers);
    for (var hop = 0; ; hop++) {
      if (cancel?.isCancelled == true) {
        throw const RequestCancelledException();
      }
      final (:response, :sentTo) = await _route(
        client,
        currentMethod,
        current,
        currentHeaders,
        currentBody,
        cancel: cancel,
        idempotent: idempotent,
      );
      final location = response.headers.value(HttpHeaders.locationHeader);
      if (!followRedirects ||
          !response.isRedirect ||
          location == null ||
          hop >= maxRedirects) {
        return response;
      }
      await response.drain<void>();
      // The proxy sends same-origin redirects as its own `/host/...` path:
      // resolve against the URL actually requested, then map back.
      final resolved = sentTo.resolve(location);
      final next = _unproxied(
        _unproxied(resolved, directBackupProxy, current),
        proxy,
        current,
      );
      if (next.origin != current.origin) {
        currentHeaders = {
          for (final e in currentHeaders.entries)
            if (!_credentialHeaders.contains(e.key.toLowerCase()))
              e.key: e.value,
        };
      }
      final status = response.statusCode;
      if (status == 303 ||
          (currentMethod == 'POST' && (status == 301 || status == 302))) {
        currentMethod = 'GET';
        currentBody = null;
      }
      current = next;
    }
  }

  Future<({HttpClientResponse response, Uri sentTo})> _route(
    HttpClient client,
    String method,
    Uri uri,
    Map<String, String> headers,
    List<int>? body, {
    RequestCancelToken? cancel,
    bool idempotent = false,
  }) async {
    if (cancel?.isCancelled == true) {
      throw const RequestCancelledException();
    }
    final viaProxy = _viaProxy(uri);
    final viaDirectProxy = _proxyUriOf == null
        ? proxyUriFor(uri, proxy: directBackupProxy)
        : null;
    final canFailover = method == 'GET' || method == 'HEAD' || idempotent;
    final limit = canFailover ? idempotentTimeout : routeTimeout;
    if (isMediaRequest(uri, headers) || viaProxy == null) {
      return (
        response: await _open(
          client,
          method,
          uri,
          headers,
          body,
          limit,
          cancel: cancel,
        ),
        sentTo: uri,
      );
    }
    final key = uri.authority;
    final order = _order(key, includeDirectProxy: viaDirectProxy != null);
    final retry =
        order.first == 'direct' &&
        table.stateOf(key, 'direct').result != RouteResult.working;
    if (canFailover) {
      final directLimit = method == 'GET' || method == 'HEAD'
          ? deadline
          : idempotentPostDeadline;
      Object? last;
      for (var i = 0; i < order.length; i++) {
        if (cancel?.isCancelled == true) {
          throw const RequestCancelledException();
        }
        final route = order[i];
        final target = route == 'direct'
            ? uri
            : route == 'directProxy'
            ? viaDirectProxy!
            : viaProxy;
        final attemptCancel = RequestCancelToken();
        final unlink = cancel?.onCancel(attemptCancel.cancel);
        try {
          final response = await _open(
            client,
            method,
            target,
            headers,
            body,
            route == 'direct' && i < order.length - 1 ? directLimit : limit,
            cancel: attemptCancel,
          );
          table.confirm(key, route);
          return (response: response, sentTo: target);
        } on RequestCancelledException {
          if (cancel?.isCancelled == true) rethrow;
          rethrow;
        } on Object catch (error) {
          attemptCancel.cancel();
          if (cancel?.isCancelled == true) {
            throw const RequestCancelledException();
          }
          if (!_isNetwork(error)) rethrow;
          _failed(key, route);
          if (idempotent && route == 'direct') {
            table.demoteOnIdempotentFailure(key, route);
          }
          last = error;
        } finally {
          unlink?.call();
        }
      }
      throw last!;
    }
    // POST (or any method with side effects): never sent twice. The route is
    // chosen before sending; only an untested direct is probed with a HEAD.
    var useDirect = order.first == 'direct';
    if (useDirect && retry && order.length > 1) {
      try {
        final probe = await _open(
          client,
          'HEAD',
          uri,
          headers,
          null,
          deadline,
          cancel: cancel,
        );
        await probe.drain<void>();
        table.confirm(key, 'direct');
      } on RequestCancelledException {
        rethrow;
      } on Object catch (error) {
        if (cancel?.isCancelled == true) {
          throw const RequestCancelledException();
        }
        if (!_isNetwork(error)) rethrow;
        _failed(key, 'direct');
        useDirect = false;
      }
    }
    final chosen = useDirect
        ? 'direct'
        : (order.first == 'direct' ? order.skip(1).first : order.first);
    final target = chosen == 'direct'
        ? uri
        : chosen == 'directProxy'
        ? viaDirectProxy!
        : viaProxy;
    final response = await _open(
      client,
      method,
      target,
      headers,
      body,
      routeTimeout,
      cancel: cancel,
    );
    table.confirm(key, chosen);
    return (response: response, sentTo: target);
  }

  /// The routes of [key] in the order to try. A host whose direct route
  /// failed long enough ago ([retryFailedAfter]) gets it back in front.
  List<String> _order(String key, {required bool includeDirectProxy}) {
    if (!table.has(key)) {
      table.define(key, [
        'direct',
        'proxy',
        if (includeDirectProxy) 'directProxy',
      ]);
    }
    if (includeDirectProxy && !table.routesFor(key).contains('directProxy')) {
      table.define(key, ['direct', 'proxy', 'directProxy']);
    }
    final order = table
        .routesFor(key)
        .where((route) => includeDirectProxy || route != 'directProxy')
        .toList();
    final direct = table.stateOf(key, 'direct');
    final at = direct.checkedAt;
    if (order.length > 1 &&
        order.first != 'direct' &&
        direct.result != RouteResult.untested &&
        at != null &&
        _now().difference(at) >= retryFailedAfter) {
      return ['direct', ...order.where((r) => r != 'direct')];
    }
    return order;
  }

  static bool _isNetwork(Object error) =>
      error is TimeoutException ||
      error is SocketException ||
      error is TlsException ||
      error is HttpException ||
      error is OSError;

  /// Opens [uri] and waits for response headers within [limit]; on timeout
  /// or cancellation the request is aborted (a connect still pending is aborted
  /// on arrival).
  static Future<HttpClientResponse> _open(
    HttpClient client,
    String method,
    Uri uri,
    Map<String, String> headers,
    List<int>? body,
    Duration limit, {
    RequestCancelToken? cancel,
  }) async {
    if (cancel?.isCancelled == true) {
      throw const RequestCancelledException();
    }
    HttpClientRequest? request;
    var abandoned = false;
    final unregister = cancel?.onCancel(() {
      abandoned = true;
      request?.abort();
    });
    Future<HttpClientResponse> run() async {
      final opened = await client.openUrl(method, uri);
      request = opened;
      if (abandoned) {
        opened.abort();
        throw cancel?.isCancelled == true
            ? const RequestCancelledException()
            : TimeoutException('request abandoned', limit);
      }
      opened.followRedirects = false;
      if (isGenoCloseConnectionHost(uri.host)) {
        opened.persistentConnection = false;
        opened.headers.set(HttpHeaders.connectionHeader, 'close');
      }
      for (final e in headers.entries) {
        opened.headers.set(e.key, e.value);
      }
      if (body != null) opened.add(body);
      return opened.close();
    }

    final pending = run();
    try {
      if (cancel == null) {
        return await pending.timeout(limit);
      }
      return await Future.any<HttpClientResponse>([
        pending.timeout(limit),
        cancel.whenCancelled.then<HttpClientResponse>(
          (_) => throw const RequestCancelledException(),
        ),
      ]);
    } on RequestCancelledException {
      abandoned = true;
      request?.abort();
      pending.ignore();
      rethrow;
    } on TimeoutException {
      abandoned = true;
      request?.abort();
      // The abandoned attempt ends in an abort error nobody waits for.
      pending.ignore();
      rethrow;
    } finally {
      unregister?.call();
    }
  }
}
