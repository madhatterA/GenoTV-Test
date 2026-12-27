// Inject native events to test error/frame ordering without a runtime test seam.
// ignore_for_file: invalid_use_of_protected_member

import 'dart:async';
import 'dart:io';

import 'package:core/core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:playback/playback.dart';
import 'package:playback/src/controller/media_kit_playback_controller.dart';
import 'package:playback/src/surface/surface_output.dart';

late Directory _dir;
late File _clip;

Future<File> _generate(String name, List<String> args) async {
  final file = File('${_dir.path}/$name');
  final result = await Process.run('ffmpeg', [
    '-v',
    'error',
    '-f',
    'lavfi',
    '-i',
    'color=size=64x64:rate=24',
    '-t',
    '2',
    ...args,
    '-y',
    file.path,
  ]);
  expect(result.exitCode, 0, reason: result.stderr.toString());
  return file;
}

/// A controller on a real libmpv, headless: only renderer setup is doubled.
(MediaKitPlaybackController, mk.NativePlayer) _headless({mk.Player? player}) {
  player ??= mk.Player(
    configuration: const mk.PlayerConfiguration(vo: 'null'),
  );
  final controller = MediaKitPlaybackController(
    logger: MemoryLogger(),
    player: player,
    output: SurfaceOutput(
      attach: () async => throw UnsupportedError('headless property test'),
      texture: () async {},
      logger: MemoryLogger(),
      onError: (error, stack) => fail('Unexpected surface error: $error'),
    ),
  );
  return (controller, player.platform as mk.NativePlayer);
}

/// Inject at the actual post-load sub-delay readback. A queued log message
/// may arrive after open() has already read and published the new time-pos.
class _LatePositionPlayer extends mk.NativePlayer {
  _LatePositionPlayer() : super(configuration: const mk.PlayerConfiguration(vo: 'null'));

  bool armed = false;
  bool pushed = false;

  @override
  Future<String> getProperty(String property, {bool waitForInitialization = true}) async {
    final value = await super.getProperty(property, waitForInitialization: waitForInitialization);
    if (armed && !pushed && property == 'sub-delay') {
      pushed = true;
      state = state.copyWith(position: const Duration(seconds: 3), duration: const Duration(seconds: 8));
      durationController.add(const Duration(seconds: 8));
      positionController.add(const Duration(seconds: 3));
      await Future<void>.delayed(Duration.zero);
    }
    return value;
  }
}

class _SeekWithoutPositionEvent extends mk.Player {
  _SeekWithoutPositionEvent()
    : super(configuration: const mk.PlayerConfiguration(vo: 'null'));

  @override
  Future<void> seek(Duration duration) async {
    final backend = platform as mk.NativePlayer;
    backend.state = backend.state.copyWith(position: duration);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    final path = Platform.environment['PLAYBACK_LIBMPV'];
    if (path == null || !File(path).existsSync()) {
      throw StateError(
        'PLAYBACK_LIBMPV must name the repo-built app mpv library',
      );
    }
    mk.MediaKit.ensureInitialized(libmpv: path);
    _dir = await Directory.systemTemp.createTemp('engine-options-');
    _clip = await _generate('clip.mp4', ['-c:v', 'mpeg4']);
  });

  test('seek discards a queued position from before the seek', () async {
    const initial = Duration(milliseconds: 750);
    const stale = Duration(milliseconds: 1750);
    const target = Duration(milliseconds: 250);
    final (controller, backend) = _headless(player: _SeekWithoutPositionEvent());
    addTearDown(controller.dispose);
    await controller.open(_clip.uri);
    await Future<void>.delayed(const Duration(milliseconds: 300));

    final initialPosition = controller.state.firstWhere(
      (state) => state.position == initial,
    );
    backend.positionController.add(initial);
    await initialPosition.timeout(const Duration(seconds: 1));
    backend.positionController.add(stale);
    await Future<void>.delayed(Duration.zero);
    expect(controller.currentState.position, initial);

    await controller.seek(target);
    expect(controller.currentState.position, target);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(controller.currentState.position, target);
  });

  test('open applies engine options before load and keeps them', () async {
    final (controller, backend) = _headless();
    try {
      await controller.open(
        _clip.uri,
        engineOptions: {
          'speed': '1.5',
          'audio-delay': '0.25',
          'panscan': '1.0',
          'video-sync': 'display-resample',
        },
      );
      expect(double.parse(await backend.getProperty('speed')), 1.5);
      expect(double.parse(await backend.getProperty('audio-delay')), 0.25);
      expect(double.parse(await backend.getProperty('panscan')), 1);
      expect(await backend.getProperty('video-sync'), 'display-resample');
      expect(controller.currentState.failure, isNull);
    } finally {
      await controller.dispose();
    }
  });

  test('without engine options open leaves the per-video defaults', () async {
    final (controller, backend) = _headless();
    try {
      await controller.open(_clip.uri);
      expect(double.parse(await backend.getProperty('speed')), 1);
      expect(double.parse(await backend.getProperty('audio-delay')), 0);
      expect(double.parse(await backend.getProperty('panscan')), 0);
    } finally {
      await controller.dispose();
    }
  });

  test('open lets a late software decode drop frames and skip the loop filter; options win', () async {
    final (controller, backend) = _headless();
    try {
      await controller.open(_clip.uri);
      expect(await backend.getProperty('framedrop'), 'decoder+vo');
      expect(await backend.getProperty('vd-lavc-skiploopfilter'), 'nonref');
      await controller.open(
        _clip.uri,
        engineOptions: {'framedrop': 'no', 'vd-lavc-skiploopfilter': 'default'},
      );
      expect(await backend.getProperty('framedrop'), 'no');
      expect(await backend.getProperty('vd-lavc-skiploopfilter'), 'default');
    } finally {
      await controller.dispose();
    }
  });

  test('setEngineOptions changes properties while open, no reopen', () async {
    final (controller, backend) = _headless();
    try {
      await controller.open(_clip.uri);
      await controller.setEngineOptions({'speed': '2.0', 'deband': 'yes'});
      expect(double.parse(await backend.getProperty('speed')), 2);
      expect(await backend.getProperty('deband'), 'yes');
      await controller.setEngineOptions({'speed': '1.0', 'deband': 'no'});
      expect(double.parse(await backend.getProperty('speed')), 1);
      expect(await backend.getProperty('deband'), 'no');
      expect(controller.currentState.failure, isNull);
    } finally {
      await controller.dispose();
    }
  });

  test('a value mpv rejects fails loudly and changes nothing', () async {
    final (controller, backend) = _headless();
    try {
      await controller.open(_clip.uri);
      await expectLater(
        controller.setEngineOptions({'speed': 'not-a-number'}),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('mpv rejected speed=not-a-number'),
          ),
        ),
      );
      expect(controller.currentState.failure, isA<PlaybackFailure>());
      expect(double.parse(await backend.getProperty('speed')), 1);
      await expectLater(
        controller.setEngineOptions({'no-such-property': '1'}),
        throwsA(isA<StateError>()),
      );
    } finally {
      await controller.dispose();
    }
  });

  test('an option mpv rejects at open fails the open', () async {
    final (controller, _) = _headless();
    try {
      await expectLater(
        controller.open(_clip.uri, engineOptions: {'speed': 'fast'}),
        throwsA(isA<StateError>()),
      );
      expect(controller.currentState.failure, isA<PlaybackFailure>());
    } finally {
      await controller.dispose();
    }
  });

  test('open retains a terminal decoder error delivered during preparation', () async {
    final player = mk.Player(
      configuration: const mk.PlayerConfiguration(vo: 'null'),
    );
    final backend = player.platform as mk.NativePlayer;
    final controller = MediaKitPlaybackController(
      logger: MemoryLogger(),
      player: player,
      output: SurfaceOutput(
        attach: () async => throw UnsupportedError('headless property test'),
        texture: () async {
          backend.errorController.add(
            "Failed to initialize a decoder for codec 'truehd'.",
          );
          await Future<void>.delayed(Duration.zero);
        },
        logger: MemoryLogger(),
        onError: (error, stack) => fail('Unexpected surface error: $error'),
      ),
    );
    try {
      await controller.open(_clip.uri);
      expect(controller.currentState.failure.toString(), contains('truehd'));
      // The retained controller must start the next open without that failure.
      await controller.open(_clip.uri);
      expect(controller.currentState.failure, isNull);
    } finally {
      await controller.dispose();
    }
  });

  test('open unloads the file a reused engine still holds before preparing the surface', () async {
    final player = mk.Player(
      configuration: const mk.PlayerConfiguration(vo: 'null'),
    );
    final backend = player.platform as mk.NativePlayer;
    var loadedWhilePreparing = '';
    final second = MediaKitPlaybackController(
      logger: MemoryLogger(),
      player: player,
      output: SurfaceOutput(
        attach: () async => throw UnsupportedError('headless property test'),
        texture: () async => loadedWhilePreparing = await backend.getProperty('playlist-count'),
        logger: MemoryLogger(),
        onError: (error, stack) => fail('Unexpected surface error: $error'),
      ),
    );
    try {
      await player.open(mk.Media(_clip.path), play: false);
      expect(await backend.getProperty('playlist-count'), '1');
      await second.open(_clip.uri);
      expect(loadedWhilePreparing, '0');
    } finally {
      await second.dispose();
    }
  });

  test('open with a start position plays from that position', () async {
    final long = await _generate('long.mp4', [
      '-f', 'lavfi', '-i', 'sine=frequency=440:duration=8',
      '-t', '8', '-c:v', 'mpeg4', '-c:a', 'aac',
    ]);
    final (controller, backend) = _headless();
    try {
      await controller.open(_clip.uri);
      await controller.open(long.uri, startAt: const Duration(seconds: 2));
      await controller.play();
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(double.parse(await backend.getProperty('time-pos')), greaterThanOrEqualTo(1.9));
    } finally {
      await controller.dispose();
    }
  });

  test('resetForReuse shows no position of the previous file before the next open finishes', () async {
    final (controller, backend) = _headless();
    final emitted = <PlaybackState>[];
    final sub = controller.state.listen(emitted.add);
    try {
      await controller.open(_clip.uri);
      backend.positionController.add(const Duration(seconds: 3));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(controller.currentState.duration, greaterThan(Duration.zero));
      emitted.clear();
      controller.resetForReuse();
      // The old file's late engine events arrive after the hand-over.
      backend.positionController.add(const Duration(seconds: 3));
      backend.durationController.add(const Duration(seconds: 8));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(controller.currentState.position, Duration.zero);
      expect(controller.currentState.duration, Duration.zero);
      expect(emitted.where((s) => s.position > Duration.zero || s.duration > Duration.zero), isEmpty);
    } finally {
      await sub.cancel();
      await controller.dispose();
    }
  });

  test('no state emitted during an open carries the previous file position', () async {
    final long = await _generate('long2.mp4', [
      '-f', 'lavfi', '-i', 'sine=frequency=440:duration=8',
      '-t', '8', '-c:v', 'mpeg4', '-c:a', 'aac',
    ]);
    final backend = _LatePositionPlayer();
    final player = mk.Player(platformPlayer: backend);
    SurfaceOutput output(Future<void> Function() texture) => SurfaceOutput(
      attach: () async => throw UnsupportedError('headless property test'),
      texture: texture,
      logger: MemoryLogger(),
      onError: (error, stack) => fail('Unexpected surface error: $error'),
    );
    final second = MediaKitPlaybackController(
      logger: MemoryLogger(),
      player: player,
      // Runs during the second open, before its file is loaded: the old file's late events.
      output: output(() async {
        backend.positionController.add(const Duration(seconds: 3));
        backend.durationController.add(const Duration(seconds: 8));
        await Future<void>.delayed(const Duration(milliseconds: 600));
      }),
    );
    final emitted = <PlaybackState>[];
    final sub = second.state.listen(emitted.add);
    try {
      // The engine already played another file for over 2 s (a reused engine).
      await player.open(mk.Media(long.path, start: const Duration(seconds: 2)));
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(double.parse(await backend.getProperty('time-pos')), greaterThanOrEqualTo(1.9));
      backend.armed = true;
      await second.open(_clip.uri);
      expect(backend.pushed, isTrue);
      expect(emitted, isNotEmpty);
      expect(
        emitted.where((s) => s.position >= const Duration(seconds: 2)),
        isEmpty,
      );
    } finally {
      await sub.cancel();
      await second.dispose();
    }
  });

  test('an empty track list from the engine does not wipe the open file tracks', () async {
    final (controller, backend) = _headless();
    try {
      await controller.open(_clip.uri);
      final before = controller.currentState.tracks;
      expect(before.video, isNotEmpty);
      backend.tracksController.add(const mk.Tracks(video: [], audio: [], subtitle: []));
      await Future<void>.delayed(Duration.zero);
      expect(controller.currentState.tracks.video.length, before.video.length);
    } finally {
      await controller.dispose();
    }
  });

  test('an external audio track is added and selected; a bad or unreachable one throws', () async {
    final (controller, backend) = _headless();
    try {
      final dub = await _generate('dub.mp4', [
        '-f', 'lavfi', '-i', 'sine=frequency=440:duration=30',
        '-t', '30', '-c:v', 'mpeg4', '-c:a', 'aac',
      ]);
      final video = await _generate('video30.mp4', ['-t', '30', '-c:v', 'mpeg4']);
      await backend.setProperty('ao', 'null');
      await backend.setProperty('vid', 'auto');
      await controller.open(video.uri);
      await controller.state.firstWhere((s) => s.duration > Duration.zero).timeout(const Duration(seconds: 10));
      final before = controller.currentState.tracks.audio.length;
      await controller.addExternalAudio(dub.uri, title: 'Dub', language: 'fa');
      final audio = controller.currentState.tracks.audio;
      expect(audio.length, before + 1);
      expect(audio.last.title, 'Dub');
      expect(audio.last.language, 'fa');
      expect(controller.currentState.selected.audio.id, audio.last.id);
      await expectLater(
        controller.addExternalAudio(Uri.parse('ftp://example.test/a.m4a')),
        throwsA(isA<ArgumentError>()),
      );
      await expectLater(
        controller.addExternalAudio(Uri.parse('http://127.0.0.1:1/missing.m4a')),
        throwsA(isA<StateError>()),
      );
    } finally {
      await controller.dispose();
    }
  });

  test('a subtitle still loading does not hold up play and pause (media_kit lock)', () async {
    final hang = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => hang.close());
    final held = <Socket>[];
    hang.listen(held.add); // accepts, never answers: mpv sits inside sub-add
    addTearDown(() {
      for (final s in held) {
        s.destroy();
      }
    });
    final (controller, _) = _headless();
    try {
      await controller.open(_clip.uri);
      final add = controller.addExternalSubtitle(Uri.parse('http://127.0.0.1:${hang.port}/slow.vtt'));
      unawaited(add.then<void>((_) {}, onError: (Object _) {}));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await controller.play().timeout(const Duration(seconds: 4));
      await controller.pause().timeout(const Duration(seconds: 4));
    } finally {
      await controller.dispose();
    }
  });

  test('an added subtitle reports the title and language it was added with', () async {
    final file = File('${(await Directory.systemTemp.createTemp('sub-lang')).path}/en.vtt')
      ..writeAsStringSync('WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nhello\n');
    final (controller, backend) = _headless();
    try {
      await Future<void>.delayed(const Duration(seconds: 1)); // the player's own setup sets vid=no
      await backend.setProperty('vid', 'auto');
      await backend.setProperty('ao', 'null');
      await controller.open((await _generate('long.mp4', ['-t', '30', '-c:v', 'mpeg4'])).uri);
      await controller.play();
      await controller.state.firstWhere((s) => s.position > Duration.zero).timeout(const Duration(seconds: 10));
      await controller.addExternalSubtitle(file.uri, title: 'English', language: 'en');
      final added = controller.currentState.tracks.subtitle.where((t) => t.title == 'English');
      expect(added.map((t) => t.language), ['en']);
    } finally {
      await controller.dispose();
    }
  });

  test('a subtitle that fails to load throws but leaves playback without a failure', () async {
    final (controller, _) = _headless();
    try {
      await controller.open(_clip.uri);
      await expectLater(
        controller.addExternalSubtitle(Uri.parse('http://127.0.0.1:1/missing.vtt')),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        controller.addExternalSubtitle(Uri.parse('ftp://example.test/a.srt')),
        throwsA(isA<ArgumentError>()),
      );
      expect(controller.currentState.failure, isNull);
    } finally {
      await controller.dispose();
    }
  });

  test('a subtitle that fails to load throws but leaves playback without a failure', () async {
    final (controller, _) = _headless();
    try {
      await controller.open(_clip.uri);
      await expectLater(
        controller.addExternalSubtitle(Uri.parse('http://127.0.0.1:1/missing.vtt')),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        controller.addExternalSubtitle(Uri.parse('ftp://example.test/a.srt')),
        throwsA(isA<ArgumentError>()),
      );
      expect(controller.currentState.failure, isNull);
    } finally {
      await controller.dispose();
    }
  });

  test('a surface re-attach before this controller has loaded its file does not re-seek', () async {
    final player = mk.Player(
      configuration: const mk.PlayerConfiguration(
        vo: 'null',
        logLevel: mk.MPVLogLevel.v,
      ),
    );
    final controller = MediaKitPlaybackController(
      logger: MemoryLogger(),
      player: player,
      output: SurfaceOutput(
        attach: () async => throw UnsupportedError('headless property test'),
        texture: () async {},
        logger: MemoryLogger(),
        onError: (error, stack) => fail('Unexpected surface error: $error'),
      ),
    );
    final seekLogs = <String>[];
    final sub = player.stream.log.listen((l) {
      if (l.text.contains('seek')) seekLogs.add(l.text);
    });
    try {
      // The engine still holds a previous file; this controller has not opened anything yet.
      await player.open(mk.Media(_clip.path), play: false);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      seekLogs.clear();
      await controller.applySurfaceProperties(const [], reseek: true);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(seekLogs, isEmpty);
    } finally {
      await sub.cancel();
      await controller.dispose();
    }
  });

  test('an Android overlay failure is logged once at error level', () async {
    final logger = MemoryLogger();
    final player = mk.Player(
      configuration: const mk.PlayerConfiguration(vo: 'null'),
    );
    final controller = MediaKitPlaybackController(
      logger: logger,
      player: player,
      output: SurfaceOutput(
        attach: () async => throw UnsupportedError('headless property test'),
        texture: () async {},
        logger: MemoryLogger(),
        onError: (error, stack) => fail('Unexpected surface error: $error'),
      ),
    );
    addTearDown(controller.dispose);
    final reported = <Object>[];
    final previous = FlutterError.onError;
    FlutterError.onError = (details) => reported.add(details.exception);
    addTearDown(() => FlutterError.onError = previous);
    (player.platform as mk.NativePlayer).logController.add(
      mk.PlayerLog(
        prefix: 'vo/mediacodec_embed',
        level: 'error',
        text: 'overlay: software OSD drawing failed',
      ),
    );
    await Future<void>.delayed(Duration.zero);
    final errors = logger.records.where((r) => r.level == LogLevel.error);
    expect(errors.map((r) => r.scope), ['app.playback.playback.engine.crashed']);
    expect(reported, hasLength(1));
  });

  test('an overlay "invalid window dimensions" with a negative size is a warning, not a failure', () async {
    final logger = MemoryLogger();
    final player = mk.Player(
      configuration: const mk.PlayerConfiguration(vo: 'null'),
    );
    final controller = MediaKitPlaybackController(
      logger: logger,
      player: player,
      output: SurfaceOutput(
        attach: () async => throw UnsupportedError('headless property test'),
        texture: () async {},
        logger: MemoryLogger(),
        onError: (error, stack) => fail('Unexpected surface error: $error'),
      ),
    );
    addTearDown(controller.dispose);
    final reported = <Object>[];
    final previous = FlutterError.onError;
    FlutterError.onError = (details) => reported.add(details.exception);
    addTearDown(() => FlutterError.onError = previous);
    for (var i = 0; i < 2; i++) {
      (player.platform as mk.NativePlayer).logController.add(
        mk.PlayerLog(
          prefix: 'vo/mediacodec_embed',
          level: 'error',
          text: 'overlay: invalid window dimensions -19x-19',
        ),
      );
    }
    await Future<void>.delayed(Duration.zero);
    expect(logger.records.where((r) => r.level == LogLevel.error), isEmpty);
    expect(controller.currentState.failure, isNull);
    expect(reported, isEmpty);
    expect(
      logger.records.where((r) => r.level == LogLevel.warn && r.message.contains('overlay window is gone')),
      hasLength(1),
    );
  });

  group('video decoder recovery', () {
    late MediaKitPlaybackController controller;
    late mk.NativePlayer backend;
    setUp(() {
      (controller, backend) = _headless();
    });
    tearDown(() => controller.dispose());

    void codecError(String prefix) {
      backend.logController.add(
        mk.PlayerLog(
          prefix: prefix,
          level: 'error',
          text: 'Could not open codec.',
        ),
      );
      backend.errorController.add('Could not open codec.');
    }

    test('mpv "Track N is already selected." is not a failure', () async {
      backend.errorController.add('Track 1 is already selected.');
      await Future<void>.delayed(Duration.zero);
      expect(controller.currentState.failure, isNull);
    });

    test('mpv missing audio device messages are not fatal failures', () async {
      backend.errorController.add('There are no playback devices available');
      backend.errorController.add("Failed to initialize audio driver 'wasapi'");
      backend.errorController.add(
        'Could not open/initialize audio device -> no sound.',
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.currentState.failure, isNull);
    });

    test(
      'a rejected video decoder waits for a decoded fallback frame',
      () async {
        final failures = <PlaybackFailure>[];
        final states = controller.state.listen((state) {
          if (state.failure case final failure?) failures.add(failure);
        });
        addTearDown(states.cancel);
        codecError('vd');
        await Future<void>.delayed(Duration.zero);
        expect(controller.currentState.failure, isNull);
        backend.videoParamsController.add(
          const mk.VideoParams(pixelformat: 'yuv420p', w: 64, h: 64),
        );
        await Future<void>.delayed(Duration.zero);
        backend.completedController.add(true);
        await Future<void>.delayed(Duration.zero);
        expect(failures, isEmpty);
      },
    );

    test(
      'decoded parameters before the error callback still confirm recovery',
      () async {
        backend.logController.add(
          mk.PlayerLog(
            prefix: 'vd',
            level: 'error',
            text: 'Could not open codec.',
          ),
        );
        await Future<void>.delayed(Duration.zero);
        backend.videoParamsController.add(
          const mk.VideoParams(pixelformat: 'yuv420p', w: 64, h: 64),
        );
        await Future<void>.delayed(Duration.zero);
        backend.errorController.add('Could not open codec.');
        await Future<void>.delayed(Duration.zero);
        backend.completedController.add(true);
        await Future<void>.delayed(Duration.zero);
        expect(controller.currentState.failure, isNull);
      },
    );

    test('completion before the error callback emits one failure', () async {
      final failures = <PlaybackFailure>[];
      final states = controller.state.listen((state) {
        if (state.failure case final failure?) failures.add(failure);
      });
      addTearDown(states.cancel);
      backend.logController.add(
        mk.PlayerLog(
          prefix: 'vd',
          level: 'error',
          text: 'Could not open codec.',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      backend.completedController.add(true);
      await Future<void>.delayed(Duration.zero);
      final count = failures.length;
      expect(count, greaterThan(0));
      backend.errorController.add('Could not open codec.');
      await Future<void>.delayed(Duration.zero);
      expect(failures.length, count);
      expect(controller.currentState.failure, isA<PlaybackFailure>());
    });

    test(
      'interleaved identical audio and video messages preserve audio failure',
      () async {
        codecError('vd');
        codecError('ad');
        backend.videoParamsController.add(
          const mk.VideoParams(pixelformat: 'yuv420p', w: 64, h: 64),
        );
        await Future<void>.delayed(Duration.zero);
        expect(controller.currentState.failure, isA<PlaybackFailure>());
      },
    );

    test('terminal failure survives later video parameters', () async {
      codecError('vd');
      backend.errorController.add(
        "Failed to initialize a decoder for codec 'h264'.",
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.currentState.failure, isA<PlaybackFailure>());
      backend.videoParamsController.add(
        const mk.VideoParams(pixelformat: 'yuv420p', w: 64, h: 64),
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.currentState.failure, isA<PlaybackFailure>());
    });

    test('completion without a decoded fallback frame fails', () async {
      codecError('vd');
      await Future<void>.delayed(Duration.zero);
      backend.videoParamsController.add(const mk.VideoParams());
      backend.completedController.add(true);
      await Future<void>.delayed(Duration.zero);
      expect(controller.currentState.failure, isA<PlaybackFailure>());
    });

    test(
      'same initialization message from an audio decoder still fails',
      () async {
        codecError('ad');
        await Future<void>.delayed(Duration.zero);
        expect(controller.currentState.failure, isA<PlaybackFailure>());
      },
    );

    test('ordinary source failures remain immediate', () async {
      backend.errorController.add(
        'Failed to open https://example.test/clip.mp4',
      );
      await Future<void>.delayed(Duration.zero);
      expect(controller.currentState.failure, isA<PlaybackFailure>());
    });
  });

  group('HDR policy', () {
    test('only auto and passthrough report an HDR transfer as HDR', () {
      for (final gamma in ['pq', 'hlg']) {
        expect(HdrPolicy.auto.reportsHdr(gamma), isTrue);
        expect(HdrPolicy.passthrough.reportsHdr(gamma), isTrue);
        expect(HdrPolicy.forceSdr.reportsHdr(gamma), isFalse);
      }
      for (final policy in HdrPolicy.values) {
        expect(policy.reportsHdr('bt.1886'), isFalse);
        expect(policy.reportsHdr(null), isFalse);
        // Off Android a BT.2020 picture with an SDR transfer stays SDR.
        expect(policy.reportsHdr('bt.1886', primaries: 'bt.2020'), isFalse);
      }
    });

    test('HDR latch holds HDR through absent params until the next open', () {
      final latch = HdrLatch();
      expect(latch.observe(false), isFalse);
      expect(latch.params, isNull);
      expect(latch.observe(HdrPolicy.auto.reportsHdr('pq'), gamma: 'pq', primaries: 'bt.2020'), isTrue);
      expect(latch.observe(HdrPolicy.auto.reportsHdr(null)), isTrue);
      expect(latch.params, (gamma: 'pq', primaries: 'bt.2020'));
      expect(latch.observe(HdrPolicy.auto.reportsHdr('bt.1886')), isTrue);
      latch.reset();
      expect(latch.params, isNull);
      expect(latch.observe(HdrPolicy.auto.reportsHdr('bt.1886')), isFalse);
      expect(latch.observe(HdrPolicy.forceSdr.reportsHdr('pq')), isFalse);
    });

    test('Android DV decoder frames (BT.2020, no transfer) count as HDR; SDR and forceSdr do not', () {
      bool android(HdrPolicy p, String? gamma, String? primaries) =>
          p.reportsHdr(gamma, primaries: primaries, decoderDropsTransfer: true);
      expect(android(HdrPolicy.auto, 'bt.1886', 'bt.2020'), isTrue);
      expect(android(HdrPolicy.passthrough, 'bt.1886', 'bt.2020'), isTrue);
      expect(android(HdrPolicy.forceSdr, 'bt.1886', 'bt.2020'), isFalse);
      expect(android(HdrPolicy.auto, 'bt.1886', 'bt.709'), isFalse);
      expect(android(HdrPolicy.auto, null, 'bt.2020'), isFalse);
    });

    test('Dolby Vision colormatrix reports HDR for auto and passthrough, not forceSdr', () {
      expect(
        HdrPolicy.auto.reportsHdr('bt.1886', colormatrix: 'dolbyvision'),
        isTrue,
      );
      expect(
        HdrPolicy.passthrough.reportsHdr('bt.1886', colormatrix: 'dolbyvision'),
        isTrue,
      );
      expect(
        HdrPolicy.auto.reportsHdr(null, colormatrix: 'dolbyvision'),
        isTrue,
      );
      expect(
        HdrPolicy.forceSdr.reportsHdr('bt.1886', colormatrix: 'dolbyvision'),
        isFalse,
      );
      expect(
        HdrPolicy.auto.reportsHdr('bt.1886', colormatrix: 'bt.709'),
        isFalse,
      );
    });

    // Headless mpv exposes no decoded video params, so the decoded source's
    // report is covered by the table above; this proves the controller feeds
    // its policy into the native surface it creates.
    test('the controller creates its native surface from the policy', () async {
      final reports = <bool>[];
      final reported = Completer<void>();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(const MethodChannel('video_surface'), (
        call,
      ) async {
        switch (call.method) {
          case 'create':
            return {'id': 1, 'headroom': 2.0};
          case 'source':
            reports.add((call.arguments as Map)['hdr'] as bool);
            if (!reported.isCompleted) reported.complete();
        }
        return null;
      });
      final controller = MediaKitPlaybackController(
        logger: MemoryLogger(),
        hdrPolicy: HdrPolicy.forceSdr,
        player: mk.Player(
          configuration: const mk.PlayerConfiguration(vo: 'null'),
        ),
      );
      try {
        await controller.open(_clip.uri);
        await reported.future;
        expect(reports, everyElement(isFalse));
      } finally {
        await controller.dispose();
        messenger.setMockMethodCallHandler(
          const MethodChannel('video_surface'),
          null,
        );
      }
    });
  });
}
