import 'dart:async';
import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter/widgets.dart';
import 'package:ui/ui.dart';

/// Targets of the route table (planning/ROUTE_CHECK_PLAN.md 2.2).
const _poster = '/t/p/w92/xlaY2zyzMfkhk0HSC5VUwzoZPU1.jpg';
const imgRoutes = imageRoutes;
final Uri builtInMetaApi = Uri.parse(builtInMetaRoute);
Uri metaApi(Uri? override) => metadataApi(override ?? builtInMetaApi);

List<RouteCheck> routeChecks({Uri? metaOverride}) => [
  for (final route in metadataRoutes(metaOverride))
    RouteCheck(
      target: metaTarget,
      route: route,
      url: Uri.parse(route).replace(path: '/healthz'),
      rule: exactText('200 ok'),
    ),
  for (final route in imgRoutes)
    RouteCheck(
      target: imgTarget,
      route: route,
      url: imageRouteUri(route, _poster),
      rule: jpegBytes,
    ),
];

/// What the Network routes page shows: every target of [table] with its
/// routes, results and the one in use. [providerTargets] (row id -> hosts) and
/// [providerNames] name the provider hosts; any other host shows its address.
List<UiRouteTarget> networkRoutes(
  RouteTable table,
  Map<String, Set<String>> providerTargets,
  Map<String, String> providerNames,
) {
  String? nameOf(String target) {
    for (final e in providerTargets.entries) {
      if (!e.value.contains(target)) continue;
      final name = providerNames[e.key] ?? e.key;
      return e.value.length > 1 ? '$name · $target' : name;
    }
    return null;
  }

  return [
    for (final target in table.targets)
      if (target == metaTarget ||
          target == imgTarget ||
          nameOf(target) != null ||
          table.routesFor(target).isNotEmpty)
        UiRouteTarget(
          id: target,
          name: nameOf(target) ?? target,
          rows: [
            for (final route in table.routesFor(target))
              UiRouteRow(
                label: route.startsWith('http')
                    ? Uri.parse(route).authority
                    : route,
                result: UiRouteResult.values.byName(
                  table.stateOf(target, route).result.name,
                ),
                ms: table.stateOf(target, route).ms,
                checkedAt: table.stateOf(target, route).checkedAt,
                inUse:
                    route == table.routesFor(target).first &&
                    table.reachable(target),
              ),
          ],
        ),
  ];
}

/// A provider is unreachable only when it has checks and every host it uses is
/// known blocked on all its routes.
bool providerReachable(RouteTable table, Iterable<RouteCheck> checks) {
  final targets = {for (final c in checks) c.target};
  return targets.isEmpty || targets.any(table.reachable);
}

/// Runs the checks after the first frame and again: when the app comes back
/// to the front after [away] or more, every [every] while open, when a route
/// in use fails twice in a row ([routeFailed]), and on [runNow] (Settings'
/// "Test again"). Results are saved to [file] after each run.
class RouteChecker with WidgetsBindingObserver {
  RouteChecker({
    required this.table,
    required this.file,
    required this.checks,
    required this.logger,
    this.away = const Duration(minutes: 10),
    this.every = const Duration(minutes: 30),
    this.afterRun,
    DateTime Function()? now,
    RouteRunner? runner,
  }) : _now = now ?? DateTime.now,
       _runner = runner ?? RouteRunner(table, logger: logger);

  final RouteTable table;
  final File file;

  /// Async because a personal key must be read from its file first.
  final FutureOr<List<RouteCheck>> Function() checks;
  final AppLogger logger;
  final Duration away;
  final Duration every;

  /// Started (not awaited) after each run: the Playtorrio site probe.
  final Future<void> Function()? afterRun;
  final DateTime Function() _now;
  final RouteRunner _runner;

  Timer? _timer;
  DateTime? _leftAt;
  Future<void>? _running;
  bool _observing = false;

  /// Loads the saved results (so the right routes are used from the first
  /// request). Never waits for a check.
  Future<void> load() => table.load(file);

  /// Starts the first run (not awaited by anyone) and the periodic one.
  void start() {
    if (!_observing) {
      WidgetsBinding.instance.addObserver(this);
      _observing = true;
    }
    _timer ??= Timer.periodic(every, (_) => unawaited(runNow()));
    unawaited(runNow());
  }

  /// One run at a time: a call while one is running joins it.
  Future<void> runNow() =>
      _running ??= _run().whenComplete(() => _running = null);

  Future<void> _run() async {
    try {
      await _runner.run(await checks());
      await table.save(file);
      if (afterRun != null) {
        unawaited(
          afterRun!().catchError(
            (Object error, StackTrace stack) => logger.warn(
              'routes: after-run failed',
              error: error,
              stack: stack,
            ),
          ),
        );
      }
    } on Object catch (error, stack) {
      logger.warn('routes: run failed', error: error, stack: stack);
    }
  }

  /// Live use: a request over [route] of [target] failed.
  void routeFailed(String target, String route) {
    final singleImageRoute = target == imgTarget && imgRoutes.length <= 1;
    if (table.markFailed(target, route) && !singleImageRoute) {
      unawaited(runNow());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _leftAt ??= _now();
      return;
    }
    final left = _leftAt;
    _leftAt = null;
    if (left != null && _now().difference(left) >= away) unawaited(runNow());
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
    if (_observing) WidgetsBinding.instance.removeObserver(this);
    _observing = false;
  }
}
