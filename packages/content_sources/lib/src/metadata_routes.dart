import 'dart:async';

import 'package:core/core.dart';

import 'content_source_failure.dart';
import 'provider_http.dart';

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
  }) : scheduler =
           scheduler ?? ResilientHttpScheduler.metadata(policy: retryPolicy);

  final RouteTable table;
  final ProviderHttp http;
  final void Function(String target, String route)? onFailed;
  final ResilientHttpScheduler scheduler;

  Future<Object?> getJson(Uri uri, {RequestCancelToken? cancel}) async {
    final guard = Zone.current[metadataRetryGuardZoneKey];
    if (guard is MetadataRetryGuard) {
      guard.handledByRoute = true;
    }

    Object? last;
    final acquired = table.acquireRoutes(metaTarget);
    final probeRoute = acquired.halfOpenProbeRoute;
    var probeSettled = false;

    try {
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

        final base = Uri.parse(route);
        final suffix = switch (uri.path) {
          final path when path.startsWith('$cataloguePath/') => path.substring(
            cataloguePath.length,
          ),
          final path when path.startsWith('/3/') => path.substring(2),
          _ => null,
        };
        final target = base.replace(
          path: suffix == null ? uri.path : '${base.path}$suffix',
          query: uri.hasQuery ? uri.query : null,
        );

        try {
          final json = await scheduler.run<Object?>(
            host: target.authority,
            coalesceKey: target.toString(),
            cancel: cancel,
            isRetryable: isTransientMetadataError,
            retryAfterOf: metadataRetryAfter,
            task: (attemptCancel) => http.getJsonWithCancel(
              target,
              cancel: attemptCancel,
              retryOnNetworkError: false,
            ),
          );
          if (json is! Map) throw const ContentSourceFailure.invalidResponse();
          if (route == probeRoute) probeSettled = true;
          table.confirm(metaTarget, route);
          return json;
        } on RequestCancelledException {
          rethrow;
        } on ContentSourceFailure catch (error) {
          if (error.code == 'provider.not_found') {
            if (route == probeRoute) {
              probeSettled = true;
              table.confirm(metaTarget, route);
            }
            rethrow;
          }
          last = error;
          if (error.code == 'provider.auth_required' ||
              (error.code == 'provider.unavailable' &&
                  error.cause is int &&
                  (error.cause as int) < 500 &&
                  error.cause != 429)) {
            continue;
          }
        } on TimeoutException catch (error) {
          last = error;
        }

        if (route == probeRoute) probeSettled = true;
        if (onFailed != null) {
          onFailed!(metaTarget, route);
        } else {
          table.markFailed(metaTarget, route);
        }
      }
      throw last ?? const ContentSourceFailure.network();
    } finally {
      if (probeRoute != null && !probeSettled) {
        table.releaseHalfOpenProbe(metaTarget, probeRoute);
      }
    }
  }
}
