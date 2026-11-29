import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'harness/guarded_async.dart';

void main() {
  test('a failed guarded async body completes and retains its error', () async {
    final failure = StateError('guarded body failed');
    final errors = <Object>[];
    await captureAsyncErrors(() async {
      throw failure;
    }, (error, stack) => errors.add(error));
    expect(errors, [same(failure)]);
  });

  test(
    'unawaited errors remain captured while body cleanup completes',
    () async {
      final failure = StateError('unawaited work failed');
      final errors = <Object>[];
      var cleaned = false;
      await captureAsyncErrors(() async {
        final delivered = Completer<void>();
        scheduleMicrotask(() {
          try {
            throw failure;
          } finally {
            delivered.complete();
          }
        });
        await delivered.future;
        cleaned = true;
      }, (error, stack) => errors.add(error));
      expect(cleaned, isTrue);
      expect(errors, [same(failure)]);
    },
  );
}
