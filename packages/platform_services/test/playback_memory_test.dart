import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform_services/platform_services.dart';

void main() {
  testWidgets('portable memory signals detach with the attempt', (tester) async {
    var pressures = 0;
    final states = <String>[];
    final observer = PlaybackMemory(
      onPressure: () => pressures++,
      onLifecycle: states.add,
    );
    expect(observer.processId, greaterThan(0));
    expect(observer.residentBytes, greaterThan(0));
    expect(observer.os, isNotEmpty);
    tester.binding.handleMemoryPressure();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(states, contains('inactive'));
    expect(pressures, 1);
    observer.dispose();
    observer.dispose();
    tester.binding.handleMemoryPressure();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(pressures, 1);
    expect(states, isNot(contains('resumed')));
  });
}
