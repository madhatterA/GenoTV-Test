import 'package:core/core.dart';
import 'package:flutter/gestures.dart' show HitTestResult, HitTestTarget;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Touch -> page-open timing in the verbose log (scopes `input`, `nav`). Every check reads
/// [debugLoggingOn] per event, so the Settings Verbose switch works at once in any build.
class InputTiming {
  InputTiming._();

  /// Set by the composition; null (tests, previews) logs nothing.
  static AppLogger? logger;
  static final Stopwatch _since = Stopwatch();
  static int _seq = 0;

  static bool get _on => logger != null && debugLoggingOn;

  /// Starts a new input (touch or remote key); returns its number, 0 when logging is off.
  static int begin() {
    if (!_on) return 0;
    _since.reset();
    _since.start();
    return ++_seq;
  }

  static int get ms => _since.elapsedMilliseconds;

  // --- perf lines: `perf <flow>.<mark> <ms>` (SPEED_PLAN P0) ---

  /// Every perf line so far (the newest 500), also when Verbose is off or no logger is set yet: the test app's
  /// speed stage reads them from here.
  static final List<String> perfLines = [];

  static final Map<String, (Stopwatch, Set<String>)> _flows = {};
  static final List<int> _posters = [];
  static int _posterBytes = 0;

  /// The line for [mark] of [flow] after [ms]: `perf title.pushed 123`.
  static String perfLine(String flow, String mark, int ms) =>
      'perf $flow.$mark $ms';

  static void _emit(String line) {
    if (perfLines.length >= 500) perfLines.removeAt(0);
    perfLines.add(line);
    if (_on) logger!.scoped('perf').debug(line);
  }

  /// Starts (or restarts) [flow]; its marks count from now.
  static void flowBegin(String flow) =>
      _flows[flow] = (Stopwatch()..start(), <String>{});

  /// Logs [mark] of [flow] with the time since [flowBegin]. A mark logs once per begin, and only after a begin.
  static void flowMark(String flow, String mark) {
    final f = _flows[flow];
    if (f == null || !f.$2.add(mark)) return;
    _emit(perfLine(flow, mark, f.$1.elapsedMilliseconds));
  }

  /// One picture's request-to-bytes time. Only [logPosterSummary] reports them.
  static void posterDone(int ms, {int bytes = 0}) {
    _posterBytes += bytes;
    if (_posters.length >= 5000) _posters.removeAt(0);
    _posters.add(ms);
  }

  /// `perf poster.slowest5pct <ms,ms,...> count=<n>`: the slowest 5% of the pictures since the last summary, and how
  /// many there were, and the bytes they came to (what one Home load costs). Clears the list. Null when there were none.
  static String? logPosterSummary() {
    if (_posters.isEmpty) return null;
    final sorted = [..._posters]..sort();
    final slow = sorted.sublist(sorted.length - (sorted.length / 20).ceil());
    final line =
        'perf poster.slowest5pct ${slow.reversed.join(',')} count=${sorted.length} bytes=$_posterBytes';
    _posters.clear();
    _posterBytes = 0;
    _emit(line);
    return line;
  }

  /// "title ready" for the details page: data loaded, since the last input.
  static void titleReady(String id) {
    if (_on)
      logger!
          .scoped('nav')
          .debug('title ready $id since input #$_seq: +$ms ms');
  }
}

/// Logs every finger down/up, never consuming events. Sits above the navigator.
class TouchLog extends StatelessWidget {
  const TouchLog({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) => Listener(
    behavior: HitTestBehavior.translucent,
    onPointerDown: (e) {
      final n = InputTiming.begin();
      if (n == 0) return;
      InputTiming.logger!
          .scoped('input')
          .debug(
            'touch down #$n x=${e.position.dx.round()} y=${e.position.dy.round()} '
            'target=${_keysAt(e)}',
          );
    },
    onPointerUp: (e) {
      if (!InputTiming._on) return;
      InputTiming.logger!
          .scoped('input')
          .debug('touch up #${InputTiming._seq} +${InputTiming.ms} ms');
    },
    child: child,
  );

  /// The ValueKey<String> keys on the hit path (outer > inner); only keys, never text.
  static String _keysAt(PointerDownEvent e) {
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(result, e.position, e.viewId);
    final hit = <HitTestTarget>{for (final entry in result.path) entry.target};
    final keys = <String>[];
    void visit(Element element) {
      final key = element.widget.key;
      if (key is ValueKey<String> &&
          hit.contains(element.renderObject) &&
          (keys.isEmpty || keys.last != key.value)) {
        keys.add(key.value);
      }
      element.visitChildren(visit);
    }

    WidgetsBinding.instance.rootElement?.visitChildren(visit);
    return keys.isEmpty ? '-' : keys.join(' > ');
  }
}

/// Bumped by every page push/pop, sidebar switch, shell Back and title open.
/// A slow open compares it before pushing: a changed value means the user moved on.
abstract final class NavigationEpoch {
  static int _value = 0;
  static int get value => _value;
  static int bump() => ++_value;
}

/// Logs push/pop of every page with the time since the last input, then the first frame after it.
class InputTimingObserver extends NavigatorObserver {
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    NavigationEpoch.bump();
    _log('didPush', route);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    NavigationEpoch.bump();
    _log('didPop', route);
  }

  void _log(String what, Route<dynamic> route) {
    if (!InputTiming._on) return;
    final log = InputTiming.logger!.scoped('nav');
    final name = route.settings.name ?? route.runtimeType.toString();
    log.debug(
      '$what $name since input #${InputTiming._seq}: +${InputTiming.ms} ms',
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (InputTiming._on) log.debug('first frame $name +${InputTiming.ms} ms');
    });
  }
}
