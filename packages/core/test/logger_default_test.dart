import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'console default follows the build mode and keeps explicit overrides',
    () {
      expect(
        ConsoleLogger().minimumLevel,
        const bool.fromEnvironment('dart.vm.product')
            ? LogLevel.info
            : LogLevel.debug,
      );
      expect(
        ConsoleLogger(minimumLevel: LogLevel.warn).minimumLevel,
        LogLevel.warn,
      );
    },
  );
}
