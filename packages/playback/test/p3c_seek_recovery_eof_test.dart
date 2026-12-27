import 'dart:async';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:playback/playback.dart';
import 'package:playback/src/controller/media_kit_playback_controller.dart';
import 'package:playback/src/controller/open_read_error_gate.dart';
import 'package:playback/src/controller/seek_coalescer.dart';
import 'package:playback/src/surface/surface_output.dart';

class _FakePlayerStream extends Fake implements mk.PlayerStream {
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

class _FakeNativePlayer extends Fake implements mk.NativePlayer {
  _FakeNativePlayer(this.owner);
  final _FakePlayer owner;
  final Map<String, String> properties = <String, String>{
    'time-pos': '0.0',
    'track-list': '[]',
    'chapter-list': '[]',
    'fps': '24',
    'file-format': 'mp4',
  };

  @override
  mk.PlayerState get state => owner.state;

  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async {
    return properties[property] ?? '';
  }

  @override
  Future<void> observeProperty(
    String property,
    Future<void> Function(String) callback, {
    bool waitForInitialization = true,
  }) async {}

  @override
  Future<void> unobserveProperty(
    String property, {
    bool waitForInitialization = true,
  }) async {}
}

class _FakePlayer extends Fake implements mk.Player {
  _FakePlayer() {
    native = _FakeNativePlayer(this);
  }

  final _FakePlayerStream _streams = _FakePlayerStream();
  late final _FakeNativePlayer native;
  mk.PlayerState currentState = const mk.PlayerState();
  Completer<void>? seekGate;
  int seeks = 0;

  @override
  mk.PlayerStream get stream => _streams;

  @override
  mk.PlatformPlayer get platform => native;

  @override
  mk.PlayerState get state => currentState;

  @override
  Future<void> open(mk.Playable playable, {bool play = true}) async {
    currentState = currentState.copyWith(
      playlist: mk.Playlist([
        playable is mk.Media ? playable : mk.Media('https://example.invalid/v.mp4'),
      ]),
      duration: const Duration(minutes: 10),
      playing: play,
    );
    _streams.durationController.add(const Duration(minutes: 10));
    _streams.playingController.add(play);
  }

  @override
  Future<void> play() async {
    currentState = currentState.copyWith(playing: true, completed: false);
    _streams.playingController.add(true);
  }

  @override
  Future<void> pause() async {
    currentState = currentState.copyWith(playing: false);
    _streams.playingController.add(false);
  }

  @override
  Future<void> stop() async {
    currentState = currentState.copyWith(playing: false);
  }

  @override
  Future<void> seek(Duration duration) async {
    seeks++;
    final gate = seekGate;
    if (gate != null) await gate.future;
    currentState = currentState.copyWith(position: duration);
  }

  @override
  Future<void> dispose() async {
    await _streams.close();
  }
}

void main() {
  test('OpenReadErrorGate never holds permanent HTTP 401/403 authorization failures even with tcp prefix', () {
    final gate = OpenReadErrorGate()..begin();

    expect(gate.hold('tcp: HTTP error 401 Unauthorized'), isFalse);
    expect(gate.hold('tcp: HTTP error 403 Forbidden'), isFalse);
    expect(gate.hold('HTTP error 401 Unauthorized'), isFalse);
    expect(gate.hold('HTTP error 403 Forbidden'), isFalse);
    expect(gate.hold('tcp: ffurl_read returned 0xdfb9b0bb'), isTrue);
  });

  test('SeekCoalescer.reset invalidates superseded seeks and increments generation', () async {
    final issued = <Duration>[];
    final firstGate = Completer<void>();
    final coalescer = SeekCoalescer(
      issue: (target) async {
        issued.add(target);
        if (issued.length == 1) await firstGate.future;
      },
    );

    final gen0 = coalescer.generation;
    final first = coalescer.request(const Duration(seconds: 10));
    final second = coalescer.request(const Duration(seconds: 20));
    expect(coalescer.generation, greaterThan(gen0));

    // Session/source replacement resets coalescer before first finishes: second is dropped.
    coalescer.reset();
    firstGate.complete();
    await Future.wait([first, second]);
    expect(issued, [const Duration(seconds: 10)]);
  });

  test('TransientReadRecovery enforces single bounded recovery, resets only after sustained progress, rejects auth', () {
    var now = Duration.zero;
    final recovery = TransientReadRecovery(
      sustainedProgress: const Duration(seconds: 10),
      sustainedElapsed: const Duration(seconds: 10),
      elapsed: () => now,
    );

    // Auth failures must never consume or retry.
    expect(
      recovery.tryConsume(
        atPosition: const Duration(seconds: 5),
        message: 'HTTP error 401 Unauthorized',
      ),
      isFalse,
    );
    expect(recovery.recoveryAvailable, isTrue);

    // One bounded recovery allowed.
    expect(
      recovery.tryConsume(
        atPosition: const Duration(seconds: 5),
        message: 'tcp: reset',
      ),
      isTrue,
    );
    expect(recovery.recoveryAvailable, isFalse);
    // Repeated failure before sustained progress is denied.
    expect(
      recovery.tryConsume(
        atPosition: const Duration(seconds: 7),
        message: 'tcp: reset again',
      ),
      isFalse,
    );

    // Short or buffering progress does NOT reset recovery budget.
    now += const Duration(seconds: 5);
    expect(
      recovery.observeDecodedProgress(
        position: const Duration(seconds: 10),
        playing: true,
        buffering: false,
      ),
      isFalse,
    );
    now += const Duration(seconds: 6);
    expect(
      recovery.observeDecodedProgress(
        position: const Duration(seconds: 16),
        playing: true,
        buffering: true,
      ),
      isFalse,
    );

    // Non-buffering resume re-anchors streak, then >= 10s sustained progress resets budget!
    expect(
      recovery.observeDecodedProgress(
        position: const Duration(seconds: 17),
        playing: true,
        buffering: false,
      ),
      isFalse,
    );
    now += const Duration(seconds: 11);
    expect(
      recovery.observeDecodedProgress(
        position: const Duration(seconds: 28),
        playing: true,
        buffering: false,
      ),
      isTrue,
    );
    expect(recovery.recoveryAvailable, isTrue);
  });

  test('MediaKitPlaybackController tracks generation, distinguishes starvation/stop/true EOF, and enforces bounded recovery', () async {
    final player = _FakePlayer();
    final events = <PlaybackEvent>[];
    final failures = <PlaybackFailure>[];
    var now = Duration.zero;
    var recoveryCalls = 0;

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
      recoverTransientRead: () async {
        recoveryCalls++;
      },
      readErrorWatch: PlaybackReadErrorWatch(grace: const Duration(milliseconds: 30)),
      transientRecovery: TransientReadRecovery(
        sustainedProgress: const Duration(seconds: 10),
        elapsed: () => now,
      ),
    );
    addTearDown(controller.dispose);
    final subEv = controller.events.listen(events.add);
    final subSt = controller.state.listen((s) {
      if (s.failure case final f?) failures.add(f);
    });
    addTearDown(subEv.cancel);
    addTearDown(subSt.cancel);

    await controller.open(Uri.parse('https://example.invalid/video.mp4'));
    await controller.play();
    expect(controller.sessionGeneration, 1);

    // 1) Superseded seek discards stale SeekCompleted completion.
    player.seekGate = Completer<void>();
    final staleSeek = controller.seek(const Duration(seconds: 30));
    await Future<void>.delayed(Duration.zero);
    await controller.stop();
    player.seekGate!.complete();
    await staleSeek;
    expect(events.whereType<SeekCompleted>(), isEmpty);

    // 2) Completion after explicit user stop => userStop, zero PlaybackEnded.
    player._streams.completedController.add(true);
    await Future<void>.delayed(Duration.zero);
    expect(controller.termination, PlaybackTermination.userStop);
    expect(events.whereType<PlaybackEnded>(), isEmpty);

    // 3) Reopen & temporary starvation (buffering far before duration) => zero PlaybackEnded.
    await controller.open(Uri.parse('https://example.invalid/video2.mp4'));
    await controller.play();
    player.currentState = player.currentState.copyWith(
      position: const Duration(seconds: 40),
      duration: const Duration(minutes: 10),
      playing: true,
    );
    player._streams.positionController.add(const Duration(seconds: 40));
    player._streams.bufferingController.add(true);
    await Future<void>.delayed(Duration.zero);
    player._streams.completedController.add(true);
    await Future<void>.delayed(Duration.zero);
    expect(controller.termination, PlaybackTermination.bufferingStarvation);
    expect(events.whereType<PlaybackEnded>(), isEmpty);

    // 4) True EOF emits PlaybackEnded.
    player._streams.bufferingController.add(false);
    player.currentState = player.currentState.copyWith(
      position: const Duration(minutes: 10),
    );
    player._streams.positionController.add(const Duration(minutes: 10));
    await Future<void>.delayed(Duration.zero);
    player._streams.completedController.add(true);
    await Future<void>.delayed(Duration.zero);
    expect(controller.termination, PlaybackTermination.trueEof);
    expect(events.whereType<PlaybackEnded>(), hasLength(1));

    // 5) Reopen for transient recovery + budget reset + repeated failure + 403 non-retry.
    await controller.open(Uri.parse('https://example.invalid/video3.mp4'));
    await controller.play();
    player.currentState = player.currentState.copyWith(
      position: const Duration(seconds: 10),
      playing: true,
    );
    player._streams.positionController.add(const Duration(seconds: 10));
    await Future<void>.delayed(Duration.zero);

    // First transient tcp failure => 1 bounded recovery, no failure emitted.
    player._streams.errorController.add('tcp: ffurl_read failed');
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(recoveryCalls, 1);
    expect(failures, isEmpty);

    // Initial post-recovery decoded frame re-anchors the clean playback streak,
    // then >= 10s of sustained progress resets the recovery budget cleanly!
    player.currentState = player.currentState.copyWith(
      position: const Duration(seconds: 11),
      playing: true,
    );
    player._streams.positionController.add(const Duration(seconds: 11));
    await Future<void>.delayed(Duration.zero);

    now += const Duration(seconds: 15);
    player.currentState = player.currentState.copyWith(
      position: const Duration(seconds: 26),
      playing: true,
    );
    player._streams.positionController.add(const Duration(seconds: 26));
    await Future<void>.delayed(Duration.zero);

    // Next transient tcp failure consumes refreshed single recovery.
    player._streams.errorController.add('tcp: connection reset');
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(failures, isEmpty);
    expect(recoveryCalls, 2);

    // Repeated transient failure WITHOUT sustained decoded progress surfaces visibly!
    player._streams.errorController.add('tcp: read failed again');
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(recoveryCalls, 2);
    expect(failures, hasLength(1));

    // Permanent 403 fails IMMEDIATELY with zero holds or recoveries.
    await controller.open(Uri.parse('https://example.invalid/forbidden.mp4'));
    final beforeAuth = recoveryCalls;
    player._streams.errorController.add('HTTP error 403 Forbidden');
    await Future<void>.delayed(Duration.zero);
    expect(recoveryCalls, beforeAuth);
    expect(controller.currentState.failure?.code, 'playback.source.unreachable');
  });
}
