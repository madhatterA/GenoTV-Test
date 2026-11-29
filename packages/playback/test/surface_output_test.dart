import 'dart:async';

import 'package:core/core.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:playback/playback.dart';
import 'package:playback/src/surface/surface_output.dart';
import 'package:video_surface/video_surface.dart' as native;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('video_surface');
  late StreamController<bool> hdr;
  late List<String> calls;
  late MemoryLogger logger;
  late SurfaceOutput output;
  Object? createError;
  setUp(() {
    hdr = StreamController<bool>.broadcast();
    calls = [];
    logger = MemoryLogger();
    createError = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          if (call.method == 'create') {
            if (createError != null) throw createError!;
            return {'id': 9, 'headroom': 6.0};
          }
          return null;
        });
    output = SurfaceOutput(
      attach: () => native.NativeVideoSurface.create(
        handle: Future.value(123),
        hdrSource: hdr.stream,
      ),
      texture: () async => calls.add('texture'),
      logger: logger,
      onError: (error, stack) => fail('$error'),
    );
  });
  tearDown(() async {
    await output.dispose();
    await hdr.close();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });
  Future<void> event(String method, Map<String, Object> values) async {
    final reply = Completer<void>();
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          'video_surface',
          const StandardMethodCodec().encodeMethodCall(
            MethodCall(method, {'id': 9, ...values}),
          ),
          (_) => reply.complete(),
        );
    await reply.future;
  }

  test('headroom changes alone are not logged; a mode change is', () async {
    await output.prepare();
    for (final h in [5.0, 4.0, 3.0, 2.0]) {
      await event('screen', {'headroom': h});
    }
    List<String> lines() => [
      for (final r in logger.records)
        if (r.message.startsWith('video surface')) r.message,
    ];
    expect(lines(), hasLength(1));
    hdr.add(true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(lines(), hasLength(2));
    expect(lines().last, contains('hdrNative'));
  });

  test(
    'native follows HDR source and live HDR off/on without texture',
    () async {
      await output.prepare();
      expect(output.mode.value.kind, SurfaceModeKind.sdrNative);
      hdr.add(true);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(output.mode.value.kind, SurfaceModeKind.hdrNative);
      await event('screen', {'headroom': 1.0});
      expect(output.mode.value.kind, SurfaceModeKind.sdrNative);
      expect(output.mode.value.reason, contains('no EDR headroom'));
      await event('screen', {'headroom': 6.0});
      expect(output.mode.value.kind, SurfaceModeKind.hdrNative);
      expect(calls, isNot(contains('texture')));
    },
  );
  test('creation failure selects texture with actual logged reason', () async {
    createError = PlatformException(
      code: 'create_failed',
      message: 'no Metal device',
    );
    await output.prepare();
    expect(output.mode.value.kind, SurfaceModeKind.texture);
    expect(output.mode.value.reason, contains('no Metal device'));
    expect(calls.last, 'texture');
    expect(logger.records.last.message, contains('no Metal device'));
  });
  test(
    'runtime failure releases native before texture and stays sticky',
    () async {
      await output.prepare();
      final fallbackComplete = Completer<void>();
      output.mode.addListener(() {
        if (output.mode.value.kind == SurfaceModeKind.texture) {
          fallbackComplete.complete();
        }
      });
      await event('failed', {'message': 'render context lost'});
      await fallbackComplete.future;
      expect(output.mode.value.kind, SurfaceModeKind.texture);
      expect(output.mode.value.reason, contains('render context lost'));
      expect(calls.sublist(calls.length - 2), ['dispose', 'texture']);
      expect(output.nativeSurface, isNull);
      await event('screen', {'headroom': 6.0});
      expect(output.mode.value.kind, SurfaceModeKind.texture);
      expect(logger.records.last.message, contains('render context lost'));
    },
  );
  test(
    'dispose waits for preparation and releases native exactly once',
    () async {
      final preparation = output.prepare();
      await output.dispose();
      await preparation;
      await output.dispose();
      expect(calls.where((method) => method == 'dispose'), hasLength(1));
    },
  );
  test('a native failure ends in texture mode and resumes playback', () async {
    await output.dispose();
    output = SurfaceOutput(
      attach: () => native.NativeVideoSurface.create(
        handle: Future.value(123),
        hdrSource: hdr.stream,
      ),
      texture: () async => calls.add('texture'),
      resume: () async => calls.add('resume'),
      logger: logger,
      onError: (error, stack) => fail('$error'),
    );
    await output.prepare();
    await event('failed', {'message': 'Failed initializing vulkan device'});
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(output.mode.value.kind, SurfaceModeKind.texture);
    expect(calls.sublist(calls.indexOf('texture')), ['texture', 'resume']);
  });

  test(
    'Android creation error logs and reports without creating texture',
    () async {
      await output.dispose();
      final errors = <Object>[];
      final flutterErrors = <FlutterErrorDetails>[];
      final previous = FlutterError.onError;
      FlutterError.onError = flutterErrors.add;
      output = SurfaceOutput(
        attach: () => native.NativeVideoSurface.create(
          handle: Future.value(123),
          hdrSource: hdr.stream,
          operatingSystem: 'android',
          mpv: (properties, {required reseek}) async {},
        ),
        texture: () async => calls.add('texture'),
        logger: logger,
        onError: (error, stack) => errors.add(error),
      );
      createError = PlatformException(
        code: 'overlay_creation_failed',
        message: 'translucent Surface unavailable',
      );
      try {
        await expectLater(
          output.prepare(),
          throwsA(isA<native.AndroidSurfaceException>()),
        );
        expect(calls, ['create']);
        expect(errors.single, isA<native.AndroidSurfaceException>());
        expect(flutterErrors.single.exception, same(errors.single));
        expect(logger.records.single.level, LogLevel.error);
        expect(
          logger.records.single.message,
          'Android native overlay creation failed',
        );
        await output.dispose(engineDisposed: true);
        expect(calls, isNot(contains('texture')));
      } finally {
        FlutterError.onError = previous;
      }
    },
  );

  test(
    'Android runtime failure reaches logger and onError while retaining HDR',
    () async {
      await output.dispose();
      final errors = <Object>[];
      final flutterErrors = <FlutterErrorDetails>[];
      final previous = FlutterError.onError;
      final hdrApplied = Completer<void>();
      FlutterError.onError = flutterErrors.add;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call.method);
            return call.method == 'create'
                ? {'id': 9, 'headroom': 6.0, 'overlaySupported': true}
                : null;
          });
      output = SurfaceOutput(
        attach: () => native.NativeVideoSurface.create(
          handle: Future.value(123),
          hdrSource: hdr.stream,
          operatingSystem: 'android',
          mpv: (properties, {required reseek}) async {
            if (properties.contains(('vo', 'mediacodec_embed')) &&
                !hdrApplied.isCompleted) {
              hdrApplied.complete();
            }
          },
        ),
        texture: () async => calls.add('texture'),
        logger: logger,
        onError: (error, stack) => errors.add(error),
      );
      try {
        await output.prepare();
        await event('surface', {
          'wid': 20,
          'overlayWid': 21,
          'width': 1920,
          'height': 1080,
        });
        hdr.add(true);
        await hdrApplied.future;
        await event('failed', {
          'fatal': true,
          'message': 'overlay surface lost',
        });
        expect(output.mode.value.kind, SurfaceModeKind.hdrNative);
        expect(output.nativeSurface, isNotNull);
        expect(errors.single.toString(), contains('overlay surface lost'));
        expect(flutterErrors.single.exception, same(errors.single));
        expect(logger.records.last.level, LogLevel.error);
        expect(logger.records.last.message, 'Android subtitle overlay failed');
        expect(calls, isNot(contains('texture')));
        await output.dispose(engineDisposed: true);
        expect(calls.where((method) => method == 'dispose'), hasLength(1));
      } finally {
        FlutterError.onError = previous;
      }
    },
  );
}
