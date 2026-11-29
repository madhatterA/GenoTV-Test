import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:io';
import 'dart:typed_data';

import 'package:core/core.dart';

import 'content_source_failure.dart';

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
  }) async {
    final body = await getText(
      uri,
      headers: headers,
      allowNotFound: allowNotFound,
      redactLastPathSegment: redactLastPathSegment,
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
  }) async {
    final clock = Stopwatch()..start();
    try {
      final bytes = await _fetch(
        method,
        uri,
        headers: headers,
        allowNotFound: allowNotFound,
        body: body,
        setCookies: setCookies,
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
      _logRequest(
        method,
        uri,
        'failed ${error.code}',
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
    String? body,
    List<String>? setCookies,
  }) async {
    // GET/HEAD are safe to resend once on a fresh connection; POST never.
    final attempts = method == 'GET' || method == 'HEAD' ? 2 : 1;
    for (var attempt = 1; ; attempt++) {
      final clock = Stopwatch()..start();
      try {
        return await _fetchOnce(
          method,
          uri,
          headers: headers,
          allowNotFound: allowNotFound,
          body: body,
          setCookies: setCookies,
        );
      } on ContentSourceFailure catch (error) {
        if (error.code != const ContentSourceFailure.network(null).code ||
            attempt >= attempts) {
          rethrow;
        }
        _logRequest(
          method,
          uri,
          'failed ${error.code}',
          clock.elapsedMilliseconds,
        );
      }
    }
  }

  Future<Uint8List?> _fetchOnce(
    String method,
    Uri uri, {
    required Map<String, String> headers,
    bool allowNotFound = false,
    String? body,
    List<String>? setCookies,
  }) async {
    try {
      final response = await _router.send(_client, method, uri, {
        'User-Agent': 'Mozilla/5.0',
        ...headers,
      }, body: body == null ? null : utf8.encode(body));
      setCookies?.addAll(
        response.headers[HttpHeaders.setCookieHeader] ?? const [],
      );
      if (response.statusCode == 404 && allowNotFound) {
        await response.drain<void>();
        return null;
      }
      if (response.statusCode == 401 || response.statusCode == 403) {
        throw const ContentSourceFailure.authRequired();
      }
      if (response.statusCode == 404) {
        throw const ContentSourceFailure.notFound();
      }
      if (response.statusCode == 429) {
        throw const ContentSourceFailure.quotaReached(429);
      }
      if (response.statusCode >= 400) {
        throw ContentSourceFailure.unavailable(response.statusCode);
      }
      final bytes = await response
          .fold<List<int>>(<int>[], (out, chunk) => out..addAll(chunk))
          .timeout(_bodyTimeout);
      return Uint8List.fromList(bytes);
    } on ContentSourceFailure {
      rethrow;
    } on FormatException catch (error) {
      throw ContentSourceFailure.invalidResponse(error);
    } on Object catch (error) {
      // After a network switch the pooled keep-alive sockets are dead; drop
      // them so the next request starts from a fresh connection.
      _client.close();
      _client = _newClient();
      throw ContentSourceFailure.network(error);
    }
  }

  void close() => _client.close(force: true);
}
