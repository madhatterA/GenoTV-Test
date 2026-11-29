import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/system_chrome_reset.dart';

void main() {
  test('mobile reset: edge-to-edge bars and all orientations', () async {
    SystemUiMode? mode;
    List<DeviceOrientation>? orientations;
    await resetSystemChrome(
      setMode: (m) async => mode = m,
      setOrientations: (o) async => orientations = o,
      mobile: true,
    );
    expect(mode, SystemUiMode.edgeToEdge);
    expect(orientations, containsAll(DeviceOrientation.values));
  });

  test('desktop is left alone', () async {
    var called = false;
    await resetSystemChrome(
      setMode: (_) async => called = true,
      setOrientations: (_) async => called = true,
      mobile: false,
    );
    expect(called, isFalse);
  });
}
