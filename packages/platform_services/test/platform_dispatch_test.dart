import 'package:flutter_test/flutter_test.dart';
import 'package:platform_services/platform_services.dart';

void main() {
  test('tvOS is its own platform, distinct from iOS', () {
    expect(PlatformDispatch.fromOperatingSystem('tvos'), PlatformKind.tvos);
    expect(PlatformDispatch.fromOperatingSystem('ios'), PlatformKind.ios);
    expect(PlatformDispatch.fromOperatingSystem('macos'), PlatformKind.macos);
    expect(
      PlatformDispatch.fromOperatingSystem('linux'),
      PlatformKind.unsupported,
    );
  });
}
