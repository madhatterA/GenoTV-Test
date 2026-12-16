import 'dart:async';

import 'package:core/core.dart' show MemoryPressureLevel;

import 'platform_channel.dart';

enum PlatformEventType {
  audioRouteChanged,
  audioInterruptionBegan,
  audioInterruptionEnded,
  becameNoisy,
  appBackgrounded,
  appForegrounded,
  mediaCommand,
  memoryPressure,
  unknown,
}

final class PlatformEvent {
  const PlatformEvent(this.type, this.payload);

  final PlatformEventType type;
  final Map<String, Object?> payload;

  bool get shouldResume => payload['shouldResume'] == true;
  String? get lossKind =>
      payload['lossKind'] is String ? payload['lossKind'] as String : null;

  MemoryPressureLevel? get pressureLevel {
    if (type != PlatformEventType.memoryPressure) return null;
    final raw = stringValue(payload['level'])?.toLowerCase();
    return switch (raw) {
      'critical' || 'running_critical' || 'complete' =>
        MemoryPressureLevel.critical,
      'warning' || 'moderate' || 'low' || null => MemoryPressureLevel.warning,
      _ => MemoryPressureLevel.warning,
    };
  }

  factory PlatformEvent.from(Object? raw) {
    final payload = asMap(raw);
    final value =
        stringValue(payload['event']) ??
        stringValue(payload['type']) ??
        stringValue(payload['name']);
    final type = switch (value) {
      'audioRouteChanged' ||
      'audio.route.changed' ||
      'routeChanged' => PlatformEventType.audioRouteChanged,
      'audioInterruptionBegan' => PlatformEventType.audioInterruptionBegan,
      'audioInterruptionEnded' => PlatformEventType.audioInterruptionEnded,
      'becameNoisy' => PlatformEventType.becameNoisy,
      'appBackgrounded' => PlatformEventType.appBackgrounded,
      'appForegrounded' => PlatformEventType.appForegrounded,
      'mediaCommand' => PlatformEventType.mediaCommand,
      'memoryPressure' || 'memory.pressure' => PlatformEventType.memoryPressure,
      _ => PlatformEventType.unknown,
    };
    return PlatformEvent(type, payload);
  }
}

Stream<PlatformEvent> platformEvents(PlatformChannel channel) =>
    channel.events.map(PlatformEvent.from);
