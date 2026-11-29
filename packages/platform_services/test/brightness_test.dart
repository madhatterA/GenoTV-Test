import 'package:contracts/contracts.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform_services/platform_services.dart';

final class _Channel implements PlatformChannel {
  _Channel(this.reply);

  final Object? Function(String method) reply;
  final calls = <(String, Object?)>[];

  @override
  Future<Object?> invoke(String method, [Object? arguments]) async {
    calls.add((method, arguments));
    return reply(method);
  }

  @override
  Stream<Object?> get events => const Stream.empty();

  @override
  Future<void> dispose() async {}
}

void main() {
  test('current reads the level; set clamps; restore calls native', () async {
    final channel = _Channel(
      (m) => m == PlatformMethods.brightnessGet
          ? {'supported': true, 'level': 0.4}
          : {'supported': true},
    );
    final service = BrightnessService(channel: channel);
    expect(await service.current(), 0.4);
    await service.set(1.7);
    await service.restore();
    expect(channel.calls.map((c) => c.$1), [
      'display.brightness.get',
      'display.brightness.set',
      'display.brightness.restore',
    ]);
    expect((channel.calls[1].$2 as Map)['level'], 1.0);
  });

  test('unsupported platform reports null, errors map to PlatformFailure', () async {
    expect(
      await BrightnessService(
        channel: _Channel((_) => {'supported': false}),
      ).current(),
      isNull,
    );
    final failing = BrightnessService(
      channel: _Channel(
        (_) => throw PlatformException(code: 'platform.unsupported'),
      ),
    );
    await expectLater(failing.current(), throwsA(isA<PlatformFailure>()));
  });
}
