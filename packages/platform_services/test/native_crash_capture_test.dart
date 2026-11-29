import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform_services/platform_services.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('native_crash_capture_test');
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return null;
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  NativeCrashCapture capture() =>
      NativeCrashCapture(channel: MethodPlatformChannel(methods: channel));

  test('installs the exact pending path and uninstalls', () async {
    final recorder = capture();
    await recorder.install('/data/crashes/native.pending');
    await recorder.uninstall();
    expect(calls.map((call) => call.method), [
      'crash.install',
      'crash.uninstall',
    ]);
    expect(calls.first.arguments, {'path': '/data/crashes/native.pending'});
  });

  test('native installation errors surface to caller', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async {
          throw PlatformException(
            code: 'crash.install',
            message: 'Permission denied',
          );
        });
    await expectLater(
      capture().install('/native.pending'),
      throwsA(isA<PlatformException>()),
    );
  });

  test('invalid paths never reach native code', () async {
    await expectLater(capture().install(''), throwsArgumentError);
    await expectLater(capture().install('/a\u0000b'), throwsArgumentError);
    expect(calls, isEmpty);
  });

  test('debug proof invokes actual native abort', () async {
    await capture().abortForProof();
    expect(calls.single.method, 'crash.proof.abort');
  });
}
