import 'dart:io';

import 'package:cronet_http/cronet_http.dart';
import 'package:cupertino_http/cupertino_http.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// Native HTTP transport backend selected for the current runtime platform.
enum NativeHttpBackend {
  /// Apple `NSURLSession` via `cupertino_http` (HTTP/2, HTTP/3/QUIC, TLS 1.3,
  /// 0-RTT, and OS proxy/VPN handling on macOS, iOS, and tvOS).
  cupertino,

  /// Chromium Cronet via `cronet_http` (HTTP/2, HTTP/3/QUIC, TLS 1.3, 0-RTT,
  /// and Brotli on Android).
  cronet,

  /// `dart:io` [IOClient] fallback (Windows, Linux, and headless `flutter test`).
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
  });

  final Duration connectTimeout;
  final Duration idleTimeout;
  final int maxConnectionsPerHost;
  final String? userAgent;
  final bool useCache;
  final bool autoUncompress;
}

/// Signature for overriding [createNativeHttpClient] in tests.
typedef NativeHttpClientFactory =
    http.Client Function(NativeHttpClientConfig config);

/// Optional test hook overriding native HTTP client creation across packages.
@visibleForTesting
NativeHttpClientFactory? nativeHttpClientFactoryOverride;

/// True when running inside the headless `flutter test` VM harness where native
/// Objective-C/JNI HTTP plugins are not loaded.
bool get isHeadlessFlutterTest =>
    Platform.environment.containsKey('FLUTTER_TEST');

/// Selects the [NativeHttpBackend] for [operatingSystem] (defaults to
/// [Platform.operatingSystem]).
///
/// In headless `flutter test` runs ([isTest] defaults to
/// [isHeadlessFlutterTest]), this always returns [NativeHttpBackend.io] so unit
/// tests never crash loading native Objective-C or JNI bindings.
NativeHttpBackend resolveNativeHttpBackend({
  String? operatingSystem,
  bool? isTest,
}) {
  if (isTest ?? isHeadlessFlutterTest) {
    return NativeHttpBackend.io;
  }
  return switch (operatingSystem ?? Platform.operatingSystem) {
    'macos' || 'ios' || 'tvos' => NativeHttpBackend.cupertino,
    'android' => NativeHttpBackend.cronet,
    _ => NativeHttpBackend.io,
  };
}

/// Builds a [CupertinoClient] backed by Apple's `NSURLSession` for HTTP/2,
/// HTTP/3 (QUIC), TLS 1.3, 0-RTT, and OS proxy/VPN handling.
http.Client _createCupertinoClient(NativeHttpClientConfig config) {
  final sessionConfig = config.useCache
      ? URLSessionConfiguration.defaultSessionConfiguration()
      : URLSessionConfiguration.ephemeralSessionConfiguration();
  sessionConfig
    ..timeoutIntervalForRequest = config.connectTimeout
    ..httpMaximumConnectionsPerHost = config.maxConnectionsPerHost
    ..waitsForConnectivity = false
    ..allowsCellularAccess = true
    ..allowsConstrainedNetworkAccess = true
    ..allowsExpensiveNetworkAccess = true;
  final userAgent = config.userAgent;
  if (userAgent != null && userAgent.isNotEmpty) {
    sessionConfig.httpAdditionalHeaders = <String, String>{
      'User-Agent': userAgent,
    };
  }
  return CupertinoClient.fromSessionConfiguration(sessionConfig);
}

/// Builds a [CronetClient] backed by Chromium Cronet with HTTP/2, QUIC/HTTP/3,
/// and Brotli enabled.
http.Client _createCronetClient(NativeHttpClientConfig config) {
  final engine = CronetEngine.build(
    cacheMode: config.useCache ? CacheMode.memory : CacheMode.disabled,
    cacheMaxSize: config.useCache ? 4 * 1024 * 1024 : null,
    enableHttp2: true,
    enableQuic: true,
    enableBrotli: true,
    userAgent: config.userAgent,
  );
  return CronetClient.fromCronetEngine(engine, closeEngine: true);
}

/// Builds the [IOClient] fallback used on Windows, Linux, headless tests, and
/// if a native HTTP plugin fails to initialize at runtime.
http.Client createIoHttpClient(NativeHttpClientConfig config) {
  final io = HttpClient()
    ..connectionTimeout = config.connectTimeout
    ..idleTimeout = config.idleTimeout
    ..maxConnectionsPerHost = config.maxConnectionsPerHost
    ..autoUncompress = config.autoUncompress;
  final userAgent = config.userAgent;
  if (userAgent != null && userAgent.isNotEmpty) {
    io.userAgent = userAgent;
  }
  return IOClient(io);
}

/// Creates a platform-aware [http.Client] supporting HTTP/2, HTTP/3 (QUIC),
/// and 0-RTT on Apple platforms (`cupertino_http`) and Android (`cronet_http`),
/// with a clean [IOClient] fallback on desktop/headless test runs.
http.Client createNativeHttpClient({
  Duration connectTimeout = const Duration(seconds: 5),
  Duration idleTimeout = const Duration(seconds: 30),
  int maxConnectionsPerHost = 8,
  String? userAgent,
  bool useCache = true,
  bool autoUncompress = true,
  @visibleForTesting void Function(Object error, StackTrace stack)? onFallback,
}) {
  final config = NativeHttpClientConfig(
    connectTimeout: connectTimeout,
    idleTimeout: idleTimeout,
    maxConnectionsPerHost: maxConnectionsPerHost,
    userAgent: userAgent,
    useCache: useCache,
    autoUncompress: autoUncompress,
  );
  final override = nativeHttpClientFactoryOverride;
  if (override != null) {
    return override(config);
  }
  final backend = resolveNativeHttpBackend();
  switch (backend) {
    case NativeHttpBackend.cupertino:
      try {
        return _createCupertinoClient(config);
      } on Object catch (error, stack) {
        onFallback?.call(error, stack);
        return createIoHttpClient(config);
      }
    case NativeHttpBackend.cronet:
      try {
        return _createCronetClient(config);
      } on Object catch (error, stack) {
        onFallback?.call(error, stack);
        return createIoHttpClient(config);
      }
    case NativeHttpBackend.io:
      return createIoHttpClient(config);
  }
}
