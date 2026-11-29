import 'dart:async';

Future<void> captureAsyncErrors(
  Future<void> Function() body,
  void Function(Object, StackTrace) onError,
) {
  // An errored inner-zone future cannot complete an outer-zone await.
  final completed = Completer<void>();
  runZonedGuarded(() {
    unawaited(
      Future<void>.sync(body).then<void>(
        (_) => completed.complete(),
        onError: (Object error, StackTrace stack) {
          try {
            onError(error, stack);
            completed.complete();
          } catch (error, stack) {
            completed.completeError(error, stack);
          }
        },
      ),
    );
  }, onError);
  return completed.future;
}
