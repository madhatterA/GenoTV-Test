import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/composition.dart';

void main() {
  isTvTests();
}

void isTvTests() {
  test('tvOS probe isTv=true selects the TV layout', () {
    expect(AppComposition.isTvFrom(const {'isTv': 'true'}), isTrue);
  });
  test('Android phone probe selects the phone layout', () {
    expect(AppComposition.isTvFrom(const {'isTv': 'false'}), isFalse);
    expect(AppComposition.isTvFrom(const {}), isFalse);
  });
}
