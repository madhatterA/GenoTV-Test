import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/http/ffi/aria2_ffi_backend.dart';
import 'package:transport/src/http/ffi/aria2_ffi_session.dart';

void main() {
  const rejected = Aria2FfiException('removeDownload', 'removeDownload failed: -1', -1);

  test('a window that already finished is not removed and is not a failure', () async {
    var removed = 0;
    await removeWindowDownload(
      state: () => 3, // complete
      remove: () async {
        removed++;
        throw rejected;
      },
      awaitStopped: () async {},
    );
    expect(removed, 0);
  });

  test('a gone handle is not a failure', () async {
    await removeWindowDownload(
      state: () => throw const Aria2FfiException('status', 'no handle', -3),
      remove: () async => throw rejected,
      awaitStopped: () async {},
    );
  });

  test('a running window is removed and awaited', () async {
    final calls = <String>[];
    await removeWindowDownload(
      state: () => 1,
      remove: () async => calls.add('remove'),
      awaitStopped: () async => calls.add('stopped'),
    );
    expect(calls, ['remove', 'stopped']);
  });

  test('-1 for a window that finished during the call is ignored; for a running one it is rethrown', () async {
    var state = 1;
    await removeWindowDownload(
      state: () => state,
      remove: () async {
        state = 3;
        throw rejected;
      },
      awaitStopped: () async {},
    );
    await expectLater(
      removeWindowDownload(
        state: () => 1,
        remove: () async => throw rejected,
        awaitStopped: () async {},
      ),
      throwsA(same(rejected)),
    );
  });
}
