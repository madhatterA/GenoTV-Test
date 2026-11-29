import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:core/core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/crash_capture.dart';

void failIsolate(Object? _) => throw StateError('forced child isolate error');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late CrashCapture capture;
  late CrashLog log;
  setUp(() {
    directory = Directory.systemTemp.createTempSync('p09-capture-');
    log = CrashLog(directory);
    capture = CrashCapture(log, MemoryLogger());
  });
  tearDown(() {
    capture.dispose();
    directory.deleteSync(recursive: true);
  });

  test(
    'framework and dispatcher callbacks persist and preserve prior handlers',
    () {
      final framework = FlutterError.onError;
      final dispatcher = PlatformDispatcher.instance.onError;
      var presented = 0;
      FlutterError.onError = (_) => presented++;
      PlatformDispatcher.instance.onError = (_, _) => false;
      addTearDown(() {
        FlutterError.onError = framework;
        PlatformDispatcher.instance.onError = dispatcher;
      });
      capture.install();
      expect(() => capture.install(), throwsStateError);
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: StateError('framework'),
          stack: StackTrace.fromString('widget-stack'),
        ),
      );
      expect(
        PlatformDispatcher.instance.onError!(
          StateError('dispatcher'),
          StackTrace.fromString('root-stack'),
        ),
        isFalse,
      );
      expect(presented, 1);
      expect(log.readLogs(), contains('widget-stack'));
      expect(log.readLogs(), contains('root-stack'));
      capture.dispose();
      expect(
        PlatformDispatcher.instance.onError!(
          StateError('restored'),
          StackTrace.empty,
        ),
        isFalse,
      );
    },
  );

  test(
    'paused child isolate errors reach capture without racing its listener',
    () async {
      final received = Completer<void>();
      capture = CrashCapture(
        log,
        ConsoleLogger(sink: (_) => received.complete()),
      );
      capture.install();
      final exited = ReceivePort();
      addTearDown(exited.close);
      final isolate = await Isolate.spawn(
        failIsolate,
        null,
        paused: true,
        onExit: exited.sendPort,
      );
      addTearDown(() => isolate.kill(priority: Isolate.immediate));
      capture.listenTo(isolate);
      isolate.resume(isolate.pauseCapability!);
      await exited.first;
      await received.future;
      expect(log.readLogs(), contains('forced child isolate error'));
      expect(log.readLogs(), contains('failIsolate'));
    },
  );
}
