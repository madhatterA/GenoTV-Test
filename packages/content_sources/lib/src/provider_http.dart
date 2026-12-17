import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:io';
import 'dart:typed_data';

import 'package:core/core.dart';

import 'content_source_failure.dart';

/// Zone key set by [ResilientHttpScheduler]-backed callers so [ProviderHttp]
/// does not layer its legacy 2-attempt retry beneath the scheduler's hard cap.
const Object providerHttpNoInternalRetryZoneKey =
    #_genotvProviderHttpNoInternalRetry;

class ProviderHttp {
  ProviderHttp([
    HttpClient? client,
    BackupRouter? router,
    this._bodyTimeout = const Duration(seconds: 30),
  ]) : _client = client ?? _newClient(),
       _router = router ?? BackupRouter();

  final Duration _bodyTimeout;

  /// Direct first, backup proxy on failure (see [BackupRouter]).
  final BackupRouter _router;

  static HttpClient _newClient() => HttpClient()
    ..connectionTimeout = const Duration(seconds: 30)
    ..userAgent = 'Mozilla/5.0';

  HttpClient _client;

  /// Verbose-log builds only: set by the composition, like InputTiming.logger.
  static AppLogger? requestLog;

  /// Never logs the query (it can hold an API key). Fast successes are not
  /// logged; a host is only when it took over 3 s or failed.
  static void _logRequest(
    String method,
    Uri uri,
    String outcome,
    int ms, {
    bool redactLastPathSegment = false,
  }) {
    final log = requestLog;
    if (log == null) return;
    if (ms <= 3000 && outcome == '200') {
      return;
    }
    final segments = uri.pathSegments.toList();
    if (redactLastPathSegment) {
      final index = segments.lastIndexWhere((segment) => segment.isNotEmpty);
      if (index >= 0) segments[index] = '*';
    }
    final path = redactLastPathSegment
        ? uri.replace(pathSegments: segments).path
        : uri.path;
    log
        .scoped('http')
        .debug('http $method ${uri.host}$path -> $outcome in $ms ms');
  }

  Future<String?> getText(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
  }) => _request(
    'GET',
    uri,
    headers: headers,
    allowNotFound: allowNotFound,
    redactLastPathSegment: redactLastPathSegment,
  );

  Future<Object?> getJson(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
  }) => getJsonWithCancel(
    uri,
    headers: headers,
    allowNotFound: allowNotFound,
    redactLastPathSegment: redactLastPathSegment,
  );

  Future<Object?> getJsonWithCancel(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
    RequestCancelToken? cancel,
    bool retryOnNetworkError = true,
  }) async {
    final body = await _request(
      'GET',
      uri,
      headers: headers,
      allowNotFound: allowNotFound,
      redactLastPathSegment: redactLastPathSegment,
      cancel: cancel,
      retryOnNetworkError: retryOnNetworkError,
    );
    if (body == null) return null;
    try {
      Future<Object?> decodeBody(String payload) =>
          Isolate.run(() => jsonDecode(payload));
      return body.length > 50 * 1024
          ? await decodeBody(body)
          : jsonDecode(body);
    } catch (error) {
      throw ContentSourceFailure.invalidResponse(error);
    }
  }

  /// [setCookies], when given, receives the reply's raw Set-Cookie header values.
  Future<Object?> postForm(
    Uri uri,
    Map<String, String> form, {
    Map<String, String> headers = const {},
    List<String>? setCookies,
    bool redactLastPathSegment = false,
  }) async {
    final body = await _request(
      'POST',
      uri,
      headers: {
        'Content-Type': 'application/x-www-form-urlencoded',
        ...headers,
      },
      body: form.entries
          .map(
            (e) =>
                '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
          )
          .join('&'),
      setCookies: setCookies,
      redactLastPathSegment: redactLastPathSegment,
    );
    try {
      final payload = body!;
      Future<Object?> decodePayload(String payload) =>
          Isolate.run(() => jsonDecode(payload));
      return payload.length > 50 * 1024
          ? await decodePayload(payload)
          : jsonDecode(payload);
    } catch (error) {
      throw ContentSourceFailure.invalidResponse(error);
    }
  }

  Future<Object?> postJson(
    Uri uri,
    Object body, {
    Map<String, String> headers = const {},
  }) async {
    final response = await _request(
      'POST',
      uri,
      headers: {'Content-Type': 'application/json', ...headers},
      body: jsonEncode(body),
    );
    try {
      final payload = response!;
      Future<Object?> decodePayload(String payload) =>
          Isolate.run(() => jsonDecode(payload));
      return payload.length > 50 * 1024
          ? await decodePayload(payload)
          : jsonDecode(payload);
    } catch (error) {
      throw ContentSourceFailure.invalidResponse(error);
    }
  }

  /// Raw response bytes (subtitle files are not always UTF-8).
  Future<Uint8List> getBytes(
    Uri uri, {
    Map<String, String> headers = const {},
  }) async => (await _fetch('GET', uri, headers: headers))!;

  Future<String?> _request(
    String method,
    Uri uri, {
    required Map<String, String> headers,
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
    String? body,
    List<String>? setCookies,
    RequestCancelToken? cancel,
    bool retryOnNetworkError = true,
  }) async {
    final clock = Stopwatch()..start();
    try {
      final bytes = await _fetch(
        method,
        uri,
        headers: headers,
        allowNotFound: allowNotFound,
        redactLastPathSegment: redactLastPathSegment,
        body: body,
        setCookies: setCookies,
        cancel: cancel,
        retryOnNetworkError: retryOnNetworkError,
      );
      if (bytes == null) {
        _logRequest(
          method,
          uri,
          '404',
          clock.elapsedMilliseconds,
          redactLastPathSegment: redactLastPathSegment,
        );
        return null;
      }
      try {
        final text = utf8
            .decode(bytes, allowMalformed: false)
            .replaceFirst('\uFEFF', '');
        _logRequest(
          method,
          uri,
          '200',
          clock.elapsedMilliseconds,
          redactLastPathSegment: redactLastPathSegment,
        );
        return text;
      } on FormatException catch (error) {
        throw ContentSourceFailure.invalidResponse(error);
      }
    } on ContentSourceFailure catch (error) {
      final status = RegExp(r'\bHTTP (\d{3})\b')
          .firstMatch(error.message)
          ?.group(1);
      _logRequest(
        method,
        uri,
        'failed ${error.code}${status == null ? '' : ' HTTP $status'}',
        clock.elapsedMilliseconds,
        redactLastPathSegment: redactLastPathSegment,
      );
      rethrow;
    }
  }

  Future<Uint8List?> _fetch(
    String method,
    Uri uri, {
    required Map<String, String> headers,
    bool allowNotFound = false,
    bool redactLastPathSegment = false,
    String? body,
    List<String>? setCookies,
    RequestCancelToken? cancel,
    bool retryOnNetworkError = true,
  }) async {
    // GET/HEAD are safe to resend once on a fresh connection; POST never.
    // Callers running under ResilientHttpScheduler set retryOnNetworkError: false
    // (or set providerHttpNoInternalRetryZoneKey) so retries are owned
    // exclusively by the scheduler's hard cap.
    final internalRetry =
        retryOnNetworkError &&
        Zone.current[providerHttpNoInternalRetryZoneKey] != true;
    final attempts =
        internalRetry && (method == 'GET' || method == 'HEAD') ? 2 : 1;
    for (var attempt = 1; ; attempt++) {
      if (cancel?.isCancelled == true) {
        throw const RequestCancelledException();
      }
      final clock = Stopwatch()..start();
      try {
        return await _fetchOnce(
          method,
          uri,
          headers: headers,
          allowNotFound: allowNotFound,
          body: body,
          setCookies: setCookies,
          cancel: cancel,
        );
      } on RequestCancelledException {
        rethrow;
      } on ContentSourceFailure catch (error) {
        if (cancel?.isCancelled == true) {
          throw const RequestCancelledException();
        }
        if (error.code != const ContentSourceFailure.network(null).code ||
            attempt >= attempts) {
          rethrow;
        }
        _logRequest(
          method,
          uri,
          'failed ${error.code}',
          clock.elapsedMilliseconds,
          redactLastPathSegment: redactLastPathSegment,
        );
      }
    }
  }

  /// Sends one request and returns its response without following redirects.
  ///
  /// Credential flows must use this method so every redirect can be validated
  /// by the provider before another request is made. The POST body is never
  /// replayed automatically.
  Future<ProviderHttpResponse> sendWithoutRedirects(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    List<int>? body,
    int maxBodyBytes = 4 * 1024 * 1024,
  }) async {
    try {
      // Credential/session traffic goes directly to its validated destination.
      // It must not be relayed through a backup proxy or have redirects hidden.
      final request = await _client.openUrl(method, uri);
      request.followRedirects = false;
      request.headers.set('User-Agent', 'Mozilla/5.0');
      for (final entry in headers.entries) {
        request.headers.set(entry.key, entry.value);
      }
      if (body != null) request.add(body);
      final response = await request.close();
      final bytes = <int>[];
      await for (final chunk in response.timeout(_bodyTimeout)) {
        if (bytes.length + chunk.length > maxBodyBytes) {
          throw const ContentSourceFailure.invalidResponse();
        }
        bytes.addAll(chunk);
      }
      return ProviderHttpResponse(
        statusCode: response.statusCode,
        location: response.headers.value(HttpHeaders.locationHeader),
        contentType: response.headers.contentType?.mimeType,
        setCookies: List<String>.unmodifiable(
          response.headers[HttpHeaders.setCookieHeader] ?? const [],
        ),
        body: Uint8List.fromList(bytes),
      );
    } on ContentSourceFailure {
      rethrow;
    } on Object catch (error) {
      _client.close();
      _client = _newClient();
      throw ContentSourceFailure.network(error);
    }
  }

  Future<Uint8List?> _fetchOnce(
    String method,
    Uri uri, {
    required Map<String, String> headers,
    bool allowNotFound = false,
    String? body,
    List<String>? setCookies,
    RequestCancelToken? cancel,
  }) async {
    if (cancel?.isCancelled == true) {
      throw const RequestCancelledException();
    }
    try {
      final response = await _router.send(
        _client,
        method,
        uri,
        {'User-Agent': 'Mozilla/5.0', ...headers},
        body: body == null ? null : utf8.encode(body),
        cancel: cancel,
      );
      setCookies?.addAll(
        response.headers[HttpHeaders.setCookieHeader] ?? const [],
      );
      if (response.statusCode == 404 && allowNotFound) {
        await response.drain<void>();
        return null;
      }
      if (response.statusCode == 401 || response.statusCode == 403) {
        await response.drain<void>();
        throw ContentSourceFailure.authRequired(
          'The provider rejected the request (HTTP ${response.statusCode}).',
          response.statusCode,
        );
      }
      if (response.statusCode == 404) {
        await response.drain<void>();
        throw const ContentSourceFailure.notFound();
      }
      if (response.statusCode == 429) {
        final retryAfter = parseRetryAfter(
          response.headers.value(HttpHeaders.retryAfterHeader),
        );
        await response.drain<void>();
        throw ContentSourceFailure.quotaReached(429, retryAfter);
      }
      if (response.statusCode >= 400) {
        final retryAfter = parseRetryAfter(
          response.headers.value(HttpHeaders.retryAfterHeader),
        );
        await response.drain<void>();
        throw ContentSourceFailure.unavailable(response.statusCode, retryAfter);
      }
      final bodyFuture = response
          .fold<List<int>>(<int>[], (out, chunk) => out..addAll(chunk))
          .timeout(_bodyTimeout);
      final bytes = cancel == null
          ? await bodyFuture
          : await Future.any<List<int>>([
              bodyFuture,
              cancel.whenCancelled.then<List<int>>((_) {
                bodyFuture.ignore();
                throw const RequestCancelledException();
              }),
            ]);
      return Uint8List.fromList(bytes);
    } on RequestCancelledException {
      rethrow;
    } on ContentSourceFailure {
      rethrow;
    } on FormatException catch (error) {
      throw ContentSourceFailure.invalidResponse(error);
    } on Object catch (error) {
      if (cancel?.isCancelled == true) {
        throw const RequestCancelledException();
      }
      // After a network switch the pooled keep-alive sockets are dead; drop
      // them so the next request starts from a fresh connection.
      _client.close();
      _client = _newClient();
      throw ContentSourceFailure.network(error);
    }
  }

  void close() => _client.close(force: true);
}

/// Response metadata needed by provider-owned, manually validated redirects.
class ProviderHttpResponse {
  const ProviderHttpResponse({
    required this.statusCode,
    required this.body,
    this.location,
    this.contentType,
    this.setCookies = const [],
  });

  final int statusCode;
  final String? location;
  final String? contentType;
  final List<String> setCookies;
  final Uint8List body;
}
