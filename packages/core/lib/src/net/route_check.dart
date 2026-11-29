import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../logging/app_logger.dart';
import 'backup_route.dart';
import 'route_table.dart';

/// What a check got back.
class CheckResponse {
  const CheckResponse(this.status, this.contentType, this.bytes);

  final int status;
  final String? contentType;
  final List<int> bytes;

  String get text => utf8.decode(bytes, allowMalformed: true);
}

/// Decides if a 200 answer is the real thing and not a filter's block page.
typedef AnswerRule = bool Function(CheckResponse response);

/// The body is exactly [expected] (after trimming).
AnswerRule exactText(String expected) =>
    (r) => r.text.trim() == expected;

/// An image type and the first bytes are a real JPEG (FF D8 FF).
bool jpegBytes(CheckResponse r) =>
    (r.contentType ?? '').startsWith('image/') &&
    r.bytes.length > 3 &&
    r.bytes[0] == 0xFF &&
    r.bytes[1] == 0xD8 &&
    r.bytes[2] == 0xFF;

/// The body is what the provider's own parser accepts: [parse] returns
/// normally, or throws (or returns false), for anything else.
AnswerRule parses(Object? Function(String body) parse) => (r) {
  try {
    return parse(r.text) != false;
  } on Object {
    return false;
  }
};

/// One small real request over one route.
class RouteCheck {
  const RouteCheck({
    required this.target,
    required this.route,
    required this.url,
    required this.rule,
    this.headers = const {},
  });

  final String target;
  final String route;
  final Uri url;
  final AnswerRule rule;
  final Map<String, String> headers;
}

/// The checks of one provider call (planning/ROUTE_CHECK_PLAN.md 2.2): the
/// target is the host's `authority`, the key [BackupRouter] uses; the routes
/// are `direct`, and `proxy` when the proxy can carry the address and
/// [proxy] allows it (a call with a personal key stays direct).
List<RouteCheck> hostChecks(
  Uri url,
  AnswerRule rule, {
  Map<String, String> headers = const {},
  bool proxy = true,
}) {
  final viaProxy = proxy ? proxyUriFor(url) : null;
  final sent = {'User-Agent': 'Mozilla/5.0', ...headers};
  return [
    RouteCheck(
      target: url.authority,
      route: 'direct',
      url: url,
      rule: rule,
      headers: sent,
    ),
    if (viaProxy != null)
      RouteCheck(
        target: url.authority,
        route: 'proxy',
        url: viaProxy,
        rule: rule,
        headers: sent,
      ),
  ];
}

/// Runs checks [concurrency] at a time, each limited to [timeout], and writes
/// the verdicts into [table]: connection failure or no reply in time = no
/// answer; a status other than 200 = blocked; 200 failing the rule = wrong
/// answer; otherwise working, with the time taken.
class RouteRunner {
  RouteRunner(
    this.table, {
    this.concurrency = 6,
    this.timeout = const Duration(seconds: 5),
    this.logger,
    HttpClient Function()? client,
  }) : _newClient = client ?? HttpClient.new;

  static const _maxBody = 64 * 1024;

  final RouteTable table;
  final int concurrency;
  final Duration timeout;
  final AppLogger? logger;
  final HttpClient Function() _newClient;

  Future<void> run(List<RouteCheck> checks) async {
    final watch = Stopwatch()..start();
    final client = _newClient()..connectionTimeout = timeout;
    var next = 0;
    Future<void> worker() async {
      while (next < checks.length) {
        final check = checks[next++];
        final result = await _one(client, check);
        table.record(check.target, check.route, result.$1, ms: result.$2);
      }
    }

    try {
      await Future.wait([
        for (var i = 0; i < concurrency && i < checks.length; i++) worker(),
      ]);
    } finally {
      client.close(force: true);
    }
    logger?.info(
      'routes: checked ${checks.length} in ${watch.elapsedMilliseconds} ms',
    );
  }

  Future<(RouteResult, int?)> _one(HttpClient client, RouteCheck check) async {
    final watch = Stopwatch()..start();
    try {
      final response = await _fetch(client, check).timeout(timeout);
      final ms = watch.elapsedMilliseconds;
      if (response.status != HttpStatus.ok) return (RouteResult.blocked, ms);
      return (
        check.rule(response) ? RouteResult.working : RouteResult.wrongAnswer,
        ms,
      );
    } on Object catch (error) {
      final query = check.url.query;
      logger?.debug(
        'routes: ${check.target} via ${check.route}: '
        '${query.isEmpty ? error : '$error'.replaceAll(query, '…')}',
      );
      return (RouteResult.noAnswer, null);
    }
  }

  Future<CheckResponse> _fetch(HttpClient client, RouteCheck check) async {
    final request = await client.getUrl(check.url);
    check.headers.forEach(request.headers.set);
    final response = await request.close();
    final bytes = <int>[];
    await for (final chunk in response) {
      bytes.addAll(chunk);
      if (bytes.length >= _maxBody) break;
    }
    return CheckResponse(
      response.statusCode,
      response.headers.contentType?.mimeType,
      bytes,
    );
  }
}
