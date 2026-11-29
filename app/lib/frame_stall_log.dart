import 'dart:async';

import 'package:core/core.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// The WARN line for a stall, or null. Pure, for the test.
String? frameStallMessage(
  Duration sinceLastFrame, {
  required bool scheduled,
  AppLifecycleState? state,
}) => scheduled && sinceLastFrame > const Duration(seconds: 2)
    ? 'no frame for ${sinceLastFrame.inMilliseconds} ms while one is scheduled (lifecycle=$state)'
    : null;

/// GENOTV_DEBUG_LOG only: lifecycle changes and frames that were scheduled but not drawn.
void logFramesAndLifecycle(AppLogger logger) {
  final log = logger.scoped('frames');
  final clock = Stopwatch()..start();
  var lastFrame = Duration.zero;
  var stalled = false;
  AppLifecycleListener(onStateChange: (s) => log.debug('lifecycle $s'));
  SchedulerBinding.instance.addPersistentFrameCallback((_) {
    final now = clock.elapsed;
    if (stalled) {
      log.debug('frames resumed after ${(now - lastFrame).inMilliseconds} ms');
    }
    stalled = false;
    lastFrame = now;
  });
  Timer.periodic(const Duration(seconds: 1), (_) {
    if (stalled) return;
    final message = frameStallMessage(
      clock.elapsed - lastFrame,
      scheduled: SchedulerBinding.instance.hasScheduledFrame,
      state: SchedulerBinding.instance.lifecycleState,
    );
    if (message != null) {
      stalled = true;
      log.warn(message);
    }
  });
}
