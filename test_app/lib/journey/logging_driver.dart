// Wraps any JourneyDriver and writes every action it takes to the app's log
// (debug level, so it lands in the same verbose log file as the app's own
// requests and player events).
import 'package:contracts/contracts.dart';
import 'package:core/core.dart' show AppFailure, AppLogger;
import 'package:flutter/widgets.dart';

import 'journey_core.dart';

class LoggingDriver implements LoggingDriverBase {
  LoggingDriver(this.inner, this.log);
  @override
  final JourneyDriver inner;
  final AppLogger log;

  Future<T> _act<T>(String what, Future<T> Function() run) async {
    log.debug('JOURNEY action $what');
    try {
      return await run();
    } catch (e) {
      log.debug('JOURNEY action $what failed: $e');
      rethrow;
    }
  }

  @override
  String get name => inner.name;
  @override
  String get kind => inner.kind;
  @override
  double get timeFactor => inner.timeFactor;
  @override
  Future<void> boot(Widget app) => inner.boot(app);
  @override
  Future<void> pause(Duration d) => inner.pause(d);

  @override
  bool exists(Target target) => inner.exists(target);
  @override
  int count(Target target) => inner.count(target);
  @override
  List<String> keysWithPrefix(String prefix) => inner.keysWithPrefix(prefix);
  @override
  List<String> visibleTexts() => inner.visibleTexts();
  @override
  List<String> textsWithin(Target target) => inner.textsWithin(target);
  @override
  Size? sizeOf(Target target) => inner.sizeOf(target);
  @override
  Rect? rectOf(Target target) => inner.rectOf(target);
  @override
  bool hasFocus() => inner.hasFocus();
  @override
  String focusInfo() => inner.focusInfo();
  @override
  bool focusWithin(Target target) => inner.focusWithin(target);
  @override
  bool isToggle(String key) => inner.isToggle(key);
  @override
  bool toggleValue(String key) => inner.toggleValue(key);
  @override
  PlaybackController? get player => inner.player;
  @override
  AppFailure? get playbackFailure => inner.playbackFailure;
  @override
  String? get errorBannerMessage => inner.errorBannerMessage;
  @override
  Size get viewport => inner.viewport;

  @override
  Future<bool> ensureVisible(Target target, {Target? within}) => _act(
    'ensure visible $target${within == null ? '' : ' within $within'}',
    () => inner.ensureVisible(target, within: within),
  );

  @override
  Future<void> activate(Target target) =>
      _act('activate $target', () => inner.activate(target));
  @override
  Future<void> activateAt(Target target, Offset fraction) =>
      _act('activate $target at $fraction', () => inner.activateAt(target, fraction));
  @override
  Future<void> activateTwice(Target target) =>
      _act('double-activate $target', () => inner.activateTwice(target));
  @override
  Future<void> contextMenu(Target target) =>
      _act('context menu on $target', () => inner.contextMenu(target));
  @override
  Future<void> hover(Target target) => _act('hover $target', () => inner.hover(target));
  @override
  Future<bool> wake(Target reach) => _act('wake controls for $reach', () => inner.wake(reach));
  @override
  bool reachable(Target target) => inner.reachable(target);
  @override
  Future<void> move(Dir dir, {int times = 1, Duration gap = Duration.zero}) =>
      _act('move ${dir.name} x$times', () => inner.move(dir, times: times, gap: gap));
  @override
  Future<void> select() => _act('select', inner.select);
  @override
  Future<void> back() => _act('back', inner.back);
  @override
  Future<void> intent(JourneyIntent intent) =>
      _act('intent ${intent.name}', () => inner.intent(intent));
  @override
  Future<void> typeInto(Target field, String text) =>
      _act('type "$text" into $field', () => inner.typeInto(field, text));
  @override
  Future<void> scroll(Dir dir, {int ticks = 5, Target? over}) => _act(
    'scroll ${dir.name} $ticks ticks${over == null ? '' : ' over $over'}',
    () => inner.scroll(dir, ticks: ticks, over: over),
  );
  @override
  Future<void> dragBy(Target target, Offset fractionDelta) =>
      _act('drag $target by $fractionDelta', () => inner.dragBy(target, fractionDelta));
  @override
  Future<void> setViewport(Size size) =>
      _act('set viewport $size', () => inner.setViewport(size));
  @override
  Future<void> resetViewport() => _act('reset viewport', inner.resetViewport);
}
