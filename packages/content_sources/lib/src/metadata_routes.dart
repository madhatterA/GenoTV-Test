import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:core/core.dart';
import 'package:http/http.dart' as http_pkg;

import 'content_source_failure.dart';
import 'provider_http.dart';

/// Response returned by conditional ETag-aware metadata fetches (Phase 04 S45).
typedef ConditionalJsonResponse = ({
  Object? json,
  String? etag,
  bool notModified,
});

final RegExp _tmdbSizePrefix = RegExp(r'^/t/p/[^/]+(/[^?#]+)$');

/// Normalizes a relative artwork path (or stale full image URL from legacy
/// hosts such as `image.tmdb.org` or `img.<old-domain>`) into a canonical
/// Cloudflare `https://img.genotv.net/t/p/<size>/<file>` URI across all 5
/// artwork roles (`poster`, `backdrop`, `still`, `profile`, `logo`).
Uri? genoImageUri(String? rawPath, String size, {String? activeRoute}) {
  final trimmed = rawPath?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  var path = trimmed;
  if (path.startsWith('http://') ||
      path.startsWith('https://') ||
      path.startsWith('//')) {
    final parsed = Uri.tryParse(path.startsWith('//') ? 'https:$path' : path);
    if (parsed == null) return null;
    path = parsed.path;
  } else {
    final q = path.indexOf('?');
    if (q >= 0) path = path.substring(0, q);
    final hash = path.indexOf('#');
    if (hash >= 0) path = path.substring(0, hash);
  }
  path = path.trim();
  if (path.isEmpty || path == '/') return null;
  if (!path.startsWith('/')) path = '/$path';
  final prefixed = _tmdbSizePrefix.firstMatch(path);
  if (prefixed != null) {
    path = prefixed.group(1)!;
  }
  if (path.isEmpty || path == '/') return null;
  final route = activeRoute?.trim();
  if (route == null || route.isEmpty) {
    return tmdbImage(path, size);
  }
  return imageRouteUri(route, '/t/p/$size$path');
}

/// Zone key used by [TmdbClient] and [OmdbRatings] so requests delegated to
/// [MetadataRoutes.getJson] are retried once per route inside [MetadataRoutes]
/// rather than multiplied by an outer retry loop.
const Object metadataRetryGuardZoneKey = #_genotvMetadataRetryGuard;

/// Mutable per-call marker stored in the zone under [metadataRetryGuardZoneKey].
final class MetadataRetryGuard {
  bool handledByRoute = false;
}

/// Returns true only for transient metadata errors eligible for bounded retry:
/// `TimeoutException`, `SocketException`/`provider.network`, and HTTP
/// `429`/`502`/`503`/`504`. Never retries `400`/`401`/`403`/`404` or parse errors.
bool isTransientMetadataError(Object error) {
  if (BoundedRetryPolicy.isTransientError(error)) return true;
  if (error is ContentSourceFailure) {
    if (error.code == 'provider.network' ||
        error.code == 'provider.quota_reached') {
      return true;
    }
    if (error.code == 'provider.unavailable') {
      final cause = error.cause;
      if (cause is int) {
        return BoundedRetryPolicy.retryableStatusCodes.contains(cause);
      }
      if (cause is TimeoutException) return true;
      return cause == null;
    }
  }
  return false;
}

/// Extracts a `Retry-After` duration from [ContentSourceFailure] or
/// [HttpStatusException].
Duration? metadataRetryAfter(Object error) {
  if (error is ContentSourceFailure) return error.retryAfter;
  return BoundedRetryPolicy.retryAfterFor(error);
}

/// Routes metadata and scores through the same checked server doors with
/// pre-timeout concurrency bulkheading, bounded retries, in-flight coalescing,
/// and circuit-breaker half-open recovery.
final class MetadataRoutes {
  MetadataRoutes(
    this.table,
    this.http, {
    this.onFailed,
    ResilientHttpScheduler? scheduler,
    BoundedRetryPolicy? retryPolicy,
    this._conditionalClient,
    this.hedgeDelay = defaultHedgeDelay,
  }) : scheduler =
           scheduler ?? ResilientHttpScheduler.metadata(policy: retryPolicy);

  /// Delay before hedging a stalled primary GenoMeta route against the backup
  /// route (e.g. `meta.genotv.net` -> `direct.genotv.net`) within the same
  /// search/catalogue call so failover completes well inside
  /// `FallbackCatalogue.timeout`.
  static const Duration defaultHedgeDelay = Duration(milliseconds: 1500);

  final RouteTable table;
  final ProviderHttp http;
  final void Function(String target, String route)? onFailed;
  final ResilientHttpScheduler scheduler;
  final Duration hedgeDelay;
  http_pkg.Client? _conditionalClient;

  http_pkg.Client _ensureConditionalClient() =>
      _conditionalClient ??= createNativeHttpClient(
        connectTimeout: const Duration(seconds: 3),
        idleTimeout: const Duration(seconds: 30),
        userAgent: 'Mozilla/5.0',
        persistentConnection: false,
      );

  /// Closes the optional conditional HTTP client used by [getJsonConditional].
  void close() {
    _conditionalClient?.close();
    _conditionalClient = null;
  }

  Uri _targetUriForRoute(String route, Uri uri) {
    final base = Uri.parse(route);
    final suffix = switch (uri.path) {
      final path when path.startsWith('$cataloguePath/') => path.substring(
        cataloguePath.length,
      ),
      final path when path.startsWith('/3/') => path.substring(2),
      _ => null,
    };
    return base.replace(
      path: suffix == null ? uri.path : '${base.path}$suffix',
      query: uri.hasQuery ? uri.query : null,
    );
  }

  /// Runs [attemptRoute] across eligible GenoMeta routes (`meta.genotv.net` and
  /// `direct.genotv.net`), hedging the next eligible route after [hedgeDelay]
  /// if the primary stalls so backup GenoMeta routes are tried within the same
  /// call before `FallbackCatalogue` ever falls back to secondary providers.
  Future<T> _runWithFailover<T>(
    Uri uri, {
    required RequestCancelToken? cancel,
    required Future<T> Function(
      String route,
      Uri target,
      RequestCancelToken routeCancel,
    )
    attemptRoute,
  }) async {
    final guard = Zone.current[metadataRetryGuardZoneKey];
    if (guard is MetadataRetryGuard) {
      guard.handledByRoute = true;
    }

    final acquired = table.acquireRoutes(
      metaTarget,
      defaults: metadataRoutes(null),
    );
    final probeRoute = acquired.halfOpenProbeRoute;
    var probeSettled = false;

    void markRouteFailed(String route) {
      if (route == probeRoute) probeSettled = true;
      if (onFailed != null) {
        onFailed!(metaTarget, route);
      } else {
        table.markFailed(metaTarget, route);
      }
    }

    bool isDefinitiveAnswer(ContentSourceFailure error) =>
        error.code == 'provider.not_found' ||
        (error.code == 'provider.unavailable' &&
            error.cause == HttpStatus.notImplemented);

    bool isClientRejected(ContentSourceFailure error) =>
        error.code == 'provider.auth_required' ||
        (error.code == 'provider.unavailable' &&
            error.cause is int &&
            (error.cause as int) < 500 &&
            error.cause != 429);

    try {
      final eligible = <String>[];
      Object? last;
      for (final route in acquired.routes) {
        if (cancel?.isCancelled == true) {
          throw const RequestCancelledException();
        }
        final circuit = table.circuitStateOf(metaTarget, route);
        if (route != probeRoute &&
            (circuit == RouteCircuitState.open ||
                (circuit == RouteCircuitState.halfOpen &&
                    table.isHalfOpenProbeInFlight(metaTarget, route)))) {
          last ??= const ContentSourceFailure.unavailable(503);
          continue;
        }
        eligible.add(route);
      }

      if (eligible.isEmpty) {
        throw last ?? const ContentSourceFailure.network();
      }

      if (eligible.length == 1) {
        final route = eligible.single;
        final target = _targetUriForRoute(route, uri);
        final routeCancel = RequestCancelToken();
        final unregister = cancel?.onCancel(routeCancel.cancel);
        try {
          final value = await attemptRoute(route, target, routeCancel);
          if (route == probeRoute) probeSettled = true;
          table.confirm(metaTarget, route);
          return value;
        } on RequestCancelledException {
          rethrow;
        } on ContentSourceFailure catch (error) {
          if (isDefinitiveAnswer(error)) {
            if (route == probeRoute) {
              probeSettled = true;
              table.confirm(metaTarget, route);
            }
            rethrow;
          }
          if (!isClientRejected(error)) {
            markRouteFailed(route);
          }
          rethrow;
        } on TimeoutException {
          markRouteFailed(route);
          rethrow;
        } finally {
          unregister?.call();
        }
      }

      // Multiple eligible routes (e.g. meta.genotv.net + direct.genotv.net):
      // Start route 0 immediately; if it stalls past [hedgeDelay] or fails,
      // launch the next route so all GenoMeta doors are tried within one call.
      final completer = Completer<T>();
      final activeCancels = <RequestCancelToken>[];
      final parentUnregisters = <void Function()>[];
      Timer? hedgeTimer;
      var nextIndex = 0;
      var inFlight = 0;
      var settled = false;

      void cancelAllOthers([RequestCancelToken? keep]) {
        hedgeTimer?.cancel();
        hedgeTimer = null;
        for (final token in activeCancels) {
          if (!identical(token, keep)) token.cancel();
        }
      }

      final unregisterOuter = cancel?.onCancel(() {
        if (!settled) {
          settled = true;
          cancelAllOthers();
          if (!completer.isCompleted) {
            completer.completeError(const RequestCancelledException());
          }
        }
      });

      void launchNext() {
        if (settled || nextIndex >= eligible.length) return;
        final route = eligible[nextIndex++];
        final target = _targetUriForRoute(route, uri);
        final routeCancel = RequestCancelToken();
        activeCancels.add(routeCancel);
        final unregister = cancel?.onCancel(routeCancel.cancel);
        if (unregister != null) parentUnregisters.add(unregister);
        inFlight++;

        // Schedule a hedged launch of the next route if this one stalls.
        if (nextIndex < eligible.length && hedgeDelay > Duration.zero) {
          hedgeTimer?.cancel();
          hedgeTimer = Timer(hedgeDelay, launchNext);
        }

        unawaited(() async {
          try {
            final value = await attemptRoute(route, target, routeCancel);
            if (!settled) {
              settled = true;
              cancelAllOthers(routeCancel);
              if (route == probeRoute) probeSettled = true;
              table.confirm(metaTarget, route);
              if (!completer.isCompleted) completer.complete(value);
            }
          } on RequestCancelledException {
            if (!settled && cancel?.isCancelled == true) {
              settled = true;
              cancelAllOthers();
              if (!completer.isCompleted) {
                completer.completeError(const RequestCancelledException());
              }
            }
          } on ContentSourceFailure catch (error) {
            if (settled) return;
            if (isDefinitiveAnswer(error)) {
              settled = true;
              cancelAllOthers(routeCancel);
              if (route == probeRoute) {
                probeSettled = true;
                table.confirm(metaTarget, route);
              }
              if (!completer.isCompleted) completer.completeError(error);
              return;
            }
            last = error;
            if (!isClientRejected(error)) {
              markRouteFailed(route);
            }
          } on TimeoutException catch (error) {
            if (settled) return;
            last = error;
            markRouteFailed(route);
          } on Object catch (error) {
            if (settled) return;
            last = error;
            markRouteFailed(route);
          } finally {
            inFlight--;
            if (!settled) {
              if (nextIndex < eligible.length) {
                hedgeTimer?.cancel();
                hedgeTimer = null;
                launchNext();
              } else if (inFlight == 0) {
                settled = true;
                hedgeTimer?.cancel();
                hedgeTimer = null;
                if (!completer.isCompleted) {
                  completer.completeError(
                    last ?? const ContentSourceFailure.network(),
                  );
                }
              }
            }
          }
        }());
      }

      launchNext();
      try {
        return await completer.future;
      } finally {
        hedgeTimer?.cancel();
        unregisterOuter?.call();
        for (final unregister in parentUnregisters) {
          unregister();
        }
      }
    } finally {
      if (probeRoute != null && !probeSettled) {
        table.releaseHalfOpenProbe(metaTarget, probeRoute);
      }
    }
  }

  /// Sends a conditional JSON GET with optional `If-None-Match` header across
  /// active metadata routes, returning `notModified: true` on HTTP `304`
  /// without downloading a response body (Phase 04 S45).
  Future<ConditionalJsonResponse> getJsonConditional(
    Uri uri, {
    String? ifNoneMatch,
    RequestCancelToken? cancel,
  }) => _runWithFailover<ConditionalJsonResponse>(
    uri,
    cancel: cancel,
    attemptRoute: (route, target, routeCancel) =>
        scheduler.run<ConditionalJsonResponse>(
          host: target.authority,
          coalesceKey: ifNoneMatch == null || ifNoneMatch.isEmpty
              ? target.toString()
              : '${target.toString()}#etag=$ifNoneMatch',
          cancel: routeCancel,
          isRetryable: isTransientMetadataError,
          retryAfterOf: metadataRetryAfter,
          task: (attemptCancel) => _fetchConditionalOnce(
            target,
            ifNoneMatch: ifNoneMatch,
            cancel: attemptCancel,
          ),
        ),
  );

  Future<ConditionalJsonResponse> _fetchConditionalOnce(
    Uri target, {
    String? ifNoneMatch,
    RequestCancelToken? cancel,
  }) async {
    if (cancel?.isCancelled == true) {
      throw const RequestCancelledException();
    }
    final abort = Completer<void>();
    final unregister = cancel?.onCancel(() {
      if (!abort.isCompleted) abort.complete();
    });
    try {
      final client = _ensureConditionalClient();
      final req = http_pkg.AbortableRequest(
        'GET',
        target,
        abortTrigger: abort.future,
      )
        ..persistentConnection = false
        ..headers[HttpHeaders.connectionHeader] = 'close'
        ..headers[HttpHeaders.acceptEncodingHeader] = 'gzip';
      if (ifNoneMatch != null && ifNoneMatch.isNotEmpty) {
        req.headers[HttpHeaders.ifNoneMatchHeader] = ifNoneMatch;
      }
      if (cancel?.isCancelled == true) {
        if (!abort.isCompleted) abort.complete();
        throw const RequestCancelledException();
      }
      final res = await client.send(req);
      final etag = res.headers[HttpHeaders.etagHeader]?.trim();
      if (res.statusCode == HttpStatus.notModified) {
        await res.stream.listen(null).cancel();
        return (
          json: null,
          etag: (etag != null && etag.isNotEmpty) ? etag : ifNoneMatch,
          notModified: true,
        );
      }
      if (res.statusCode == HttpStatus.unauthorized ||
          res.statusCode == HttpStatus.forbidden) {
        await res.stream.listen(null).cancel();
        throw ContentSourceFailure.authRequired(
          'The provider rejected the request (HTTP ${res.statusCode}).',
          res.statusCode,
        );
      }
      if (res.statusCode == HttpStatus.notFound) {
        await res.stream.listen(null).cancel();
        throw const ContentSourceFailure.notFound();
      }
      if (res.statusCode == HttpStatus.tooManyRequests) {
        final retryAfter = parseRetryAfter(
          res.headers[HttpHeaders.retryAfterHeader],
        );
        await res.stream.listen(null).cancel();
        throw ContentSourceFailure.quotaReached(429, retryAfter);
      }
      if (res.statusCode >= 400) {
        final retryAfter = parseRetryAfter(
          res.headers[HttpHeaders.retryAfterHeader],
        );
        await res.stream.listen(null).cancel();
        throw ContentSourceFailure.unavailable(res.statusCode, retryAfter);
      }
      final bytes = await res.stream.toBytes();
      if (cancel?.isCancelled == true) {
        throw const RequestCancelledException();
      }
      final text = utf8
          .decode(bytes, allowMalformed: false)
          .replaceFirst('\uFEFF', '');
      final decoded = text.length >= 32768
          ? await _decodeJsonInIsolate(text)
          : jsonDecode(text);
      if (decoded is! Map) {
        throw const ContentSourceFailure.invalidResponse();
      }
      return (
        json: decoded,
        etag: (etag != null && etag.isNotEmpty) ? etag : null,
        notModified: false,
      );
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
      throw ContentSourceFailure.network(error);
    } finally {
      unregister?.call();
    }
  }

  Future<Object?> getJson(Uri uri, {RequestCancelToken? cancel}) =>
      _runWithFailover<Object?>(
        uri,
        cancel: cancel,
        attemptRoute: (route, target, routeCancel) async {
          final json = await scheduler.run<Object?>(
            host: target.authority,
            coalesceKey: target.toString(),
            cancel: routeCancel,
            isRetryable: isTransientMetadataError,
            retryAfterOf: metadataRetryAfter,
            task: (attemptCancel) => http.getJsonWithCancel(
              target,
              cancel: attemptCancel,
              retryOnNetworkError: false,
            ),
          );
          if (json is! Map) throw const ContentSourceFailure.invalidResponse();
          return json;
        },
      );
}

Future<Object?> _decodeJsonInIsolate(String text) =>
    Isolate.run(() => jsonDecode(text));
