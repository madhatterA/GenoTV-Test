import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_surface/video_surface.dart';

const _channel = MethodChannel('video_surface');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final calls = <MethodCall>[];

  void mockNative(Future<Object?> Function(MethodCall) handler) {
    calls.clear();
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (c) {
          calls.add(c);
          return handler(c);
        });
  }

  tearDown(() {
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });

  test(
    'Android options use the pinned mpv embeddedfonts name and bundled font',
    () async {
      mockNative(
        (call) async => call.method == 'create'
            ? {
                'id': 41,
                'headroom': 1.0,
                'fontsDir': '/bundled/fonts',
                'overlaySupported': true,
              }
            : null,
      );
      final options = <(String, String)>[];
      final surface = await NativeVideoSurface.create(
        handle: Future.value(123),
        hdrSource: const Stream.empty(),
        operatingSystem: 'android',
        mpv: (properties, {required reseek}) async =>
            options.addAll(properties),
      );
      try {
        expect(surface.state.value.mode, SurfaceMode.sdrNative);
        expect(options, contains(('embeddedfonts', 'yes')));
        expect(options, contains(('sub-font', 'Vazirmatn')));
        expect(options, contains(('sub-fonts-dir', '/bundled/fonts')));
      } finally {
        await surface.dispose();
      }
    },
  );

  group('resolveSurfaceState', () {
    test('HDR source on EDR display is hdrNative', () {
      final s = resolveSurfaceState(edrHeadroom: 6.15, hdrSource: true);
      expect(s.mode, SurfaceMode.hdrNative);
      expect(s.reason, contains('6.15'));
    });

    test(
      'SDR source on EDR display is sdrNative with the source as reason',
      () {
        final s = resolveSurfaceState(edrHeadroom: 16, hdrSource: false);
        expect(s.mode, SurfaceMode.sdrNative);
        expect(s.reason, contains('SDR'));
      },
    );

    test(
      'HDR source without EDR headroom drops to sdrNative, never hdrNative',
      () {
        final s = resolveSurfaceState(edrHeadroom: 1.0, hdrSource: true);
        expect(s.mode, SurfaceMode.sdrNative);
        expect(s.reason, contains('no EDR headroom'));
      },
    );
  });

  group('NativeVideoSurface', () {
    test('source update errors report texture instead of escaping', () async {
      mockNative((call) async {
        if (call.method == 'source') {
          throw PlatformException(
            code: 'source_failed',
            message: 'color update',
          );
        }
        return {'id': 21, 'headroom': 6.0};
      });
      final hdr = StreamController<bool>.broadcast();
      final surface = await NativeVideoSurface.create(
        handle: Future.value(1),
        hdrSource: hdr.stream,
      );
      hdr.add(true);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(surface.state.value.mode, SurfaceMode.texture);
      expect(surface.state.value.reason, contains('color update'));
      await surface.dispose();
      await hdr.close();
    });

    test('in-flight source update cannot publish after disposal', () async {
      final source = Completer<Object?>();
      mockNative(
        (call) async => call.method == 'source'
            ? source.future
            : {'id': 22, 'headroom': 6.0},
      );
      final hdr = StreamController<bool>.broadcast();
      final surface = await NativeVideoSurface.create(
        handle: Future.value(1),
        hdrSource: hdr.stream,
      );
      hdr.add(true);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await surface.dispose();
      source.complete(null);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await hdr.close();
    });

    test('create reports the native headroom and follows HDR source and screen changes', () async {
      mockNative(
        (c) async => {'id': 7, 'edr': 1.0, 'potential': 16.0, 'headroom': 16.0},
      );
      final hdr = StreamController<bool>();
      final surface = await NativeVideoSurface.create(
        handle: Future.value(1234),
        hdrSource: hdr.stream,
      );

      expect(calls.single.method, 'create');
      expect(calls.single.arguments, {'handle': 1234});
      expect(surface.state.value.mode, SurfaceMode.sdrNative);

      hdr.add(true);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(calls.last.method, 'source');
      expect(calls.last.arguments, {'id': 7, 'hdr': true});
      expect(surface.state.value.mode, SurfaceMode.hdrNative);

      // Window moved to a display without EDR: native reports headroom 1.0.
      await TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            'video_surface',
            const StandardMethodCodec().encodeMethodCall(
              const MethodCall('screen', {
                'id': 7,
                'edr': 1.0,
                'potential': 1.0,
                'headroom': 1.0,
              }),
            ),
            (_) {},
          );
      expect(surface.state.value.mode, SurfaceMode.sdrNative);
      expect(surface.state.value.reason, contains('no EDR headroom'));

      await surface.dispose();
      await hdr.close();
    });

    test(
      'a native runtime failure drops the state to texture with its message',
      () async {
        mockNative(
          (c) async => {
            'id': 5,
            'edr': 1.0,
            'potential': 16.0,
            'headroom': 16.0,
          },
        );
        final surface = await NativeVideoSurface.create(
          handle: Future.value(1),
          hdrSource: const Stream.empty(),
        );

        await TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
              'video_surface',
              const StandardMethodCodec().encodeMethodCall(
                const MethodCall('failed', {
                  'id': 5,
                  'message': 'Metal: IOSurface 10x10 allocation failed',
                }),
              ),
              (_) {},
            );
        expect(surface.state.value.mode, SurfaceMode.texture);
        expect(
          surface.state.value.reason,
          contains('IOSurface 10x10 allocation failed'),
        );
        await surface.dispose();
      },
    );

    test(
      'create failure is reported as texture with the native reason',
      () async {
        mockNative(
          (c) async => throw PlatformException(
            code: 'create_failed',
            message: 'no 3.2 core pixel format',
          ),
        );
        final surface = await NativeVideoSurface.create(
          handle: Future.value(1),
          hdrSource: const Stream.empty(),
        );

        expect(surface.state.value.mode, SurfaceMode.texture);
        expect(
          surface.state.value.reason,
          'create_failed: no 3.2 core pixel format',
        );
        expect(surface.build, throwsStateError);
        expect(await surface.probe(), isEmpty);
        await surface.dispose();
        expect(calls.map((c) => c.method), ['create']);
      },
    );

    test('dispose releases the native surface once', () async {
      mockNative(
        (c) async => c.method == 'create'
            ? {'id': 3, 'edr': 1.0, 'potential': 1.0, 'headroom': 1.0}
            : null,
      );
      final surface = await NativeVideoSurface.create(
        handle: Future.value(1),
        hdrSource: const Stream.empty(),
      );
      await surface.dispose();
      await surface.dispose();

      expect(calls.map((c) => c.method), ['create', 'dispose']);
      expect(calls.last.arguments, {'id': 3});
    });
  });

  group('surface selection', () {
    test('an OS without a native surface keeps the texture path', () async {
      final surface = await NativeVideoSurface.create(
        handle: Future.value(1),
        hdrSource: const Stream.empty(),
        operatingSystem: 'linux',
      );
      expect(surface.state.value.mode, SurfaceMode.texture);
      expect(surface.state.value.reason, contains('not implemented'));
    });

    test('android without an mpv control falls back to texture', () async {
      calls.clear();
      final surface = await NativeVideoSurface.create(
        handle: Future.value(1),
        hdrSource: const Stream.empty(),
        operatingSystem: 'android',
      );
      expect(surface.state.value.mode, SurfaceMode.texture);
      expect(surface.state.value.reason, contains('mpv control'));
      expect(calls, isEmpty);
    });

    test(
      'android mpv option failure releases unattached native state and throws',
      () async {
        mockNative(
          (c) async => c.method == 'create'
              ? {'id': 3, 'headroom': 1.0, 'overlaySupported': true}
              : null,
        );
        await expectLater(
          NativeVideoSurface.create(
            handle: Future.value(1),
            hdrSource: const Stream.empty(),
            operatingSystem: 'android',
            mpv: (props, {required reseek}) async =>
                throw StateError('rejected'),
          ),
          throwsA(
            isA<AndroidSurfaceException>().having(
              (error) => error.message,
              'message',
              contains('rejected'),
            ),
          ),
        );
        expect(calls.map((c) => c.method), ['create', 'dispose']);
      },
    );
  });

  group('android surface', () {
    test('attached completes only after wid and vo are applied', () async {
      mockNative(
        (c) async => c.method == 'create'
            ? {'id': 9, 'headroom': 10.0, 'overlaySupported': true}
            : null,
      );
      final applied = <List<(String, String)>>[];
      final surface = await NativeVideoSurface.create(
        handle: Future.value(1),
        hdrSource: const Stream.empty(),
        operatingSystem: 'android',
        mpv: (props, {required reseek}) async => applied.add(props),
      );
      var done = false;
      unawaited(surface.attached.then((_) => done = true));
      await Future<void>.delayed(Duration.zero);
      expect(done, isFalse);
      final reply = Completer<void>();
      await TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            'video_surface',
            const StandardMethodCodec().encodeMethodCall(
              const MethodCall('surface', {
                'id': 9,
                'wid': 5,
                'overlayWid': 6,
                'width': 1920,
                'height': 1080,
              }),
            ),
            (_) => reply.complete(),
          );
      await reply.future;
      await surface.attached;
      expect(done, isTrue);
      expect(applied.last, contains(('wid', '5')));
      Future<void> send(int wid) async {
        final r = Completer<void>();
        await TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
              'video_surface',
              const StandardMethodCodec().encodeMethodCall(
                MethodCall('surface', {
                  'id': 9,
                  'wid': wid,
                  'overlayWid': wid,
                  'width': 1920,
                  'height': 1080,
                }),
              ),
              (_) => r.complete(),
            );
        await r.future;
      }

      await send(0);
      var again = false;
      unawaited(surface.attached.then((_) => again = true));
      await Future<void>.delayed(Duration.zero);
      expect(again, isFalse);
      await send(7);
      await surface.attached;
      await surface.dispose();
    });

    test('PGS and VobSub keep HDR and the same mpv instance', () async {
      mockNative(
        (c) async => c.method == 'create'
            ? {'id': 8, 'headroom': 10.0, 'overlaySupported': true}
            : null,
      );
      final applied = <List<(String, String)>>[];
      final hdr = StreamController<bool>();
      final track = StreamController<void>.broadcast();
      var codec = 'subrip';
      final hdrApplied = Completer<void>();
      final observed = <String>[];
      final surface = await NativeVideoSurface.create(
        handle: Future.value(1),
        hdrSource: hdr.stream,
        operatingSystem: 'android',
        mpv: (props, {required reseek}) async {
          applied.add(props);
          if (props.contains(('vo', 'mediacodec_embed')) &&
              !hdrApplied.isCompleted) {
            hdrApplied.complete();
          }
        },
        feed: AndroidPlayerFeed(
          read: (name) async => switch (name) {
            'current-tracks/sub/codec' => codec,
            'hwdec' => 'mediacodec',
            'keepaspect' => 'yes',
            'sub-visibility' => 'yes',
            _ => '0',
          },
          observe: (name, changed) async => observed.add(name),
          unobserve: (name) async => observed.remove(name),
          subtitleText: const Stream.empty(),
          videoSize: const Stream.empty(),
          subtitleTrack: track.stream,
        ),
      );
      try {
        final reply = Completer<void>();
        await TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
              'video_surface',
              const StandardMethodCodec().encodeMethodCall(
                const MethodCall('surface', {
                  'id': 8,
                  'wid': 5,
                  'overlayWid': 6,
                  'width': 1920,
                  'height': 1080,
                }),
              ),
              (_) => reply.complete(),
            );
        await reply.future;
        hdr.add(true);
        await hdrApplied.future;
        final count = applied.length;
        for (final next in ['hdmv_pgs_subtitle', 'dvd_subtitle', 'subrip']) {
          codec = next;
          track.add(null);
        }
        await track.close();
        expect(surface.state.value.mode, SurfaceMode.hdrNative);
        expect(surface.nativeSubtitleOverlay.value, isTrue);
        expect(applied, hasLength(count));
        expect(applied.last, contains(('vo', 'mediacodec_embed')));
        expect(applied.last, contains(('hwdec', 'mediacodec')));
        expect(applied.last, contains(('sub-visibility', 'yes')));
        expect(
          applied.expand((batch) => batch),
          isNot(contains(('hwdec', 'mediacodec-copy'))),
        );
        expect(calls.where((c) => c.method == 'create'), hasLength(1));
        expect(calls.where((c) => c.method == 'source').single.arguments, {
          'id': 8,
          'hdr': true,
        });
      } finally {
        await surface.dispose();
        expect(observed, isEmpty);
        await hdr.close();
      }
    });
  });
}
