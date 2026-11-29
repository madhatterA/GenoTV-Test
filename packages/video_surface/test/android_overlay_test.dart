import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_surface/video_surface.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('video_surface');
  late StreamController<bool> hdr;
  late NativeVideoSurface surface;
  late List<List<(String, String)>> applied;
  late Map<String, String> properties;
  late List<MethodCall> nativeCalls;
  late List<FlutterErrorDetails> failures;
  FlutterExceptionHandler? previousError;
  Completer<void>? hdrApplied;
  Future<void> Function(List<(String, String)>)? beforeApply;
  setUp(() async {
    hdr = StreamController<bool>.broadcast();
    hdrApplied = null;
    beforeApply = null;
    applied = [];
    properties = {};
    nativeCalls = [];
    failures = [];
    previousError = FlutterError.onError;
    FlutterError.onError = failures.add;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          nativeCalls.add(call);
          if (call.method == 'create') {
            return {'id': 101, 'headroom': 10.0, 'overlaySupported': true};
          }
          return null;
        });
    surface = await NativeVideoSurface.create(
      handle: Future.value(1),
      hdrSource: hdr.stream,
      operatingSystem: 'android',
      mpv: (values, {required reseek}) async {
        await beforeApply?.call(values);
        applied.add(values);
        for (final (name, value) in values) {
          properties[name] = value;
        }
        if (values.contains(('vo', 'mediacodec_embed')) &&
            hdrApplied != null &&
            !hdrApplied!.isCompleted) {
          hdrApplied!.complete();
        }
      },
    );
  });
  tearDown(() async {
    await surface.dispose();
    await hdr.close();
    FlutterError.onError = previousError;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });
  Future<void> event(String method, Map<String, Object> args) async {
    final reply = Completer<void>();
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          'video_surface',
          const StandardMethodCodec().encodeMethodCall(
            MethodCall(method, {'id': 101, ...args}),
          ),
          (_) => reply.complete(),
        );
    await reply.future;
  }

  Future<void> ready() => event('surface', {
    'wid': 7,
    'overlayWid': 8,
    'width': 1280,
    'height': 720,
  });
  Future<void> hdrMode() async {
    hdrApplied = Completer<void>();
    hdr.add(true);
    await hdrApplied!.future;
  }

  test(
    'HDR binds overlay before vo and keeps software subtitles visible',
    () async {
      await ready();
      await hdrMode();
      final binding = applied.lastWhere(
        (v) => v.contains(('vo', 'mediacodec_embed')),
      );
      expect(
        binding.indexOf(('vo-mediacodec-embed-overlay-surface', '8')),
        lessThan(binding.indexOf(('vo', 'mediacodec_embed'))),
      );
      expect(properties['hwdec'], 'mediacodec');
      expect(properties['sub-visibility'], 'yes');
      expect(surface.state.value.mode, SurfaceMode.hdrNative);
      expect(failures, isEmpty);
    },
  );
  test(
    'overlay recreate with unchanged video handle detaches and rebinds',
    () async {
      await ready();
      await hdrMode();
      await event('surface', {
        'wid': 7,
        'overlayWid': 0,
        'width': 0,
        'height': 0,
      });
      expect(properties['vo'], 'null');
      expect(properties['vid'], 'no');
      final count = applied
          .where((v) => v.contains(('vo', 'mediacodec_embed')))
          .length;
      await event('surface', {
        'wid': 7,
        'overlayWid': 9,
        'width': 1280,
        'height': 720,
      });
      expect(properties['vo'], 'mediacodec_embed');
      expect(properties['vo-mediacodec-embed-overlay-surface'], '9');
      expect(
        applied.where((v) => v.contains(('vo', 'mediacodec_embed'))).length,
        count + 1,
      );
      expect(
        nativeCalls.where((c) => c.method == 'releaseRetired'),
        isNotEmpty,
      );
    },
  );
  test('a second open on a reused surface waits for and gets the next window', () async {
    await ready();
    await surface.attached.timeout(const Duration(seconds: 1));
    // The previous PlayerScreen's view goes away: the engine detaches and the next open must wait again.
    await event('surface', {'wid': 0, 'overlayWid': 0, 'width': 0, 'height': 0});
    var attached = false;
    final second = surface.attached.then((_) => attached = true);
    await Future<void>.delayed(Duration.zero);
    expect(attached, isFalse);
    // The next PlayerScreen's view brings a new window with new handles.
    await event('surface', {'wid': 21, 'overlayWid': 22, 'width': 1920, 'height': 1080});
    await second.timeout(const Duration(seconds: 1));
    expect(properties['wid'], '21');
    expect(properties['vo'], 'gpu');
  });
  test('a new window replacing the current one with no release in between rebinds mpv', () async {
    await ready();
    await surface.attached.timeout(const Duration(seconds: 1));
    await event('surface', {'wid': 21, 'overlayWid': 22, 'width': 1920, 'height': 1080});
    await surface.attached.timeout(const Duration(seconds: 1));
    expect(properties['wid'], '21');
    expect(properties['vo'], 'gpu');
    expect(failures, isEmpty);
  });
  test('video recreation restores HDR and replacement overlay', () async {
    await ready();
    await hdrMode();
    await event('surface', {
      'wid': 0,
      'overlayWid': 0,
      'width': 0,
      'height': 0,
    });
    await event('surface', {
      'wid': 12,
      'overlayWid': 13,
      'width': 1920,
      'height': 1080,
    });
    expect(properties['wid'], '12');
    expect(properties['vo-mediacodec-embed-overlay-surface'], '13');
    expect(properties['android-surface-size'], '1920x1080');
    expect(properties['vo'], 'mediacodec_embed');
  });
  test(
    'overlay error surfaces FlutterError without HDR texture fallback',
    () async {
      await ready();
      await hdrMode();
      await event('failed', {
        'fatal': true,
        'message': 'overlay reference failed',
      });
      expect(
        failures.single.exception.toString(),
        contains('overlay reference failed'),
      );
      expect(surface.state.value.mode, SurfaceMode.hdrNative);
      expect(properties['vo'], isNot('gpu'));
    },
  );
  test(
    'source channel failure reports FlutterError and preserves HDR',
    () async {
      await ready();
      await hdrMode();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            nativeCalls.add(call);
            if (call.method == 'source') {
              throw PlatformException(
                code: 'source_failed',
                message: 'HDR window update',
              );
            }
            return null;
          });
      final failed = Completer<void>();
      surface.failure.addListener(() => failed.complete());
      hdr.add(true);
      await failed.future;
      expect(surface.state.value.mode, SurfaceMode.hdrNative);
      expect(properties['vo'], 'mediacodec_embed');
      expect(
        failures.single.exception.toString(),
        contains('HDR window update'),
      );
      expect(
        applied.expand((batch) => batch),
        isNot(contains(('hwdec', 'mediacodec-copy'))),
      );
    },
  );

  test(
    'rejected detach retains refs until engine disposal acknowledgement',
    () async {
      await ready();
      await hdrMode();
      beforeApply = (values) async {
        if (values.contains(('vo', 'null'))) {
          throw StateError('vo=null rejected');
        }
      };
      final releaseCount = nativeCalls
          .where((call) => call.method == 'releaseRetired')
          .length;
      await expectLater(surface.dispose(), throwsStateError);
      expect(nativeCalls.where((call) => call.method == 'dispose'), isEmpty);
      expect(
        nativeCalls.where((call) => call.method == 'releaseRetired'),
        hasLength(releaseCount),
      );
      await surface.dispose(engineDisposed: true);
      expect(
        nativeCalls.where((call) => call.method == 'dispose'),
        hasLength(1),
      );
    },
  );

  test(
    'width and height only update size without rebinding either handle',
    () async {
      await ready();
      await hdrMode();
      final count = applied.length;
      final releases = nativeCalls
          .where((call) => call.method == 'releaseRetired')
          .length;
      await event('surface', {
        'wid': 7,
        'overlayWid': 8,
        'width': 640,
        'height': 360,
      });
      expect(applied.sublist(count), [
        [('android-surface-size', '640x360')],
      ]);
      expect(
        nativeCalls.where((call) => call.method == 'releaseRetired'),
        hasLength(releases),
      );
      expect(properties['vo'], 'mediacodec_embed');
    },
  );

  test(
    'concurrent attach and overlay recreate acknowledge each attached pair',
    () async {
      await ready();
      final entered = Completer<void>();
      final resume = Completer<void>();
      beforeApply = (values) async {
        if (values.contains(('vo', 'mediacodec_embed')) &&
            values.contains(('vo-mediacodec-embed-overlay-surface', '8'))) {
          entered.complete();
          await resume.future;
        }
      };
      hdr.add(true);
      await entered.future;
      final recreated = event('surface', {
        'wid': 7,
        'overlayWid': 9,
        'width': 1280,
        'height': 720,
      });
      resume.complete();
      await recreated;
      final acknowledgements = nativeCalls
          .where((call) => call.method == 'releaseRetired')
          .map((call) => call.arguments as Map)
          .toList();
      expect(acknowledgements[acknowledgements.length - 2], {
        'id': 101,
        'wid': 7,
        'overlayWid': 8,
      });
      expect(acknowledgements.last, {'id': 101, 'wid': 7, 'overlayWid': 9});
      expect(properties['vo-mediacodec-embed-overlay-surface'], '9');
      expect(properties['vo'], 'mediacodec_embed');
      expect(failures, isEmpty);
    },
  );

  test(
    'the user subtitle visibility remains off on HDR attach and recreate',
    () async {
      await surface.dispose();
      surface = await NativeVideoSurface.create(
        handle: Future.value(1),
        hdrSource: hdr.stream,
        operatingSystem: 'android',
        mpv: (values, {required reseek}) async {
          applied.add(values);
          for (final (name, value) in values) {
            properties[name] = value;
          }
          if (values.contains(('vo', 'mediacodec_embed')) &&
              hdrApplied != null &&
              !hdrApplied!.isCompleted) {
            hdrApplied!.complete();
          }
        },
        feed: AndroidPlayerFeed(
          read: (name) async => switch (name) {
            'sub-visibility' => 'no',
            'keepaspect' => 'yes',
            'hwdec' => 'mediacodec',
            _ => '0',
          },
          observe: (name, changed) async {},
          unobserve: (name) async {},
          subtitleText: const Stream.empty(),
          videoSize: const Stream.empty(),
          subtitleTrack: const Stream.empty(),
        ),
      );
      await ready();
      await hdrMode();
      await event('surface', {
        'wid': 7,
        'overlayWid': 9,
        'width': 1280,
        'height': 720,
      });
      expect(properties['sub-visibility'], 'no');
      final attachments = applied.where(
        (values) => values.contains(('vo', 'mediacodec_embed')),
      );
      expect(attachments, hasLength(2));
      expect(
        attachments.every(
          (values) => values.contains(('sub-visibility', 'no')),
        ),
        isTrue,
      );
    },
  );

  test('shared video and overlay geometry fits and zooms the viewport', () {
    const viewport = Size(1920, 1080);
    const fit = VideoFrame(aspect: 4 / 3);
    expect(fit.sizeIn(viewport), const Size(1440, 1080));
    expect(fit.copyWith(panscan: 1).sizeIn(viewport), const Size(1920, 1440));
    final zoomed = fit.copyWith(zoom: 1, panX: 0.1, panY: -0.25);
    final size = zoomed.sizeIn(viewport);
    expect(size, const Size(2880, 2160));
    expect(zoomed.shiftOf(size), const Offset(288, -540));
    expect(fit.copyWith(keepAspect: false).sizeIn(viewport), viewport);
  });
  test('mpv rejecting replacement overlay reports fatal error without HDR fallback', () async {
    await ready();
    await hdrMode();
    beforeApply = (values) async {
      if (values.contains(('vo-mediacodec-embed-overlay-surface', '9'))) {
        throw StateError('mpv rejected overlay Surface');
      }
    };
    final releases = nativeCalls
        .where((call) => call.method == 'releaseRetired')
        .length;
    await event('surface', {
      'wid': 7,
      'overlayWid': 9,
      'width': 1280,
      'height': 720,
    });
    expect(surface.state.value.mode, SurfaceMode.hdrNative);
    expect(
      failures.single.exception.toString(),
      contains('mpv rejected overlay Surface'),
    );
    expect(
      nativeCalls.where((call) => call.method == 'releaseRetired'),
      hasLength(releases),
    );
    expect(properties['vo'], 'mediacodec_embed');
  });
}
