import 'dart:async';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:playback/playback.dart';

import 'package:playback/src/controller/seek_coalescer.dart';
import 'package:playback/src/controller/state_mapper.dart';
import 'package:playback/src/controller/buffering_model.dart' as buffering;
import 'package:playback/src/controller/media_kit_playback_controller.dart';
import 'package:playback/src/surface/surface_output.dart';

void main() {
  test('surface reports pending mode before it binds a player', () async {
    final surface = createVideoSurface();
    final mode = await surface.mode.first;
    expect(mode.kind, SurfaceModeKind.texture);
    expect(mode.reason, 'video output not initialized');
  });

  test('seek coalescer always issues the newest target', () async {
    final issued = <Duration>[];
    final gates = <Completer<void>>[];
    final coalescer = SeekCoalescer(
      issue: (target) async {
        issued.add(target);
        final gate = Completer<void>();
        gates.add(gate);
        await gate.future;
      },
    );

    final first = coalescer.request(const Duration(seconds: 1));
    final second = coalescer.request(const Duration(seconds: 2));
    final third = coalescer.request(const Duration(seconds: 50));
    expect(issued, [const Duration(seconds: 1)]);
    gates.single.complete();
    await Future<void>.delayed(Duration.zero);
    expect(issued, [const Duration(seconds: 1), const Duration(seconds: 50)]);
    gates[1].complete();
    await Future.wait([first, second, third]);
  });

  test('seek coalescer collapses a 50-target scrub burst', () async {
    final issued = <Duration>[];
    final gate = Completer<void>();
    final coalescer = SeekCoalescer(
      issue: (target) async {
        issued.add(target);
        await gate.future;
      },
      epsilon: Duration.zero,
    );
    final futures = [
      for (var i = 0; i < 50; i++)
        coalescer.request(Duration(milliseconds: i * 100)),
    ];
    expect(issued, [Duration.zero]);
    gate.complete();
    await Future.wait(futures);
    expect(issued.last, const Duration(milliseconds: 4900));
    expect(issued.length, lessThan(50));
  });

  test('buffered duration is clamped to remaining duration', () {
    final state = PlaybackState.initial().copyWith(
      position: const Duration(seconds: 9),
      duration: const Duration(seconds: 10),
    );
    expect(
      applyBuffered(state, const Duration(seconds: 20)).bufferedAhead,
      const Duration(seconds: 1),
    );
    expect(
      applyBuffered(state, const Duration(seconds: -1)).bufferedAhead,
      Duration.zero,
    );
  });

  test('buffer is an absolute cache position, then clamped to the end', () {
    final state = PlaybackState.initial().copyWith(
      position: const Duration(seconds: 10),
      duration: const Duration(seconds: 30),
    );
    expect(
      applyBuffered(state, const Duration(seconds: 18)).bufferedAhead,
      const Duration(seconds: 8),
    );
    expect(
      applyBuffered(state, const Duration(seconds: 4)).bufferedAhead,
      Duration.zero,
    );
  });

  test('buffering debounce enters quickly and exits slowly', () async {
    final values = <bool>[];
    final debounce = buffering.BufferingDebouncer(
      onChanged: values.add,
      enterDelay: const Duration(milliseconds: 1),
      exitDelay: const Duration(milliseconds: 5),
    );
    debounce.update(engineBuffering: true, isPlaying: true);
    await Future<void>.delayed(const Duration(milliseconds: 2));
    expect(values, [true]);
    debounce.update(engineBuffering: false, isPlaying: true);
    await Future<void>.delayed(const Duration(milliseconds: 2));
    expect(values, [true]);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(values, [true, false]);
    debounce.dispose();
  });

  test('public volume is mapped to media_kit percentage scale', () {
    expect(mapVolumeToEngine(0), 0);
    expect(mapVolumeToEngine(0.5), 50);
    expect(mapVolumeToEngine(1), 100);
    expect(mapVolumeToEngine(2), 100);
    expect(mapVolumeToEngine(-1), 0);
  });

  test('media resources decode local file paths but preserve network URIs', () {
    final local = Uri.parse('file:///tmp/video%20clip.mp4');
    expect(mediaKitResourceFor(local), '/tmp/video clip.mp4');

    const network = 'https://example.test/video%20clip.mp4?token=a%2Fb';
    expect(mediaKitResourceFor(Uri.parse(network)), network);
  });

  test('seek targets clamp to media bounds', () {
    const duration = Duration(seconds: 10);
    expect(
      clampSeekTarget(const Duration(seconds: -1), duration: duration),
      Duration.zero,
    );
    expect(
      clampSeekTarget(const Duration(seconds: 11), duration: duration),
      duration,
    );
    expect(
      clampSeekTarget(const Duration(seconds: 10), duration: duration),
      duration,
    );
  });

  test('state mapping keeps pause distinct from buffering and handles EOF', () {
    final paused = PlaybackState.initial();
    expect(applyBuffering(paused, true).isBuffering, isFalse);
    final playing = paused.copyWith(isPlaying: true);
    expect(applyBuffering(playing, true).isBuffering, isTrue);
    final ended = applyCompleted(playing, true);
    expect(ended.isCompleted, isTrue);
    expect(ended.isPlaying, isFalse);
    expect(applyCompleted(ended, false).isCompleted, isFalse);
  });

  test('every declared playback failure leaf is constructible', () {
    final failures = <PlaybackFailure>[
      PlaybackFailure.openFailed(cause: StateError('open')),
      PlaybackFailure.decodeFailed(cause: StateError('decode')),
      PlaybackFailure.engineCrashed(cause: StateError('engine')),
      PlaybackFailure.sourceUnreachable(cause: StateError('source')),
      PlaybackFailure.unsupportedCodec(codec: 'test'),
    ];
    expect(
      failures.map((failure) => failure.code),
      containsAll(<String>[
        'playback.open.failed',
        'playback.decode.failed',
        'playback.engine.crashed',
        'playback.source.unreachable',
        'playback.unsupported.codec',
      ]),
    );
  });

  group('S49: EngineOptionBatcher delta tracking and <= 2 barriers', () {
    test('orders vo before hwdec and batches independent options concurrently', () {
      final batcher = EngineOptionBatcher();
      final batches = batcher.planBatches({
        'hwdec': 'videotoolbox',
        'vo': 'gpu-next',
        'framedrop': 'decoder+vo',
        'vd-lavc-skiploopfilter': 'nonref',
        'tls-verify': 'yes',
        'demuxer-max-bytes': '134217728',
      });
      expect(batches.length, lessThanOrEqualTo(2));
      expect(batches.first.keys, contains('vo'));
      expect(batches.last.keys, contains('hwdec'));
      expect(
        batches.last.keys,
        containsAll(['framedrop', 'vd-lavc-skiploopfilter', 'tls-verify', 'demuxer-max-bytes']),
      );
    });

    test('preserves vf/hwdec relative ordering in both directions', () {
      final enableBatcher = EngineOptionBatcher();
      final enableBatches = enableBatcher.planBatches({
        'hwdec': 'mediacodec-copy',
        'vf': 'format=nv12',
        'dither': 'fruit',
      });
      expect(enableBatches.length, 2);
      expect(enableBatches.first.keys, contains('hwdec'));
      expect(enableBatches.last.keys, containsAll(['vf', 'dither']));

      final resetBatcher = EngineOptionBatcher();
      final resetBatches = resetBatcher.planBatches({
        'vf': '',
        'hwdec': 'mediacodec',
        'dither': 'fruit',
      });
      expect(resetBatches.length, 2);
      expect(resetBatches.first.keys, contains('vf'));
      expect(resetBatches.last.keys, containsAll(['hwdec', 'dither']));
    });

    test('reused engine skips unchanged stable properties after clearTransient()', () {
      final batcher = EngineOptionBatcher();
      final initial = {
        'vo': 'gpu-next',
        'hwdec': 'videotoolbox',
        'framedrop': 'decoder+vo',
        'tls-verify': 'yes',
        'start': 'none',
        'network-timeout': '30',
      };
      for (final entry in initial.entries) {
        batcher.record(entry.key, entry.value);
      }
      batcher.clearTransient();
      final secondBatches = batcher.planBatches(initial);
      expect(secondBatches, hasLength(1));
      expect(
        secondBatches.single.keys.toSet(),
        equals({'start', 'network-timeout'}),
      );
      expect(secondBatches.single.containsKey('vo'), isFalse);
      expect(secondBatches.single.containsKey('hwdec'), isFalse);
      expect(secondBatches.single.containsKey('framedrop'), isFalse);
      expect(secondBatches.single.containsKey('tls-verify'), isFalse);
    });
  });

  group('S53: SeekCoalescer debounced single-dispatch skip coalescing', () {
    test('5 rapid +10s taps within 300 ms update previewTarget to +50s and fire 1 seek', () async {
      final issued = <Duration>[];
      final coalescer = SeekCoalescer(
        issue: (target) async => issued.add(target),
        debounce: const Duration(milliseconds: 350),
        epsilon: Duration.zero,
      );
      final futures = <Future<void>>[];
      for (var i = 1; i <= 5; i++) {
        futures.add(coalescer.request(Duration(seconds: i * 10)));
        expect(coalescer.previewTarget, Duration(seconds: i * 10));
        expect(issued, isEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(issued, isEmpty);
      await Future.wait(futures);
      expect(issued, [const Duration(seconds: 50)]);
    });

    test('reset() cancels pending debounced seek without dispatching', () async {
      final issued = <Duration>[];
      final coalescer = SeekCoalescer(
        issue: (target) async => issued.add(target),
        debounce: const Duration(milliseconds: 120),
      );
      final f = coalescer.request(const Duration(seconds: 30));
      expect(coalescer.previewTarget, const Duration(seconds: 30));
      coalescer.reset();
      await f;
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(issued, isEmpty);
      expect(coalescer.previewTarget, isNull);
    });
  });

  group('S31: chaptersFromChapterListJson parsing and edge cases', () {
    test('parses sorted chapters and normalizes titles safely', () {
      const raw = '''
      [
        {"title": "Act II", "time": 1200.5},
        {"title": "   ", "time": 0},
        {"title": "Act I", "time": 300},
        {"time": 600.0},
        {"title": "Duplicate zero-duration", "time": 300.0},
        {"title": "Negative ignored", "time": -5},
        {"title": "Missing time"},
        "not-a-map"
      ]
      ''';
      final chapters = chaptersFromChapterListJson(raw);
      expect(chapters, hasLength(4));
      expect(chapters[0].start, Duration.zero);
      expect(chapters[0].title, isNull);
      expect(chapters[1].start, const Duration(seconds: 300));
      expect(chapters[1].title, 'Act I');
      expect(chapters[2].start, const Duration(seconds: 600));
      expect(chapters[2].title, isNull);
      expect(chapters[3].start, const Duration(milliseconds: 1200500));
      expect(chapters[3].title, 'Act II');
    });

    test('returns empty list on empty, non-list, or malformed JSON', () {
      expect(chaptersFromChapterListJson(''), isEmpty);
      expect(chaptersFromChapterListJson('{}'), isEmpty);
      expect(chaptersFromChapterListJson('{bad json'), isEmpty);
    });
  });

  group('G12-web: MediaKitPlaybackController seek vs CacheGate regression', () {
    test(
      'resets engineBuffer on seek, never pauses mid-hr-seek, and uses demuxer-cache-duration to advance past 20s',
      () async {
        final player = _SeekGateFakePlayer();
        final controller = MediaKitPlaybackController(
          logger: MemoryLogger(),
          player: player,
          output: SurfaceOutput(
            attach: () async => throw UnsupportedError('unused'),
            texture: () async {},
            logger: MemoryLogger(),
            onError: (_, _) {},
          ),
          setPropertyOverride: (name, value, {bool skipRejected = false}) async {
            player.native.properties[name] = value;
          },
        );
        addTearDown(controller.dispose);

        await controller.open(Uri.parse('http://127.0.0.1:12345/s/tok/clip.mkv'));
        await controller.play();

        // Simulate playback at 240s with pre-seek buffer at 235.792s -> gate holds.
        player.currentState = player.currentState.copyWith(
          position: const Duration(seconds: 240),
          duration: const Duration(seconds: 300),
          playing: true,
        );
        player.fakeStreams.positionController.add(const Duration(seconds: 240));
        player.fakeStreams.bufferController.add(
          const Duration(milliseconds: 235792),
        );
        await Future<void>.delayed(Duration.zero);
        expect(controller.currentState.isBuffering, isTrue);
        final pausesBeforeSeek = player.pauseCalls;

        // Seek back to 20s (as in G12-web). Stale pre-seek buffer (235.792s) must
        // NOT produce a fake 215.792s ahead, and CacheGate must NOT assert pause
        // while mpv seeking == yes (mid-hr-seek).
        player.seekGate = Completer<void>();
        final seekFuture = controller.seek(const Duration(seconds: 20));
        await Future<void>.delayed(Duration.zero);
        // Pre-seek position arriving during seek is discarded (bug_history guard).
        player.fakeStreams.positionController.add(const Duration(seconds: 241));
        player.seekGate!.complete();
        await seekFuture;

        // Notify mpv entered hr-seek immediately after seek command.
        await player.native.emitObserved('seeking', 'yes');
        expect(controller.currentState.position, const Duration(seconds: 20));
        expect(controller.currentState.bufferedAhead, Duration.zero);

        // Even if buffer stays at 0 / 20s mid-hr-seek, CacheGate never pauses.
        player.fakeStreams.bufferController.add(const Duration(seconds: 20));
        await Future<void>.delayed(Duration.zero);
        expect(player.pauseCalls, pausesBeforeSeek);

        // mpv finishes hr-seek with demuxer-cache-duration=1.5s while stream.buffer
        // is still at 20s: gate must stay unpaused and bufferedAhead reflects 1.5s.
        await player.native.emitObserved('demuxer-cache-duration', '1.5');
        await player.native.emitObserved('seeking', 'no');
        await Future<void>.delayed(Duration.zero);
        expect(player.pauseCalls, pausesBeforeSeek);
        expect(controller.currentState.isBuffering, isFalse);
        expect(
          controller.currentState.bufferedAhead,
          const Duration(milliseconds: 1500),
        );

        // Playback advances cleanly past 20s.
        player.currentState = player.currentState.copyWith(
          position: const Duration(seconds: 22),
          playing: true,
        );
        player.fakeStreams.positionController.add(const Duration(seconds: 22));
        await Future<void>.delayed(const Duration(milliseconds: 260));
        expect(
          controller.currentState.position,
          greaterThan(const Duration(seconds: 20)),
        );
        expect(controller.currentState.isPlaying, isTrue);
        expect(controller.currentState.isBuffering, isFalse);
      },
    );
  });
}

class _SeekGateFakeStream extends Fake implements mk.PlayerStream {
  final positionController = StreamController<Duration>.broadcast();
  final durationController = StreamController<Duration>.broadcast();
  final playingController = StreamController<bool>.broadcast();
  final bufferingController = StreamController<bool>.broadcast();
  final bufferController = StreamController<Duration>.broadcast();
  final completedController = StreamController<bool>.broadcast();
  final tracksController = StreamController<mk.Tracks>.broadcast();
  final trackController = StreamController<mk.Track>.broadcast();
  final logController = StreamController<mk.PlayerLog>.broadcast();
  final errorController = StreamController<String>.broadcast();
  final videoParamsController = StreamController<mk.VideoParams>.broadcast();

  @override
  Stream<Duration> get position => positionController.stream;
  @override
  Stream<Duration> get duration => durationController.stream;
  @override
  Stream<bool> get playing => playingController.stream;
  @override
  Stream<bool> get buffering => bufferingController.stream;
  @override
  Stream<Duration> get buffer => bufferController.stream;
  @override
  Stream<bool> get completed => completedController.stream;
  @override
  Stream<mk.Tracks> get tracks => tracksController.stream;
  @override
  Stream<mk.Track> get track => trackController.stream;
  @override
  Stream<mk.PlayerLog> get log => logController.stream;
  @override
  Stream<String> get error => errorController.stream;
  @override
  Stream<mk.VideoParams> get videoParams => videoParamsController.stream;

  Future<void> close() async {
    await positionController.close();
    await durationController.close();
    await playingController.close();
    await bufferingController.close();
    await bufferController.close();
    await completedController.close();
    await tracksController.close();
    await trackController.close();
    await logController.close();
    await errorController.close();
    await videoParamsController.close();
  }
}

class _SeekGateFakeNative extends Fake implements mk.NativePlayer {
  _SeekGateFakeNative(this.owner);
  final _SeekGateFakePlayer owner;
  final Map<String, String> properties = <String, String>{
    'time-pos': '0.0',
    'track-list': '[]',
    'chapter-list': '[]',
    'fps': '24',
    'file-format': 'mkv',
    'cache-pause-wait': '1',
    'demuxer-max-bytes': '13421773',
    'seeking': 'no',
  };
  final Map<String, Future<void> Function(String)> observers = {};

  Future<void> emitObserved(String property, String value) async {
    properties[property] = value;
    await observers[property]?.call(value);
  }

  @override
  mk.PlayerState get state => owner.state;

  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async => properties[property] ?? '';

  @override
  Future<void> observeProperty(
    String property,
    Future<void> Function(String) callback, {
    bool waitForInitialization = true,
  }) async {
    observers[property] = callback;
    if (properties.containsKey(property)) {
      await callback(properties[property]!);
    }
  }

  @override
  Future<void> unobserveProperty(
    String property, {
    bool waitForInitialization = true,
  }) async {
    observers.remove(property);
  }
}

class _SeekGateFakePlayer extends Fake implements mk.Player {
  _SeekGateFakePlayer() {
    native = _SeekGateFakeNative(this);
  }

  final _SeekGateFakeStream fakeStreams = _SeekGateFakeStream();
  late final _SeekGateFakeNative native;
  mk.PlayerState currentState = const mk.PlayerState();
  Completer<void>? seekGate;
  int pauseCalls = 0;
  int playCalls = 0;

  @override
  mk.PlayerStream get stream => fakeStreams;

  @override
  mk.PlatformPlayer get platform => native;

  @override
  mk.PlayerState get state => currentState;

  @override
  Future<void> open(mk.Playable playable, {bool play = true}) async {
    currentState = currentState.copyWith(
      playlist: mk.Playlist([
        playable is mk.Media ? playable : mk.Media('http://127.0.0.1:12345/s/tok/clip.mkv'),
      ]),
      duration: const Duration(seconds: 300),
      playing: play,
    );
    fakeStreams.durationController.add(const Duration(seconds: 300));
    fakeStreams.playingController.add(play);
  }

  @override
  Future<void> play() async {
    playCalls++;
    currentState = currentState.copyWith(playing: true, completed: false);
    fakeStreams.playingController.add(true);
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
    currentState = currentState.copyWith(playing: false);
    fakeStreams.playingController.add(false);
  }

  @override
  Future<void> stop() async {
    currentState = currentState.copyWith(playing: false);
  }

  @override
  Future<void> seek(Duration duration) async {
    final gate = seekGate;
    if (gate != null) await gate.future;
    currentState = currentState.copyWith(position: duration);
  }

  @override
  Future<void> dispose() async {
    await fakeStreams.close();
  }
}
