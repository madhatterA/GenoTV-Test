import 'dart:convert';
import 'dart:io';

import '../logging/app_logger.dart';

/// What the last check or live request said about one route
/// (planning/ROUTE_CHECK_PLAN.md 2.1, 2.4).
enum RouteResult { untested, working, blocked, noAnswer, wrongAnswer }

/// Circuit-breaker state for one `(target, route)` pair.
enum RouteCircuitState { closed, open, halfOpen }

/// One route's saved state: [ms] and [checkedAt] are null until it was tried.
class RouteState {
  const RouteState(this.result, {this.ms, this.checkedAt});

  final RouteResult result;
  final int? ms;
  final DateTime? checkedAt;

  static const untested = RouteState(RouteResult.untested);
}

/// For every target (something the app needs) the routes that reach it, in
/// fixed order of preference, and what is known about each.
///
/// Acts as a per-route circuit breaker:
/// - Opens a route's circuit only after [failureThreshold] (`N = 3`)
///   consecutive post-retry operation failures via [markFailed].
/// - Keeps an open circuit demoted for an exponential cooldown starting at
///   [baseCooldown] (`30s`) up to [maxCooldown] (`60s`).
/// - After cooldown elapses, moves to [RouteCircuitState.halfOpen] and permits
///   strictly ONE probe request via [acquireRoutes] to automatically restore
///   the primary route on [confirm] (or re-open immediately with backed-off
///   cooldown on [markFailed]).
class RouteTable {
  RouteTable({
    this.logger,
    DateTime Function()? now,
    this.failureThreshold = defaultFailureThreshold,
    this.baseCooldown = defaultBaseCooldown,
    this.maxCooldown = defaultMaxCooldown,
  }) : assert(failureThreshold >= 1),
       _now = now ?? DateTime.now;

  static const int defaultFailureThreshold = 3;
  static const Duration defaultBaseCooldown = Duration(seconds: 30);
  static const Duration defaultMaxCooldown = Duration(seconds: 60);

  final AppLogger? logger;
  final DateTime Function() _now;
  final int failureThreshold;
  final Duration baseCooldown;
  final Duration maxCooldown;

  final Map<String, List<String>> _routes = {};
  final Map<String, Map<String, RouteState>> _states = {};
  final Map<String, int> _failures = {};
  final Map<String, DateTime> _openUntil = {};
  final Map<String, int> _openCount = {};
  final Map<String, DateTime> _halfOpenProbeStartedAt = {};
  final List<void Function()> _listeners = [];

  /// Called after every recorded result (the play sheet and the Network
  /// routes page follow it).
  void addListener(void Function() listener) => _listeners.add(listener);
  void removeListener(void Function() listener) => _listeners.remove(listener);

  /// Sets the routes of [target], in order of preference. Saved results of
  /// routes that are still listed are kept.
  void define(String target, List<String> routes) {
    _routes[target] = List.unmodifiable(routes);
  }

  bool has(String target) => _routes.containsKey(target);

  List<String> get targets => List.unmodifiable(_routes.keys);

  RouteState stateOf(String target, String route) =>
      _states[target]?[route] ?? RouteState.untested;

  /// Whether [target] is defined with at most one route (no fallback to switch
  /// to). Single-route targets such as `img.genotv.net` must never open a
  /// 30s–60s blackout circuit breaker because there is no alternate route.
  bool _isSingleRoute(String target) {
    final defined = _routes[target];
    return defined != null && defined.length <= 1;
  }

  /// Current circuit-breaker state for [route] of [target].
  RouteCircuitState circuitStateOf(String target, String route) {
    if (_isSingleRoute(target)) return RouteCircuitState.closed;
    final until = _openUntil[_key(target, route)];
    if (until == null) return RouteCircuitState.closed;
    return _now().isBefore(until)
        ? RouteCircuitState.open
        : RouteCircuitState.halfOpen;
  }

  /// When an open circuit's cooldown expires, or null if closed.
  DateTime? openUntilOf(String target, String route) =>
      _openUntil[_key(target, route)];

  /// Whether a single half-open recovery probe is currently in flight.
  bool isHalfOpenProbeInFlight(String target, String route) {
    final key = _key(target, route);
    final startedAt = _halfOpenProbeStartedAt[key];
    if (startedAt == null) return false;
    if (_now().difference(startedAt) >= maxCooldown) {
      _halfOpenProbeStartedAt.remove(key);
      return false;
    }
    return true;
  }

  /// Releases a claimed half-open probe permit if the caller was cancelled
  /// before confirming or failing the route.
  void releaseHalfOpenProbe(String target, String route) {
    _halfOpenProbeStartedAt.remove(_key(target, route));
  }

  /// Non-mutating route ordering for [target]:
  /// 1. Working closed routes and half-open routes eligible for a recovery
  ///    probe, in original preference order.
  /// 2. Untested closed routes, in original preference order.
  /// 3. Open-circuit routes, half-open routes already being probed, and failed
  ///    routes, in original preference order.
  List<String> routesFor(String target) {
    final all = _routes[target] ?? const <String>[];
    return _orderRoutes(target, all, claimHalfOpen: false).routes;
  }

  /// Acquires ordered routes for an active operation on [target], claiming at
  /// most ONE half-open recovery probe permit when a higher-preference route's
  /// cooldown has expired.
  ///
  /// Callers should call [confirm], [markFailed], or [releaseHalfOpenProbe]
  /// for `halfOpenProbeRoute` once the attempt settles.
  ({List<String> routes, String? halfOpenProbeRoute}) acquireRoutes(
    String target, {
    List<String>? defaults,
  }) {
    final all = _routes[target] ?? defaults ?? const <String>[];
    return _orderRoutes(target, all, claimHalfOpen: true);
  }

  ({List<String> routes, String? halfOpenProbeRoute}) _orderRoutes(
    String target,
    List<String> all, {
    required bool claimHalfOpen,
  }) {
    final ready = <String>[];
    final untested = <String>[];
    final demoted = <String>[];
    String? claimedProbe;

    for (final r in all) {
      final circuit = circuitStateOf(target, r);
      final result = stateOf(target, r).result;
      if (circuit == RouteCircuitState.open) {
        demoted.add(r);
        continue;
      }
      if (circuit == RouteCircuitState.halfOpen) {
        if (!isHalfOpenProbeInFlight(target, r) && claimedProbe == null) {
          if (claimHalfOpen) {
            _halfOpenProbeStartedAt[_key(target, r)] = _now();
            claimedProbe = r;
          }
          ready.add(r);
        } else {
          demoted.add(r);
        }
        continue;
      }
      if (result == RouteResult.working) {
        ready.add(r);
      } else if (result == RouteResult.untested) {
        untested.add(r);
      } else {
        demoted.add(r);
      }
    }

    return (
      routes: [...ready, ...untested, ...demoted],
      halfOpenProbeRoute: claimedProbe,
    );
  }

  /// False only when the routes of [target] are known and none of them works
  /// or is still untested: the first one in [routesFor] decides.
  bool reachable(String target) {
    final first = routesFor(target).firstOrNull;
    return first == null ||
        const {
          RouteResult.working,
          RouteResult.untested,
        }.contains(stateOf(target, first).result);
  }

  /// A health check's explicit verdict. [RouteResult.working] closes any open
  /// circuit and resets backoff; non-working verdicts record the status and
  /// open the circuit for cooldown so it can self-heal via a half-open probe.
  void record(String target, String route, RouteResult result, {int? ms}) {
    final now = _now();
    _states.putIfAbsent(target, () => {})[route] = RouteState(
      result,
      ms: ms,
      checkedAt: now,
    );
    final key = _key(target, route);
    if (result == RouteResult.working) {
      _failures.remove(key);
      _openUntil.remove(key);
      _openCount.remove(key);
      _halfOpenProbeStartedAt.remove(key);
    } else {
      _failures[key] = (_failures[key] ?? 0) + 1;
      _halfOpenProbeStartedAt.remove(key);
      if (!_isSingleRoute(target) &&
          (!_openUntil.containsKey(key) || !now.isBefore(_openUntil[key]!))) {
        final opens = (_openCount[key] ?? 0) + 1;
        _openCount[key] = opens;
        _openUntil[key] = now.add(_cooldownFor(opens));
      }
    }
    _notify();
  }

  /// Live use: a post-retry operation over [route] failed.
  ///
  /// - Does NOT open the circuit or demote a closed route until
  ///   [failureThreshold] (`N = 3`) consecutive failures occur.
  /// - Never opens a blackout circuit on a single-route target (no fallback
  ///   route to switch to); keeps serving/probing instead.
  /// - If [route] was executing a half-open probe, re-opens the circuit
  ///   immediately with exponential cooldown (`30s -> 60s`).
  /// - Returns `true` when the circuit is open after this failure.
  bool markFailed(String target, String route) {
    final now = _now();
    final key = _key(target, route);
    if (_isSingleRoute(target)) {
      _halfOpenProbeStartedAt.remove(key);
      _openUntil.remove(key);
      _openCount.remove(key);
      _failures[key] = (_failures[key] ?? 0) + 1;
      _notify();
      return false;
    }
    final wasHalfOpen =
        _halfOpenProbeStartedAt.remove(key) != null ||
        circuitStateOf(target, route) == RouteCircuitState.halfOpen;
    final failures = (_failures[key] ?? 0) + 1;
    _failures[key] = failures;

    if (wasHalfOpen) {
      final opens = (_openCount[key] ?? 0) + 1;
      _openCount[key] = opens;
      final cooldown = _cooldownFor(opens);
      _openUntil[key] = now.add(cooldown);
      final ms = stateOf(target, route).ms;
      _states.putIfAbsent(target, () => {})[route] = RouteState(
        RouteResult.noAnswer,
        ms: ms,
        checkedAt: now,
      );
      logger?.warn(
        'routes: $target via $route half-open probe failed; circuit reopened for ${cooldown.inSeconds}s',
      );
      _notify();
      return true;
    }

    if (failures < failureThreshold) {
      _notify();
      return false;
    }

    final existingUntil = _openUntil[key];
    if (existingUntil == null || !now.isBefore(existingUntil)) {
      final opens = (_openCount[key] ?? 0) + 1;
      _openCount[key] = opens;
      final cooldown = _cooldownFor(opens);
      _openUntil[key] = now.add(cooldown);
      if (failures == failureThreshold) {
        logger?.warn(
          'routes: $target via $route circuit opened after $failures consecutive failures (cooldown ${cooldown.inSeconds}s)',
        );
      }
    }
    final ms = stateOf(target, route).ms;
    _states.putIfAbsent(target, () => {})[route] = RouteState(
      RouteResult.noAnswer,
      ms: ms,
      checkedAt: now,
    );
    _notify();
    return true;
  }

  /// Demotes a previously confirmed [route] on [target] back to untested when
  /// an idempotent request times out or hits a network error on that route, so
  /// a working fallback (such as `proxy`) immediately takes priority on the
  /// next request without waiting for [failureThreshold] failures.
  void demoteOnIdempotentFailure(String target, String route) {
    final current = stateOf(target, route);
    if (current.result == RouteResult.working) {
      _states.putIfAbsent(target, () => {})[route] = RouteState(
        RouteResult.noAnswer,
        ms: current.ms,
        checkedAt: _now(),
      );
      _notify();
    }
  }

  /// Resets transient outage/circuit counters accumulated before or across an
  /// OS sleep boundary so working routes are not quarantined behind pre-sleep
  /// cooldowns on resume. Confirmed [RouteResult.working] and explicitly
  /// [RouteResult.blocked] verdicts remain intact.
  ///
  /// Returns the number of transient circuit/failure entries cleared.
  int resetTransientCircuitsOnResume() {
    var cleared = 0;
    final keys = <String>{
      ..._failures.keys,
      ..._openUntil.keys,
      ..._openCount.keys,
      ..._halfOpenProbeStartedAt.keys,
    };
    for (final key in keys) {
      final parts = key.split('\n');
      if (parts.length != 2) continue;
      final target = parts[0];
      final route = parts[1];
      final current = stateOf(target, route);
      if (current.result == RouteResult.blocked) continue;
      _failures.remove(key);
      _openUntil.remove(key);
      _openCount.remove(key);
      _halfOpenProbeStartedAt.remove(key);
      if (current.result == RouteResult.noAnswer) {
        _states[target]?[route] = RouteState.untested;
      }
      cleared++;
    }
    if (cleared > 0) {
      logger?.info(
        'routes: cleared $cleared transient circuit/failure state(s) on resume',
      );
      _notify();
    }
    return cleared;
  }

  /// Live use: a request over [route] worked. Closes any open/half-open
  /// circuit and resets consecutive failures and exponential cooldown.
  void confirm(String target, String route, {int? ms}) =>
      record(target, route, RouteResult.working, ms: ms);

  int failuresInRow(String target, String route) =>
      _failures[_key(target, route)] ?? 0;

  Duration _cooldownFor(int openCount) {
    final shift = (openCount - 1).clamp(0, 10);
    final ms = baseCooldown.inMilliseconds * (1 << shift);
    return Duration(
      milliseconds: ms > maxCooldown.inMilliseconds
          ? maxCooldown.inMilliseconds
          : ms,
    );
  }

  void _notify() {
    for (final listener in List.of(_listeners)) {
      listener();
    }
  }

  static String _key(String target, String route) => '$target\n$route';

  Map<String, Object?> toJson() => {
    'targets': {
      for (final entry in _states.entries)
        entry.key: {
          for (final r in entry.value.entries)
            r.key: {
              'result': r.value.result.name,
              'ms': r.value.ms,
              'checkedAt': r.value.checkedAt?.toUtc().toIso8601String(),
            },
        },
    },
  };

  /// Saves to [file] (the app's support folder, `routes.json`): written to a
  /// temporary name, then renamed over the old file.
  Future<void> save(File file) async {
    try {
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(jsonEncode(toJson()), flush: true);
      await temp.rename(file.path);
    } on Object catch (error, stack) {
      logger?.warn('routes: save failed', error: error, stack: stack);
    }
  }

  /// Loads saved results. A missing file starts empty; an unreadable one
  /// starts empty and is logged.
  Future<void> load(File file) async {
    try {
      if (!await file.exists()) return;
      final targets =
          (jsonDecode(await file.readAsString()) as Map)['targets'] as Map;
      final loaded = <String, Map<String, RouteState>>{
        for (final t in targets.entries)
          t.key as String: {
            for (final r in (t.value as Map).entries)
              r.key as String: RouteState(
                RouteResult.values.byName((r.value as Map)['result'] as String),
                ms: (r.value as Map)['ms'] as int?,
                checkedAt: switch ((r.value as Map)['checkedAt']) {
                  final String s => DateTime.parse(s),
                  _ => null,
                },
              ),
          },
      };
      _states
        ..clear()
        ..addAll(loaded);
      _failures.clear();
      _openUntil.clear();
      _openCount.clear();
      _halfOpenProbeStartedAt.clear();
    } on Object catch (error, stack) {
      _states.clear();
      logger?.warn(
        'routes: ${file.path} unreadable, starting empty',
        error: error,
        stack: stack,
      );
    }
  }
}
