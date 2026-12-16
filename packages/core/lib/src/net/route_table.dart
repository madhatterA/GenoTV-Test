import 'dart:convert';
import 'dart:io';

import '../logging/app_logger.dart';

/// What the last check or live request said about one route
/// (planning/ROUTE_CHECK_PLAN.md 2.1, 2.4).
enum RouteResult { untested, working, blocked, noAnswer, wrongAnswer }

/// One route's saved state: [ms] and [checkedAt] are null until it was tried.
class RouteState {
  const RouteState(this.result, {this.ms, this.checkedAt});

  final RouteResult result;
  final int? ms;
  final DateTime? checkedAt;

  static const untested = RouteState(RouteResult.untested);
}

/// For every target (something the app needs) the routes that reach it, in
/// fixed order of preference, and what is known about each. [routesFor] is the
/// one answer callers walk: working routes first, then untested, then failed,
/// each group in preference order. The measured time is shown, never used to
/// choose (a proxy can be fastest and must stay last).
class RouteTable {
  RouteTable({this.logger, DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final AppLogger? logger;
  final DateTime Function() _now;
  final Map<String, List<String>> _routes = {};
  final Map<String, Map<String, RouteState>> _states = {};
  final Map<String, int> _failures = {};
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

  List<String> routesFor(String target) {
    final all = _routes[target] ?? const <String>[];
    bool of(String r, bool Function(RouteResult) test) =>
        test(stateOf(target, r).result);
    return [
      for (final r in all)
        if (of(r, (x) => x == RouteResult.working)) r,
      for (final r in all)
        if (of(r, (x) => x == RouteResult.untested)) r,
      for (final r in all)
        if (of(r, (x) => x != RouteResult.working && x != RouteResult.untested))
          r,
    ];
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

  /// A check's verdict. Anything but working counts as a failure in a row.
  void record(String target, String route, RouteResult result, {int? ms}) {
    _states.putIfAbsent(target, () => {})[route] = RouteState(
      result,
      ms: ms,
      checkedAt: _now(),
    );
    final key = _key(target, route);
    if (result == RouteResult.working) {
      _failures.remove(key);
    } else {
      _failures[key] = (_failures[key] ?? 0) + 1;
    }
    for (final listener in List.of(_listeners)) {
      listener();
    }
  }

  /// Live use: a request over [route] failed. A route that dies between
  /// checks is dropped at once. Returns true when it failed twice in a row
  /// (the re-run rule of 2.3).
  bool markFailed(String target, String route) {
    final ms = stateOf(target, route).ms;
    record(target, route, RouteResult.noAnswer, ms: ms);
    final failures = failuresInRow(target, route);
    if (failures == 2) {
      logger?.warn('routes: $target via $route failed twice in a row');
    }
    return failures >= 2;
  }

  /// Live use: a request over [route] worked.
  void confirm(String target, String route, {int? ms}) =>
      record(target, route, RouteResult.working, ms: ms);

  int failuresInRow(String target, String route) =>
      _failures[_key(target, route)] ?? 0;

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
