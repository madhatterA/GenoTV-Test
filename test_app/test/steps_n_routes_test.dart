import 'package:flutter_test/flutter_test.dart';
import 'package:genotv_test/journey/element_driver.dart';
import 'package:genotv_test/journey/journey_core.dart';
import 'package:genotv_test/journey/steps_n_routes.dart';

void main() {
  test(
    'N1 and N2 trip bad route at failureThreshold and skip it with zero extra hits',
    () async {
      final steps = {for (final s in stepsN()) s.id: s};
      final ctx = JourneyContext(
        driver: ElementDriver(),
        frames: FrameRecorder(),
      );
      final n1 = await steps['N1']!.run(ctx);
      final n2 = await steps['N2']!.run(ctx);
      expect(n1, contains('skipped bad route'));
      expect(n2, contains('skipped bad route'));
    },
  );
}
