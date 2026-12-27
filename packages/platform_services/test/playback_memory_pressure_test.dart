import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:platform_services/platform_services.dart';

void main() {
  test('PlatformEvent parses memoryPressure warning and critical events', () {
    final warning = PlatformEvent.from({
      'event': 'memoryPressure',
      'level': 'warning',
    });
    final critical = PlatformEvent.from({
      'event': 'memory.pressure',
      'level': 'critical',
    });

    expect(warning.type, PlatformEventType.memoryPressure);
    expect(critical.type, PlatformEventType.memoryPressure);
    expect(warning.pressureLevel, MemoryPressureLevel.warning);
    expect(critical.pressureLevel, MemoryPressureLevel.critical);
  });

  test('PlaybackMemory handles repeated warnings, structured levels, and missing/errored streams gracefully', () async {
    var legacyCalls = 0;
    final levels = <MemoryPressureLevel>[];
    final controller = StreamController<PlatformEvent>();
    final errors = <Object>[];

    await runZonedGuarded(
      () async {
        final memory = PlaybackMemory(
          onPressure: () => legacyCalls++,
          onPressureLevel: levels.add,
          onLifecycle: (_) {},
          events: controller.stream,
        );
        expect(memory.callbacksAvailable, isTrue);

        // Structured warning & critical events + repeated warnings.
        controller.add(
          PlatformEvent.from({'event': 'memoryPressure', 'level': 'warning'}),
        );
        controller.add(
          PlatformEvent.from({'event': 'memoryPressure', 'level': 'warning'}),
        );
        controller.add(
          PlatformEvent.from({'event': 'memory.pressure', 'level': 'critical'}),
        );
        await Future<void>.delayed(Duration.zero);

        expect(levels, [
          MemoryPressureLevel.warning,
          MemoryPressureLevel.warning,
          MemoryPressureLevel.critical,
        ]);
        expect(legacyCalls, 3);

        // Errored/unavailable platform pressure stream fails softly.
        controller.addError(StateError('platform pressure channel unavailable'));
        await Future<void>.delayed(Duration.zero);
        expect(memory.callbacksAvailable, isFalse);

        // Repeated direct observer callbacks remain safe.
        memory.didHaveMemoryPressure();
        expect(levels.last, MemoryPressureLevel.warning);

        memory.dispose();
        await controller.close();
      },
      (error, _) => errors.add(error),
    );
    expect(errors, isEmpty);
  });
}
