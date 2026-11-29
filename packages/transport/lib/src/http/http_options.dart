import 'dart:io';

import 'package:contracts/contracts.dart';

/// Headers sent to the origin: the user's custom headers, overridden by the
/// ones the source itself supplies (SourceSpec wins per request).
Map<String, String> originHeaders(SourceSpec spec, TransportOptions options) {
  final own = {for (final k in spec.headers.keys) k.toLowerCase()};
  return {
    for (final e in options.headers.entries)
      if (!own.contains(e.key.toLowerCase())) e.key: e.value,
    ...spec.headers,
  };
}

/// The proxy URL, or null for none. Only an http(s) proxy is supported on the
/// HTTP path (Dart's HttpClient and aria2 have no SOCKS); anything else
/// surfaces as a typed failure instead of being ignored.
Uri? httpProxy(TransportOptions options) {
  if (options.proxy.isEmpty) return null;
  final uri = Uri.tryParse(options.proxy);
  if (uri == null || !uri.hasAuthority || uri.host.isEmpty) {
    throw TransportFailure.httpUnreachable(
      cause: 'invalid proxy "${options.proxy}"',
    );
  }
  if (uri.scheme != 'http' && uri.scheme != 'https') {
    throw TransportFailure.httpUnreachable(
      cause: 'proxy scheme "${uri.scheme}" is not supported for HTTP sources',
    );
  }
  return uri;
}

/// Without a user setting a dead address fails after this many seconds, not
/// after the OS TCP timeout (75 s on Apple systems, log 2026-11-09 APP-05).
const int defaultConnectTimeoutSeconds = 8;

int connectTimeoutOf(TransportOptions options) => options.connectTimeoutSeconds > 0
    ? options.connectTimeoutSeconds
    : defaultConnectTimeoutSeconds;

/// Applies the user-agent, proxy, TLS and connect-timeout settings to the
/// client that reaches the origin (the origin lane's).
HttpClient configureOriginClient(HttpClient client, TransportOptions options) {
  if (options.userAgent.isNotEmpty) client.userAgent = options.userAgent;
  client.connectionTimeout = Duration(seconds: connectTimeoutOf(options));
  final proxy = httpProxy(options);
  if (proxy != null) {
    client.findProxy = (_) => 'PROXY ${proxy.host}:${proxy.port}';
    if (proxy.userInfo.isNotEmpty) {
      final parts = proxy.userInfo.split(':');
      client.addProxyCredentials(
        proxy.host,
        proxy.port,
        '',
        HttpClientBasicCredentials(
          Uri.decodeComponent(parts.first),
          Uri.decodeComponent(parts.skip(1).join(':')),
        ),
      );
    }
  }
  if (!options.verifyTls) client.badCertificateCallback = (_, _, _) => true;
  return client;
}

int _lowestLimit(int a, int b) => a <= 0 ? b : (b <= 0 ? a : (a < b ? a : b));

/// The download cap in bytes per second (0 = none): the lower of the stream's and the global limit. The
/// origin lane paces every origin byte to it; aria2 gets it as `max-download-limit` on its loopback download.
int downloadLimit(TransportOptions options) => _lowestLimit(
  options.streamDownloadBytesPerSecond,
  options.globalDownloadBytesPerSecond,
);

/// aria2 per-download options for a window download (limits, timeouts, tries). Empty values leave aria2's
/// own defaults. Connections are not set here: a window is one loopback connection
/// (`aria2StreamingOptions`).
Map<String, String> aria2TransferOptions(TransportOptions options) {
  final limit = downloadLimit(options);
  return {
    if (options.connectTimeoutSeconds > 0) ...{
      'connect-timeout': '${options.connectTimeoutSeconds}',
      'timeout': '${options.connectTimeoutSeconds}',
    },
    if (options.retryCount > 0) 'max-tries': '${options.retryCount + 1}',
    if (limit > 0) 'max-download-limit': '$limit',
  };
}
