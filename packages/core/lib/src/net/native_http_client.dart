import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// HTTP transport backend selected for the current runtime platform.
///
/// Empirical Iran-ISP probing (`research/iran-network.md`) proved that QUIC/H3
/// is blocked and HTTP/2 multiplexing (enforced by `CronetClient` on Android
/// and `CupertinoClient` on Apple) suffers 80%–100% loss without VPN, while
/// HTTP/1.1 `keep-alive` suffers 40%–50% loss. All platforms therefore use
/// `dart:io` [IOClient] over HTTP/1.1 with `Connection: close`
/// (`persistentConnection = false`).
enum NativeHttpBackend {
  /// Disabled legacy Apple `NSURLSession` backend (kept only for enum stability).
  cupertino,

  /// Disabled legacy Android Chromium Cronet backend (kept only for enum stability).
  cronet,

  /// `dart:io` [IOClient] over HTTP/1.1 with `Connection: close` (all platforms).
  io,
}

/// Configuration passed to [createNativeHttpClient].
final class NativeHttpClientConfig {
  const NativeHttpClientConfig({
    this.connectTimeout = const Duration(seconds: 5),
    this.idleTimeout = const Duration(seconds: 30),
    this.maxConnectionsPerHost = 8,
    this.userAgent,
    this.useCache = true,
    this.autoUncompress = true,
    this.persistentConnection = false,
  });

  final Duration connectTimeout;
  final Duration idleTimeout;
  final int maxConnectionsPerHost;
  final String? userAgent;
  final bool useCache;
  final bool autoUncompress;

  /// When `false` (the default), every outgoing request sets
  /// `persistentConnection = false` and `Connection: close` so each request
  /// uses a fresh HTTP/1.1 TCP+TLS connection and never accumulates bytes
  /// across keep-alive sockets.
  final bool persistentConnection;
}

/// Signature for overriding [createNativeHttpClient] in tests.
typedef NativeHttpClientFactory =
    http.Client Function(NativeHttpClientConfig config);

/// Optional test hook overriding HTTP client creation across packages.
@visibleForTesting
NativeHttpClientFactory? nativeHttpClientFactoryOverride;

/// True when running inside the headless `flutter test` VM harness.
bool get isHeadlessFlutterTest =>
    Platform.environment.containsKey('FLUTTER_TEST');

/// Always returns [NativeHttpBackend.io] across all platforms (Android, iOS,
/// macOS, Windows, Linux, tvOS, and headless tests) so HTTP/1.1 with
/// `Connection: close` is honored consistently everywhere.
NativeHttpBackend resolveNativeHttpBackend({
  String? operatingSystem,
  bool? isTest,
}) => NativeHttpBackend.io;

/// `dart:io` [IOClient] subclass that enforces HTTP/1.1 `Connection: close`
/// (`persistentConnection = false`) on every outgoing request when
/// [persistentConnection] is `false`.
final class ClosingIoClient extends IOClient {
  ClosingIoClient(super.inner, {this.persistentConnection = false});

  final bool persistentConnection;

  @override
  Future<IOStreamedResponse> send(http.BaseRequest request) {
    if (!persistentConnection) {
      request.persistentConnection = false;
      request.headers[HttpHeaders.connectionHeader] = 'close';
    }
    return super.send(request);
  }
}

/// Builds the unified `dart:io` [IOClient] used across all platforms.
///
/// Configured for HTTP/1.1 with `persistentConnection = false` and
/// `Connection: close` by default so fresh TCP+TLS sockets overlap across up to
/// [NativeHttpClientConfig.maxConnectionsPerHost] concurrent slots without
/// triggering per-flow DPI byte caps.
http.Client createIoHttpClient(NativeHttpClientConfig config) {
  final io = HttpClient()
    ..connectionTimeout = config.connectTimeout
    ..idleTimeout = config.persistentConnection
        ? config.idleTimeout
        : Duration.zero
    ..maxConnectionsPerHost = config.maxConnectionsPerHost
    ..autoUncompress = config.autoUncompress;
  final userAgent = config.userAgent;
  if (userAgent != null && userAgent.isNotEmpty) {
    io.userAgent = userAgent;
  }
  return ClosingIoClient(
    io,
    persistentConnection: config.persistentConnection,
  );
}

/// Creates the unified `dart:io` HTTP/1.1 [http.Client] across all OSes
/// (Android, iOS, macOS, Windows, tvOS, Linux) with `Connection: close`
/// (`persistentConnection = false`) enabled by default.
http.Client createNativeHttpClient({
  Duration connectTimeout = const Duration(seconds: 5),
  Duration idleTimeout = const Duration(seconds: 30),
  int maxConnectionsPerHost = 8,
  String? userAgent,
  bool useCache = true,
  bool autoUncompress = true,
  bool persistentConnection = false,
  @visibleForTesting void Function(Object error, StackTrace stack)? onFallback,
}) {
  final config = NativeHttpClientConfig(
    connectTimeout: connectTimeout,
    idleTimeout: idleTimeout,
    maxConnectionsPerHost: maxConnectionsPerHost,
    userAgent: userAgent,
    useCache: useCache,
    autoUncompress: autoUncompress,
    persistentConnection: persistentConnection,
  );
  final override = nativeHttpClientFactoryOverride;
  if (override != null) {
    return override(config);
  }
  return createIoHttpClient(config);
}
