import 'dart:async';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:contracts/fakes.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:video_player/platform_policy.dart';
import 'package:video_player/playback_insight.dart';
import 'package:video_player/playback_session.dart';
import 'package:transport/transport.dart' show HlsLoad, HlsSample, HlsThroughputSource;
import 'package:platform_services/platform_services.dart'
    show DiagnosticsCollector;

const _media = MediaItem(
  id: 'session-media',
  title: 'Session media',
  kind: MediaKind.movie,
);

SourceSpec _spec({int? bytes = 8000000000}) => SourceSpec(
  kind: SourceKind.httpUrl,
  uri: Uri.parse('https://example.invalid/session.mp4'),
  expectedBytes: bytes,
);

class _RejectingDisplay extends FakeDisplayModeService {
  String reason = 'Match Content is off';
  @override
  Future<DisplayModeLease?> matchFor({
    required double contentFps,
    int? width,
    int? height,
    String? dynamicRange,
  }) async {
    throw PlatformFailure.displaySwitchFailed(cause: reason);
  }
}

void main() {
  test('the next session creates its engine only after the last one released its own', () async {
    final gate = Completer<void>();
    final first = PlaybackSession(
      media: _media,
      streamSource: _RecordingSource(),
      source: _spec(),
      controllerFactory: FakePlaybackController.new,
      releaseController: (c) async {
        await gate.future;
        await c.dispose();
      },
    );
    await first.start();
    final closing = first.dispose();
    var created = false;
    final second = PlaybackSession(
      media: _media,
      streamSource: _RecordingSource(),
      source: _spec(),
      controllerFactory: () {
        created = true;
        return FakePlaybackController();
      },
    );
    final starting = second.start();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(created, isFalse);
    gate.complete();
    await closing;
    await starting;
    expect(created, isTrue);
    await second.dispose();
  });

  test('an HLS master opens as a one-variant master playlist holding the start variant and its audio', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      req.response.write(
        '#EXTM3U\n'
        '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",LANGUAGE="fa",NAME="Farsi",DEFAULT=YES,URI="fa.m3u8"\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=900,RESOLUTION=1280x720,AUDIO="a"\nv720.m3u8\n',
      );
      await req.response.close();
    });
    final controller = FakePlaybackController();
    final session = PlaybackSession(
      media: _media,
      streamSource: _RecordingSource(handle: (bytes, order) => _HlsHandle(Uri.parse('http://127.0.0.1:${server.port}/m.m3u8'))),
      source: SourceSpec(kind: SourceKind.hlsUrl, uri: Uri.parse('https://example.invalid/m.m3u8')),
      controllerFactory: () => controller,
    );
    addTearDown(session.dispose);
    await session.start();
    final opened = controller.openedUris.single;
    expect(opened.isScheme('file'), isTrue);
    final text = File.fromUri(opened).readAsStringSync();
    expect(text, contains('http://127.0.0.1:${server.port}/v720.m3u8'));
    expect(text, contains('NAME="Farsi"'));
    expect(controller.recordedExternalAudio, isEmpty);
  });

  group('HLS subtitle renditions', () {
    Future<HttpServer> origin({bool failSubtitles = false}) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final path = req.uri.path;
        if (path == '/m.m3u8') {
          req.response.write(
            '#EXTM3U\n'
            '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",LANGUAGE="en",NAME="English",URI="sub.m3u8"\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=900,RESOLUTION=1280x720,SUBTITLES="s"\nv720.m3u8\n',
          );
        } else if (path == '/sub.m3u8' && !failSubtitles) {
          req.response.write('#EXTM3U\n#EXTINF:6,\nf0.vtt\n#EXTINF:6,\nf1.vtt\n#EXT-X-ENDLIST\n');
        } else if (path.endsWith('.vtt')) {
          req.response.write('WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n${path.substring(1)}\n');
        } else {
          req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });
      return server;
    }

    test('are downloaded after open, joined and added as one local file; the opened master has none', () async {
      final server = await origin();
      final controller = _SubController();
      final session = PlaybackSession(
        media: _media,
        streamSource: _RecordingSource(handle: (bytes, order) => _HlsHandle(Uri.parse('http://127.0.0.1:${server.port}/m.m3u8'))),
        source: SourceSpec(kind: SourceKind.hlsUrl, uri: Uri.parse('https://example.invalid/m.m3u8')),
        controllerFactory: () => controller,
      );
      addTearDown(session.dispose);
      await session.start();
      expect(controller.openedUris.single.path, '/v720.m3u8');
      await controller.added.future.timeout(const Duration(seconds: 5));
      final (uri, title, language) = controller.subtitles.single;
      expect((uri.isScheme('file'), title, language), (true, 'English', 'en'));
      final text = File.fromUri(uri).readAsStringSync();
      expect('WEBVTT'.allMatches(text), hasLength(1));
      expect(text, allOf(contains('f0.vtt'), contains('f1.vtt')));
    });

    test('a failing download only warns: playback is open and nothing is added', () async {
      final server = await origin(failSubtitles: true);
      final controller = _SubController();
      final logger = MemoryLogger();
      final session = PlaybackSession(
        media: _media,
        streamSource: _RecordingSource(handle: (bytes, order) => _HlsHandle(Uri.parse('http://127.0.0.1:${server.port}/m.m3u8'))),
        source: SourceSpec(kind: SourceKind.hlsUrl, uri: Uri.parse('https://example.invalid/m.m3u8')),
        controllerFactory: () => controller,
        logger: logger,
      );
      addTearDown(session.dispose);
      await session.start();
      await controller.play();
      for (var i = 0; i < 50 && !logger.records.any((r) => r.message.contains('not loaded')); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(logger.records.where((r) => r.message.contains('not loaded')), isNotEmpty);
      expect(controller.subtitles, isEmpty);
      expect(controller.currentState.isPlaying, isTrue);
    });
  });

  test('a 3 s stall switches the HLS stream down: reopen at the current position on the lower variant', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      req.response.write(
        '#EXTM3U\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=640x360\nv360.m3u8\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=1280x720\nv720.m3u8\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080\nv1080.m3u8\n',
      );
      await req.response.close();
    });
    final handle = _AbrHandle(Uri.parse('http://127.0.0.1:${server.port}/m.m3u8'));
    final controller = FakePlaybackController();
    final logger = MemoryLogger();
    final session = PlaybackSession(
      media: _media,
      streamSource: _RecordingSource(handle: (bytes, order) => handle),
      source: SourceSpec(kind: SourceKind.hlsUrl, uri: Uri.parse('https://example.invalid/m.m3u8')),
      controllerFactory: () => controller,
      logger: logger,
    );
    addTearDown(session.dispose);
    await session.start();
    expect(controller.openedUris.single.path, '/v720.m3u8');
    controller
      ..setDuration(const Duration(hours: 1))
      ..setBufferedAhead(const Duration(seconds: 5));
    await controller.play();
    controller.advanceTo(const Duration(seconds: 60));
    // A short stall does nothing; one of 3 s (buffering, nothing buffered) switches one level down.
    controller
      ..setBufferedAhead(Duration.zero)
      ..setBuffering(true);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(controller.openedUris, hasLength(1));
    await Future<void>.delayed(const Duration(milliseconds: 4000));
    expect(controller.openedUris.map((u) => u.path), ['/v720.m3u8', '/v360.m3u8']);
    expect(controller.currentState.position, const Duration(seconds: 60));
    expect(
      logger.records.map((r) => r.message),
      contains(startsWith('HLS switch stall-down: 1500000 -> 500000 bit/s')),
    );
    // A switch is a reopen, not a stop: the position 0 it passes through is not saved as progress.
    expect(controller.currentState.isPlaying, isTrue);
  });

  test('a switch during a cache stall reopens playing (a stall pause is not the viewer pausing)', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      req.response.write(
        '#EXTM3U\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=640x360\nv360.m3u8\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=1280x720\nv720.m3u8\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080\nv1080.m3u8\n',
      );
      await req.response.close();
    });
    final handle = _AbrHandle(Uri.parse('http://127.0.0.1:${server.port}/m.m3u8'));
    final controller = FakePlaybackController();
    final logger = MemoryLogger();
    final session = PlaybackSession(
      media: _media,
      streamSource: _RecordingSource(handle: (bytes, order) => handle),
      source: SourceSpec(kind: SourceKind.hlsUrl, uri: Uri.parse('https://example.invalid/m.m3u8')),
      controllerFactory: () => controller,
      logger: logger,
    );
    addTearDown(session.dispose);
    await session.start();
    expect(controller.openedUris.single.path, '/v720.m3u8');
    controller
      ..setDuration(const Duration(hours: 1))
      ..setBufferedAhead(const Duration(seconds: 5));
    await controller.play();
    controller.setBuffering(true);
    await controller.pause(); // what the cache gate does
    controller
      ..setBufferedAhead(Duration.zero)
      ..advanceTo(const Duration(seconds: 60));
    await Future<void>.delayed(const Duration(milliseconds: 5500));
    expect(controller.openedUris.map((u) => u.path), ['/v720.m3u8', '/v360.m3u8']);
    expect(controller.currentState.position, const Duration(seconds: 60));
    expect(
      logger.records.map((r) => r.message),
      contains(startsWith('HLS switch stall-down: 1500000 -> 500000 bit/s')),
    );
    // A switch is a reopen, not a stop: the position 0 it passes through is not saved as progress.
    expect(controller.currentState.isPlaying, isTrue);
  });

  test('setting change during close never reaches the closed controller', () async {
    final settings = AppSettings(MemorySettingsStore());
    final controller = FakePlaybackController();
    final session = PlaybackSession(
      media: _media,
      streamSource: _RecordingSource(),
      source: _spec(),
      controllerFactory: () => controller,
      settings: settings,
    );
    await session.start();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final before = controller.recordedEngineOptions.length;
    final closing = session.dispose();
    await settings.setDefaultSubtitleSize('Large');
    await closing;
    await Future<void>(() {});
    expect(controller.recordedEngineOptions.length, before);
  });

  test('seek diagnostics report playing only after the target is reached', () async {
    final source = _RecordingSource();
    final controller = FakePlaybackController();
    final logger = MemoryLogger();
    final session = PlaybackSession(
      media: _media, streamSource: source, source: _spec(),
      controllerFactory: () => controller, logger: logger,
    );
    try {
      await session.start();
      controller.setDuration(const Duration(hours: 2));
      await controller.play();
      await controller.seek(const Duration(minutes: 30));
      await Future<void>(() {});
      await controller.play();
      await Future<void>(() {});
      expect(logger.records.where((r) => r.message.contains('-> playing')), hasLength(1));
      expect(logger.records.any((r) => r.message.contains('seek range_hint')), isTrue);
    } finally {
      await session.dispose();
    }
  });

  test('seek bridge estimates, clamps, and forwards one hint', () async {
    final source = _RecordingSource();
    final controller = FakePlaybackController();
    final session = PlaybackSession(
      media: _media,
      streamSource: source,
      source: _spec(),
      controllerFactory: () => controller,
    );

    await session.start();
    controller.setDuration(const Duration(hours: 2));
    await controller.seek(const Duration(minutes: 30));
    await Future<void>.delayed(Duration.zero);
    await controller.seek(const Duration(hours: 3));
    await Future<void>.delayed(Duration.zero);

    expect(source.handles.single.recordedSeekHints, [2000000000, 8000000000]);
    await session.dispose();
  });

  test('null byte size and zero duration produce no hint', () async {
    final source = _RecordingSource();
    final controller = FakePlaybackController();
    final session = PlaybackSession(
      media: _media,
      streamSource: source,
      source: _spec(bytes: null),
      controllerFactory: () => controller,
    );

    await session.start();
    await controller.seek(const Duration(minutes: 1));
    await Future<void>.delayed(Duration.zero);
    expect(source.handles.single.recordedSeekHints, isEmpty);
    await session.dispose();
  });

  test('resume seek is observed before controller.open completes', () async {
    final source = _RecordingSource();
    final controller = _StartAtController();
    final session = PlaybackSession(
      media: _media,
      streamSource: source,
      source: _spec(),
      controllerFactory: () => controller,
    );

    await session.start(resumeAt: const Duration(minutes: 30));
    await Future<void>.delayed(Duration.zero);

    expect(source.handles.single.recordedSeekHints, [2000000000]);
    await session.dispose();
  });

  test('a stalled source is waiting, not a failure; it resumes on ready', () async {
    final source = _RecordingSource();
    final session = PlaybackSession(
      media: _media,
      streamSource: source,
      source: _spec(),
      controllerFactory: () => FakePlaybackController(),
    );
    await session.start();
    final handle = source.handles.single;
    handle.setState(
      SourceState.stalled,
      failure: const TransportFailure.torrentStalled(cause: 'waiting'),
    );
    expect(session.snapshot.source?.state, SourceState.stalled);
    expect(session.snapshot.failure, isNull);
    handle.setState(SourceState.ready);
    expect(session.snapshot.source?.state, SourceState.ready);
    expect(session.snapshot.failure, isNull);
    handle.failWith(const TransportFailure.torrentNoPeers());
    expect(session.snapshot.failure, isNotNull);
    await session.dispose();
  });

  test('transport failure wins over playback failure', () async {
    final source = _RecordingSource();
    final controller = FakePlaybackController();
    final session = PlaybackSession(
      media: _media,
      streamSource: source,
      source: _spec(),
      controllerFactory: () => controller,
    );

    await session.start();
    final transport = const TransportFailure.torrentNoPeers();
    source.handles.single.failWith(transport);
    controller.failWith(
      const PlaybackFailure.decodeFailed(cause: 'decoder failure'),
    );
    await pumpEventQueue(times: 10);
    expect(session.snapshot.failure, same(transport));
    await session.dispose();
  });

  test('state bridge stays bounded for a playback burst', () async {
    final source = _RecordingSource();
    final controller = FakePlaybackController();
    final session = PlaybackSession(
      media: _media,
      streamSource: source,
      source: _spec(),
      controllerFactory: () => controller,
    );
    var updates = 0;
    final subscription = session.updates.listen((_) => updates++);

    await session.start();
    await pumpEventQueue(times: 5);
    final baseline = updates;
    for (var index = 0; index < 100; index++) {
      controller.advanceTo(Duration(milliseconds: index * 100));
    }
    await pumpEventQueue(times: 20);

    expect(updates - baseline, 100);
    await subscription.cancel();
    await session.dispose();
  });

  test('dispose orders controller before stream handle', () async {
    final order = <String>[];
    final source = _RecordingSource(order: order);
    final controller = _RecordingController(order);
    final session = PlaybackSession(
      media: _media,
      streamSource: source,
      source: _spec(),
      controllerFactory: () => controller,
    );

    await session.start();
    await session.dispose();

    expect(order, ['controller.dispose', 'handle.dispose']);
  });

  test(
    'dispose without progress persistence completes without a write wait',
    () async {
      final controller = _RecordingController(<String>[]);
      final session = PlaybackSession(
        media: _media,
        streamSource: _RecordingSource(),
        source: _spec(),
        controllerFactory: () => controller,
      );

      await session.start();
      await session.dispose();
      expect(session.controller, isNull);
    },
  );

  test(
    'async progress persistence completes before controller teardown',
    () async {
      final order = <String>[];
      final progress = _BlockingProgressRepository(order);
      final controller = _RecordingController(order);
      final session = PlaybackSession(
        media: _media,
        streamSource: _RecordingSource(order: order),
        source: _spec(),
        progress: progress,
        controllerFactory: () => controller,
      );

      await session.start();
      final disposal = session.dispose();
      await progress.started.future;
      expect(order, isNot(contains('controller.dispose')));
      progress.release.complete();
      await disposal;
      expect(order, contains('progress.upsert'));
      expect(
        order.indexOf('progress.upsert'),
        lessThan(order.indexOf('controller.dispose')),
      );
    },
  );

  test(
    'switchSource disposes the old pair and resumes at current position',
    () async {
      final order = <String>[];
      final source = _RecordingSource(order: order);
      final controllers = <_RecordingController>[];
      final session = PlaybackSession(
        media: _media,
        streamSource: source,
        source: _spec(),
        controllerFactory: () {
          final controller = _RecordingController(order);
          controllers.add(controller);
          return controller;
        },
      );

      await session.start();
      controllers.single.advanceTo(const Duration(minutes: 12));
      await session.switchSource(
        SourceSpec(
          kind: SourceKind.localFile,
          uri: Uri.parse('file:///session.mp4'),
          expectedBytes: 400,
        ),
      );

      expect(order.take(2), ['controller.dispose', 'handle.dispose']);
      expect(controllers[1].lastStartAt, const Duration(minutes: 12));
      await session.dispose();
    },
  );

  for (final entry in {
    'Auto': null,
    '2 GB': 2 * 1024 * 1024 * 1024,
    '5 GB': 5 * 1024 * 1024 * 1024,
    '10 GB': 10 * 1024 * 1024 * 1024,
    '20 GB': 20 * 1024 * 1024 * 1024,
  }.entries) {
    test('cache size limit ${entry.key} reaches the transport', () async {
      final settings = AppSettings(MemorySettingsStore());
      await settings.values.write(
        settingById('streaming.cacheSizeLimit'),
        entry.key,
      );
      final source = _RecordingSource();
      final session = PlaybackSession(
        media: _media,
        streamSource: source,
        source: _spec(),
        controllerFactory: FakePlaybackController.new,
        settings: settings,
      );

      await session.start();

      expect(source.options.single.cacheLimitBytes, entry.value);
      await session.dispose();
    });
  }

  test('a reused engine gets its rendering settings again; a fresh one only changes', () async {
    // P7 (bug_history 2026-11-08): Hardware decoding Off, then back to Auto, leaked into
    // every later video because the kept-alive engine was only sent changed settings.
    Future<Map<String, String>> openWith({
      Duration previous = Duration.zero,
      bool reused = false,
    }) async {
      final controller = FakePlaybackController()..setDuration(previous);
      final session = PlaybackSession(
        media: _media,
        streamSource: _RecordingSource(),
        source: _spec(),
        controllerFactory: () => controller,
        isReusedController: (_) => reused,
        settings: AppSettings(MemorySettingsStore()),
      );
      await session.start();
      await session.dispose();
      return controller.openedEngineOptions.single;
    }

    // Reused controllers (whether identified by isReusedController after
    // resetForReuse() cleared duration to zero, or by duration > 0) always
    // receive renderingEngineSettings().
    final fromDuration = await openWith(previous: const Duration(minutes: 5));
    expect(fromDuration, containsPair('hwdec', isNotEmpty));
    expect(fromDuration, containsPair('tone-mapping', 'auto'));
    final afterReset = await openWith(previous: Duration.zero, reused: true);
    expect(afterReset, containsPair('hwdec', isNotEmpty));
    expect(afterReset, containsPair('tone-mapping', 'auto'));
    // On platforms with a native hwdec API (macOS/iOS/Android/Windows),
    // changedEngineSettings already includes renderingEngineSettings() on fresh opens too.
    final fresh = await openWith(previous: Duration.zero, reused: false);
    if (Platform.isLinux) {
      expect(fresh, isNot(contains('hwdec')));
    } else {
      expect(fresh, containsPair('hwdec', isNotEmpty));
    }
  });

  test(
    'opening applies preferred languages and default subtitle size',
    () async {
      final settings = AppSettings(MemorySettingsStore());
      await settings.setPreferredAudioLanguage('fa');
      await settings.setPreferredSubtitleLanguage('fa');
      await settings.setDefaultSubtitleSize('Large');
      final controller = FakePlaybackController();
      final session = PlaybackSession(
        media: _media,
        streamSource: _RecordingSource(),
        source: _spec(),
        controllerFactory: () => controller,
        settings: settings,
      );

      await session.start();
      controller.setTracks(
        const TrackList(
          audio: [
            Track(id: 'a1', type: TrackType.audio, language: 'eng'),
            Track(id: 'a2', type: TrackType.audio, language: 'per'),
          ],
          subtitle: [
            Track(id: 's1', type: TrackType.subtitle, language: 'eng'),
            Track(id: 's2', type: TrackType.subtitle, language: 'fas'),
          ],
        ),
      );
      await session.defaultsDone;

      expect(controller.openedEngineOptions.single['sub-font-size'], '52.5');
      expect(controller.openedEngineOptions.single['sub-scale'], '1');
      final selected = controller.currentState.selected;
      expect(selected.audio, const TrackChoice.specific('a2'));
      expect(selected.subtitle, const TrackChoice.specific('s2'));
      await session.dispose();
    },
  );

  for (final ids in [
    ('a1', 's1', 'a1', 's1'),
    ('a1', null, 'a1', 's2'),
    (null, 's1', 'a2', 's1'),
    ('missing', 'missing', 'a2', 's2'),
    (null, null, 'a2', 's2'),
  ]) {
    test('resume restores saved choices before defaults: $ids', () async {
      final progress = FakeProgressRepository();
      await progress.upsert(
        PlaybackProgress(
          mediaId: _media.id,
          position: const Duration(seconds: 200),
          duration: const Duration(seconds: 1000),
          updatedAt: DateTime.utc(2026, 10, 2),
          completed: false,
          audioTrackId: ids.$1,
          subtitleTrackId: ids.$2,
        ),
      );
      final settings = AppSettings(MemorySettingsStore());
      await settings.setPreferredAudioLanguage('fa');
      await settings.setPreferredSubtitleLanguage('fa');
      final controller = _RecordingController([]);
      final session = PlaybackSession(
        media: _media,
        streamSource: _RecordingSource(),
        source: _spec(),
        controllerFactory: () => controller,
        settings: settings,
        progress: progress,
      );
      addTearDown(session.dispose);

      await session.start();
      controller.setTracks(
        const TrackList(
          audio: [
            Track(id: 'a1', type: TrackType.audio, language: 'eng'),
            Track(id: 'a2', type: TrackType.audio, language: 'per'),
          ],
          subtitle: [
            Track(id: 's1', type: TrackType.subtitle, language: 'eng'),
            Track(id: 's2', type: TrackType.subtitle, language: 'fas'),
          ],
        ),
      );
      await session.defaultsDone;

      expect(controller.lastStartAt, const Duration(seconds: 200));
      expect(
        controller.currentState.selected.audio,
        TrackChoice.specific(ids.$3),
      );
      expect(
        controller.currentState.selected.subtitle,
        TrackChoice.specific(ids.$4),
      );
    });
  }

  test('Match Content disabled warns once while playback continues and new errors stay visible', () async {
    final controller = FakePlaybackController();
    final display = _RejectingDisplay();
    final logger = MemoryLogger();
    final session = PlaybackSession(
      media: _media,
      streamSource: _RecordingSource(),
      source: _spec(),
      logger: logger,
      controllerFactory: () => controller,
      policy: PlatformPolicy(
        capabilities: FakePlatformCapabilities(
          report: CapabilityReport(
            hardwareDecode: true,
            decoders: const ['h264'],
            hdrOutput: false,
            hdrFormats: const [],
            displayModeSwitching: true,
            audioPassthrough: false,
            passthroughFormats: const [],
            diagnostics: const {},
          ),
        ),
        displayModes: display,
        audio: FakeAudioOutputService(),
        events: const Stream.empty(),
        mediaCommands: const Stream.empty(),
        acquireKeepAwake: () async => () async {},
        clearMediaSession: () async {},
        diagnostics: DiagnosticsCollector(os: 'test', appVersion: 'test'),
        displayModeMatchingEnabled: true,
      ),
    );
    addTearDown(session.dispose);
    await session.start();
    await controller.play();
    for (final reason in [
      'Match Content is off',
      'Match Content is off',
      'mode apply failure',
    ]) {
      display.reason = reason;
      controller.emitMediaInfo(
        const MediaInfo(frameRate: 23.976, width: 1920, height: 1080),
      );
      await pumpEventQueue();
    }
    final warnings = logger.records.where(
      (r) => r.message.contains('display matching failed'),
    );
    expect(warnings, hasLength(2));
    expect(warnings.last.error.toString(), contains('mode apply failure'));
    expect(display.lastLease, isNull);
    expect(controller.currentState.isPlaying, isTrue);
  });

  test(
    'audio plan is applied on open and on track change; display matched from '
    'the first frame rate and restored on dispose',
    () async {
      final controller = FakePlaybackController();
      final display = FakeDisplayModeService(
        modes: const [
          DisplayMode(
            width: 1920,
            height: 1080,
            refreshHz: 24,
            isCurrent: false,
          ),
        ],
      );
      final audio = FakeAudioOutputService();
      final session = PlaybackSession(
        media: _media,
        streamSource: _RecordingSource(),
        source: _spec(),
        controllerFactory: () => controller,
        policy: PlatformPolicy(
          capabilities: FakePlatformCapabilities(
            report: CapabilityReport(
              hardwareDecode: true,
              decoders: const ['h264'],
              hdrOutput: false,
              hdrFormats: const [],
              displayModeSwitching: true,
              audioPassthrough: false,
              passthroughFormats: const [],
              diagnostics: const {},
            ),
          ),
          displayModes: display,
          audio: audio,
          events: const Stream.empty(),
          mediaCommands: const Stream.empty(),
          acquireKeepAwake: () async => () async {},
          clearMediaSession: () async {},
          diagnostics: DiagnosticsCollector(os: 'test', appVersion: 'test'),
          displayModeMatchingEnabled: true,
        ),
      );
      await session.start();
      await Future<void>.delayed(Duration.zero);
      expect(display.lastLease, isNull);

      controller.emitMediaInfo(const MediaInfo(width: 1920));
      controller.emitMediaInfo(
        const MediaInfo(frameRate: 23.976, width: 1920, height: 1080),
      );
      await Future<void>.delayed(Duration.zero);
      expect(display.lastLease, isNotNull);
      expect(display.lastLease!.released, isFalse);

      controller.setTracks(
        const TrackList(
          audio: [
            Track(id: 'a1', type: TrackType.audio, codec: 'ac3'),
            Track(id: 'a2', type: TrackType.audio, codec: 'dts'),
          ],
        ),
      );
      await controller.selectTrack(
        const TrackSelection(
          video: TrackChoice.auto(),
          audio: TrackChoice.specific('a1'),
          subtitle: TrackChoice.off(),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await controller.selectTrack(
        const TrackSelection(
          video: TrackChoice.auto(),
          audio: TrackChoice.specific('a2'),
          subtitle: TrackChoice.off(),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.recordedAudioOutput.map((p) => p.audioSpdif), [
        'ac3',
        'dts',
      ]);

      final lease = display.lastLease!;
      await session.dispose();
      expect(lease.released, isTrue);
    },
  );

  test('default preferences select available audio and keep absent forced subtitles Off', () async {
    final controller = FakePlaybackController();
    final session = PlaybackSession(
      media: _media,
      streamSource: _RecordingSource(),
      source: _spec(),
      controllerFactory: () => controller,
      settings: AppSettings(MemorySettingsStore()),
    );

    await session.start();
    controller.setTracks(
      const TrackList(
        audio: [Track(id: 'a1', type: TrackType.audio, language: 'eng')],
      ),
    );
    await Future<void>.delayed(Duration.zero);

    await session.defaultsDone;
    expect(
      controller.currentState.selected.audio,
      const TrackChoice.specific('a1'),
    );
    expect(controller.currentState.selected.subtitle, const TrackChoice.off());
    await session.dispose();
  });

  group('background preload', () {
    const next = MediaItem(id: 'next', title: 'Next', kind: MediaKind.episode);

    Future<
      (
        PlaybackSession,
        _RecordingSource,
        FakePlaybackController,
        int Function(),
      )
    >
    build({required bool preload}) async {
      final settings = AppSettings(MemorySettingsStore());
      await settings.values.write(
        settingById('performance.backgroundPreload'),
        preload,
      );
      await settings.values.write(settingById('playback.autoPlayNext'), true);
      final source = _RecordingSource();
      final controller = FakePlaybackController();
      var resolved = 0;
      final session = PlaybackSession(
        media: _media,
        streamSource: source,
        source: _spec(),
        controllerFactory: () => controller,
        settings: settings,
        nextSource: (_, _) async {
          resolved++;
          return (
            media: next,
            source: SourceSpec(
              kind: SourceKind.httpUrl,
              uri: Uri.parse('https://example.invalid/next.mp4'),
            ),
          );
        },
      );
      await session.start();
      controller.setDuration(const Duration(minutes: 100));
      return (session, source, controller, () => resolved);
    }

    test('opens the next source at 90 % and reuses it', () async {
      final (session, source, controller, resolved) = await build(
        preload: true,
      );
      controller.advanceTo(const Duration(minutes: 80));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(source.handles, hasLength(1));
      controller.advanceTo(const Duration(minutes: 91));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(source.handles, hasLength(2));
      controller.emitEvent(const PlaybackEnded());
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(session.media.id, 'next');
      expect(source.handles, hasLength(2));
      expect(resolved(), 1);
      await session.dispose();
    });

    test('Off keeps today\'s behaviour', () async {
      final (session, source, controller, _) = await build(preload: false);
      controller.advanceTo(const Duration(minutes: 95));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(source.handles, hasLength(1));
      await session.dispose();
    });
  });

  test(
    'custom mpv options: rejected lines are listed, playback opens',
    () async {
      final settings = AppSettings(MemorySettingsStore());
      await settings.values.write(
        settingById('advanced.customMpvOptions'),
        '# note\nsharpen=0.5\nno-such-option=1\nbroken line',
      );
      final controller = FakePlaybackController()
        ..rejectedUserOptions['no-such-option'] = 'property not found (-8)';
      final insight = PlaybackInsight();
      final session = PlaybackSession(
        media: _media,
        streamSource: _RecordingSource(),
        source: _spec(),
        controllerFactory: () => controller,
        settings: settings,
        insight: insight,
      );

      await session.start();

      expect(controller.recordedUserOptions.single, {
        'sharpen': '0.5',
        'no-such-option': '1',
      });
      expect(insight.customOptionsNote.value, contains('no-such-option'));
      expect(
        insight.customOptionsNote.value,
        contains('property not found (-8)'),
      );
      expect(insight.customOptionsNote.value, contains('broken line'));
      controller.emitDiagnostics({'video-codec': 'h264'});
      await Future<void>.delayed(Duration.zero);
      expect(insight.rows.value['Video codec'], 'h264');
      await session.dispose();
      expect(insight.rows.value, {'Playback': 'Not playing'});
    },
  );

  group('S50: concurrent StreamSource.open + engine warm-up with 404 fail-fast', () {
    test('overlaps transport open with engine warm-up once HTTP preflight succeeds', () async {
      final transportStarted = Completer<void>();
      final warmUpStarted = Completer<void>();
      final releaseBoth = Completer<void>();
      var overlapConfirmed = false;
      final source = _DelayedSource(
        onOpen: () async {
          transportStarted.complete();
          await warmUpStarted.future.timeout(const Duration(seconds: 2));
          overlapConfirmed = true;
          await releaseBoth.future;
          return _RecordingHandle(1024, null);
        },
      );
      final controller = FakePlaybackController();
      final session = PlaybackSession(
        media: _media,
        streamSource: source,
        source: _spec(),
        httpPreflight: (_, _) async => HttpStatus.ok,
        controllerFactory: () => controller,
        warmUpController: (_) async {
          warmUpStarted.complete();
          await transportStarted.future.timeout(const Duration(seconds: 2));
          releaseBoth.complete();
        },
      );
      addTearDown(session.dispose);

      await session.start();
      expect(overlapConfirmed, isTrue);
      expect(controller.openedUris, hasLength(1));
    });

    test('ramps demuxer-readahead-secs from 2s to preset target after first frame on direct HTTP', () async {
      final settings = AppSettings(MemorySettingsStore());
      final controller = FakePlaybackController();
      final session = PlaybackSession(
        media: _media,
        streamSource: _RecordingSource(
          handle: (_, _) => _RecordingHandle(1024, null),
        ),
        source: _spec(),
        settings: settings,
        controllerFactory: () => controller,
      );
      addTearDown(session.dispose);

      await session.start();
      expect(controller.openedEngineOptions.last['demuxer-readahead-secs'], '2');
      expect(
        controller.recordedEngineOptions.any(
          (opts) => opts['demuxer-readahead-secs'] == '120',
        ),
        isFalse,
      );

      await controller.play();
      await Future<void>.delayed(Duration.zero);
      expect(
        controller.recordedEngineOptions.any(
          (opts) => opts['demuxer-readahead-secs'] == '120',
        ),
        isTrue,
      );
    });

    test('HTTP 404 preflight fails fast with zero engines and zero transport opens', () async {
      var opens = 0;
      var engines = 0;
      final source = _DelayedSource(
        onOpen: () async {
          opens++;
          return _RecordingHandle(1024, null);
        },
      );
      final session = PlaybackSession(
        media: _media,
        streamSource: source,
        source: _spec(),
        httpPreflight: (_, _) async => HttpStatus.notFound,
        controllerFactory: () {
          engines++;
          return FakePlaybackController();
        },
      );
      addTearDown(session.dispose);

      await expectLater(
        session.start(),
        throwsA(
          isA<TransportFailure>().having(
            (e) => e.code,
            'code',
            'transport.http.unreachable',
          ),
        ),
      );
      expect(opens, 0);
      expect(engines, 0);
    });

    test('paired teardown disposes warmed controller when overlapped transport open throws', () async {
      final order = <String>[];
      final source = _DelayedSource(
        onOpen: () async {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          throw const TransportFailure.httpUnreachable(cause: 'boom');
        },
      );
      final session = PlaybackSession(
        media: _media,
        streamSource: source,
        source: SourceSpec(
          kind: SourceKind.torrentMagnet,
          uri: Uri.parse('magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567'),
        ),
        controllerFactory: () => _RecordingController(order),
        warmUpController: (_) async => order.add('warmup'),
      );
      addTearDown(session.dispose);

      await expectLater(session.start(), throwsA(isA<TransportFailure>()));
      expect(order, containsAll(['warmup', 'controller.dispose']));
    });
  });

  group('S23: 4K60 HEVC Android hardware decode stall recovery and warning', () {
    test('performs one bounded mediacodec-copy recovery reopen then warns on sustained 0:00 stall', () async {
      var now = DateTime(2026, 12, 18, 12, 0, 0);
      final controller = FakePlaybackController();
      final insight = PlaybackInsight();
      final logger = MemoryLogger();
      final session = PlaybackSession(
        media: _media,
        streamSource: _RecordingSource(),
        source: _spec(),
        controllerFactory: () => controller,
        insight: insight,
        logger: logger,
        enableHwDecodeStallRecovery: true,
        clock: () => now,
      );
      addTearDown(session.dispose);

      await session.start();
      await controller.play();
      controller.setDuration(const Duration(minutes: 10));
      controller.setBufferedAhead(const Duration(seconds: 12));
      controller.emitDiagnostics({
        'hwdec-current': 'mediacodec',
        'video-codec': 'hevc',
        'video-params/w': '3840',
        'video-params/h': '2160',
      });
      await Future<void>.delayed(Duration.zero);

      // Observe at t=0s and t=3s: not stalled yet.
      session.checkHwDecodeStallNow();
      now = now.add(const Duration(seconds: 3));
      session.checkHwDecodeStallNow();
      expect(controller.openedUris, hasLength(1));
      expect(session.decodeFallbackReason.value, isNull);

      // At t=4s: single bounded recovery reopen switches to mediacodec-copy with explicit fallbackReason.
      now = now.add(const Duration(seconds: 1));
      session.checkHwDecodeStallNow();
      await Future<void>.delayed(Duration.zero);
      expect(controller.openedUris, hasLength(2));
      expect(controller.openedEngineOptions.last['hwdec'], 'mediacodec-copy');
      expect(session.decodeFallbackReason.value, isNotNull);
      expect(session.decodeFallbackReason.value, contains('mediacodec-copy'));
      expect(insight.decodeFallbackReason.value, contains('mediacodec-copy'));
      expect(session.decodeStallWarning.value, isFalse);

      // At t=10s (6s after recovery, still at 0:00): emits sustained stall warning and pauses.
      now = now.add(const Duration(seconds: 6));
      session.checkHwDecodeStallNow();
      await Future<void>.delayed(Duration.zero);
      expect(controller.openedUris, hasLength(2), reason: 'at most one recovery reopen');
      expect(session.decodeStallWarning.value, isTrue);
      expect(controller.currentState.isPlaying, isFalse);
    });
  });

  group('local BIF sidecar preview (phase-12)', () {
    test('reads sidecar bytes for localFile and returns null when absent or remote', () async {
      final dir = await Directory.systemTemp.createTemp('genotv-bif-test-');
      addTearDown(() => dir.delete(recursive: true));
      final video = File('${dir.path}/sample.mkv')..writeAsBytesSync(const [1]);
      final bif = File('${dir.path}/sample.bif')
        ..writeAsBytesSync(const [0x89, 0x42, 0x49, 0x46]);

      final localBytes = await PlaybackSession.readLocalBifSidecar(
        SourceSpec(kind: SourceKind.localFile, uri: video.uri),
      );
      expect(localBytes, equals(const [0x89, 0x42, 0x49, 0x46]));

      await bif.delete();
      final missingBytes = await PlaybackSession.readLocalBifSidecar(
        SourceSpec(kind: SourceKind.localFile, uri: video.uri),
      );
      expect(missingBytes, isNull);

      final remoteBytes = await PlaybackSession.readLocalBifSidecar(
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('https://example.invalid/sample.mkv'),
        ),
      );
      expect(remoteBytes, isNull);

      final remoteSession = PlaybackSession(
        media: const MediaItem(
          id: 'm-remote',
          title: 'Remote',
          kind: MediaKind.movie,
        ),
        streamSource: _DelayedSource(
          onOpen: () async => _RecordingHandle(null, null),
        ),
        source: SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('https://example.invalid/sample.mkv'),
        ),
        controllerFactory: FakePlaybackController.new,
      );
      expect(remoteSession.thumbnailPreview, isNull);
      await remoteSession.dispose();

      final localSession = PlaybackSession(
        media: const MediaItem(
          id: 'm-local',
          title: 'Local',
          kind: MediaKind.movie,
        ),
        streamSource: _DelayedSource(
          onOpen: () async => _RecordingHandle(null, null),
        ),
        source: SourceSpec(kind: SourceKind.localFile, uri: video.uri),
        controllerFactory: FakePlaybackController.new,
      );
      expect(localSession.thumbnailPreview, isNotNull);
      await localSession.dispose();
    });
  });
}

final class _DelayedSource implements StreamSource {
  _DelayedSource({required this.onOpen});
  final Future<StreamHandle> Function() onOpen;

  @override
  Future<StreamHandle> open(
    SourceSpec spec, {
    TransportOptions options = const TransportOptions(),
  }) => onOpen();

  @override
  Future<int> clearCache() async => 0;

  @override
  Future<({int have, int? total})> cachedBytes(String sourceKey) async =>
      (have: 0, total: null);

  @override
  Future<int?> deleteCached(String sourceKey) async => 0;

  @override
  Future<bool> keepDownloading(SourceSpec spec) async => false;

  @override
  Future<void> stopKeeping(String sourceKey) async {}

  @override
  Map<String, KeepStatus> get keeping => const <String, KeepStatus>{};
}

class _RecordingSource implements StreamSource {
  _RecordingSource({this.order, this.handle});

  final _RecordingHandle Function(int? bytes, List<String>? order)? handle;

  final List<String>? order;
  final handles = <_RecordingHandle>[];
  final options = <TransportOptions>[];

  @override
  Future<StreamHandle> open(
    SourceSpec spec, {
    TransportOptions options = const TransportOptions(),
  }) async {
    this.options.add(options);
    final handle = this.handle?.call(spec.expectedBytes, order) ?? _RecordingHandle(spec.expectedBytes, order);
    handles.add(handle);
    return handle;
  }

  @override
  Future<int> clearCache() async => 0;

  @override
  Future<({int have, int? total})> cachedBytes(String sourceKey) async =>
      (have: 0, total: null);

  @override
  Future<int?> deleteCached(String sourceKey) async => 0;

  @override
  Future<bool> keepDownloading(SourceSpec spec) async => false;

  @override
  Future<void> stopKeeping(String sourceKey) async {}

  @override
  Map<String, KeepStatus> get keeping => const <String, KeepStatus>{};
}

final class _BlockingProgressRepository implements ProgressRepository {
  _BlockingProgressRepository(this.order);

  final List<String> order;
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<PlaybackProgress?> get(String mediaId) async => null;

  @override
  Future<Map<String, PlaybackProgress>> getMany(
    Iterable<String> mediaIds,
  ) async => const <String, PlaybackProgress>{};

  @override
  Future<void> upsert(PlaybackProgress progress) async {
    order.add('progress.upsert');
    started.complete();
    await release.future;
  }

  @override
  Future<List<PlaybackProgress>> continueWatching({int limit = 20}) async =>
      const <PlaybackProgress>[];

  @override
  Future<List<PlaybackProgress>> history({int limit = 20}) async =>
      const <PlaybackProgress>[];

  @override
  Future<void> clear(String mediaId) async {}

  @override
  Stream<PlaybackProgress> watch(String mediaId) =>
      const Stream<PlaybackProgress>.empty();
}

class _RecordingHandle extends FakeStreamHandle {
  _RecordingHandle(int? totalBytes, this.order)
    : super(totalBytes: totalBytes) {
    _status.add(_current);
  }

  final List<String>? order;
  final StreamController<SourceStatus> _status =
      StreamController<SourceStatus>.broadcast(sync: true);
  SourceStatus _current = SourceStatus(
    state: SourceState.resolving,
    available: RangeSet.empty(),
    totalBytes: null,
    bytesPerSecond: 0,
    peersOrConnections: 0,
  );

  @override
  Stream<SourceStatus> get status => _status.stream;

  void setState(SourceState state, {TransportFailure? failure}) {
    _current = SourceStatus(
      state: state,
      available: _current.available,
      totalBytes: totalBytes,
      bytesPerSecond: 0,
      peersOrConnections: 0,
      failure: failure,
    );
    _status.add(_current);
  }

  @override
  void failWith(TransportFailure failure) {
    _current = SourceStatus(
      state: SourceState.failed,
      available: _current.available,
      totalBytes: totalBytes,
      bytesPerSecond: 0,
      peersOrConnections: 0,
      failure: failure,
    );
    _status.add(_current);
  }

  @override
  Future<void> dispose() async {
    order?.add('handle.dispose');
    await _status.close();
    await super.dispose();
  }
}

class _RecordingController extends FakePlaybackController {
  _RecordingController(this.order);

  final List<String> order;
  Duration? lastStartAt;

  @override
  Future<void> open(
    Uri uri, {
    Map<String, String> headers = const {},
    Duration? startAt,
    Map<String, String> engineOptions = const {},
  }) async {
    lastStartAt = startAt;
    await super.open(
      uri,
      headers: headers,
      startAt: startAt,
      engineOptions: engineOptions,
    );
  }

  @override
  Future<void> dispose() async {
    order.add('controller.dispose');
    await super.dispose();
  }
}

class _StartAtController extends _RecordingController {
  _StartAtController() : super(<String>[]);

  @override
  Future<void> open(
    Uri uri, {
    Map<String, String> headers = const {},
    Duration? startAt,
    Map<String, String> engineOptions = const {},
  }) async {
    setDuration(const Duration(hours: 2));
    if (startAt != null) emitEvent(SeekRequested(startAt));
    await super.open(
      uri,
      headers: headers,
      startAt: startAt,
      engineOptions: engineOptions,
    );
  }
}

class _SubController extends FakePlaybackController {
  final List<(Uri, String?, String?)> subtitles = [];
  final Completer<void> added = Completer<void>();

  @override
  Future<void> addExternalSubtitle(Uri uri, {String? title, String? language}) async {
    subtitles.add((uri, title, language));
    if (!added.isCompleted) added.complete();
  }
}

class _HlsHandle extends _RecordingHandle {
  _HlsHandle(this._uri) : super(null, null);
  final Uri _uri;

  @override
  Uri get playbackUri => _uri;
}

class _AbrHandle extends _RecordingHandle implements HlsThroughputSource {
  _AbrHandle(this._uri) : super(null, null);
  final Uri _uri;

  @override
  Uri get playbackUri => _uri;

  final StreamController<HlsSample> sampleSink = StreamController<HlsSample>.broadcast(sync: true);

  @override
  Stream<HlsSample> get samples => sampleSink.stream;

  @override
  HlsLoad? get loading => null;

  @override
  Future<void> dispose() async {
    await sampleSink.close();
    await super.dispose();
  }
}
