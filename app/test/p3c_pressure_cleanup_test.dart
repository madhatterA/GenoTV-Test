import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:contracts/fakes.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:playback/playback.dart' show HdrPolicy;
import 'package:video_player/audio_device_keep_alive.dart';
import 'package:video_player/episode_head_start.dart';
import 'package:video_player/play_flow.dart';
import 'package:video_player/playback_session.dart';
import 'package:video_player/source_prefetch.dart';

class _TrackingController extends FakePlaybackController {
  _TrackingController([List<String>? order])
    : order = order ?? <String>[] {
    setDuration(const Duration(minutes: 10));
  }

  bool disposed = false;
  int disposeCalls = 0;
  final List<String> order;

  @override
  Future<void> dispose() async {
    disposed = true;
    disposeCalls++;
    order.add('controller.dispose');
    await super.dispose();
  }
}

class _ThrowingOpenController extends _TrackingController {
  _ThrowingOpenController(this.failure);
  final PlaybackFailure failure;

  @override
  Future<void> open(
    Uri uri, {
    Map<String, String> headers = const {},
    Duration? startAt,
    Map<String, String> engineOptions = const {},
  }) async {
    failWith(failure);
    throw failure;
  }
}

class _HungPreloadSource extends FakeStreamSource {
  _HungPreloadSource(this.hangUri, this.order);

  final Uri hangUri;
  final List<String> order;
  final List<_TrackingHandle> createdHandles = <_TrackingHandle>[];
  final Completer<StreamHandle> stuckOpen = Completer<StreamHandle>();

  @override
  Future<StreamHandle> open(
    SourceSpec spec, {
    TransportOptions options = const TransportOptions(),
  }) async {
    if (spec.uri == hangUri) {
      return stuckOpen.future;
    }
    final handle = _TrackingHandle(spec.uri, order);
    createdHandles.add(handle);
    return handle;
  }
}

class _TrackingHandle implements StreamHandle {
  _TrackingHandle(this.playbackUri, this.order);

  @override
  final Uri playbackUri;
  final List<String> order;
  bool disposed = false;

  @override
  int? get totalBytes => 1000;

  @override
  Stream<SourceStatus> get status => const Stream<SourceStatus>.empty();

  @override
  Future<void> seekHint(int byteOffset) async {}

  @override
  Future<void> dispose() async {
    disposed = true;
    order.add('handle.dispose');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('AudioDeviceKeepAlive releases idle retained engine on memory pressure', (tester) async {
    final settings = AppSettings(MemorySettingsStore());
    await settings.values.write(settingById('audio.deviceKeepAlive'), true);

    final created = <_TrackingController>[];
    final keepAlive = AudioDeviceKeepAlive(
      settings: settings.values,
      create: (_) {
        final c = _TrackingController();
        created.add(c);
        return c;
      },
      hdrPolicy: () => HdrPolicy.auto,
      logger: MemoryLogger(),
    );
    try {
      final controller = keepAlive.acquire();
      await keepAlive.release(controller);
      expect(created.single.disposed, isFalse);

      tester.binding.handleMemoryPressure();
      await tester.pump();
      expect(created.single.disposed, isTrue);
    } finally {
      unawaited(keepAlive.dispose());
      settings.values.dispose();
      await tester.pump();
    }
  });

  test('PlaybackSession terminal open failure does not overwrite saved resume progress with zero', () async {
    final progress = FakeProgressRepository();
    const media = MediaItem(
      id: 'movie-1',
      title: 'Test Movie',
      kind: MediaKind.movie,
    );
    await progress.upsert(
      PlaybackProgress(
        mediaId: media.id,
        position: const Duration(minutes: 15),
        duration: const Duration(minutes: 90),
        updatedAt: DateTime.utc(2026, 12, 14),
        completed: false,
      ),
    );

    final sessionFromState = PlaybackSession(
      media: media,
      streamSource: FakeStreamSource(),
      source: SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('https://example.invalid/movie.mp4'),
      ),
      controllerFactory: () => FakePlaybackController.thatFailsOnOpen(
        const PlaybackFailure.openFailed(cause: 'HTTP 403'),
      ),
      progress: progress,
    );

    await sessionFromState.start();
    expect(sessionFromState.controller?.currentState.failure, isNotNull);
    await sessionFromState.dispose();
    expect((await progress.get(media.id))?.position, const Duration(minutes: 15));

    final sessionFromThrow = PlaybackSession(
      media: media,
      streamSource: FakeStreamSource(),
      source: SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('https://example.invalid/movie.mp4'),
      ),
      controllerFactory: () => _ThrowingOpenController(
        const PlaybackFailure.openFailed(cause: 'HTTP 403'),
      ),
      progress: progress,
    );

    await expectLater(
      sessionFromThrow.start(),
      throwsA(isA<PlaybackFailure>()),
    );
    await sessionFromThrow.dispose();

    final stored = await progress.get(media.id);
    expect(stored?.position, const Duration(minutes: 15));
  });

  test('PlaybackSession.dispose does not hang on stalled preload and follows terminal teardown order', () async {
    final order = <String>[];
    final hangUri = Uri.parse('https://example.invalid/ep2.mp4');
    final source = _HungPreloadSource(hangUri, order);
    addTearDown(() {
      if (!source.stuckOpen.isCompleted) {
        source.stuckOpen.complete(_TrackingHandle(hangUri, order));
      }
    });
    final controller = _TrackingController(order);
    final progress = _OrderProgressRepository(order);
    const ep1 = MediaItem(id: 'ep1', title: 'Ep 1', kind: MediaKind.episode);
    const ep2 = MediaItem(id: 'ep2', title: 'Ep 2', kind: MediaKind.episode);
    final ep1Spec = SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('https://example.invalid/ep1.mp4'),
    );
    final ep2Spec = SourceSpec(kind: SourceKind.httpUrl, uri: hangUri);

    final settings = AppSettings(MemorySettingsStore());
    await settings.values.write(
      settingById('performance.backgroundPreload'),
      true,
    );

    final session = PlaybackSession(
      media: ep1,
      streamSource: source,
      source: ep1Spec,
      controllerFactory: () => controller,
      progress: progress,
      settings: settings,
      nextSource: (_, _) async => (media: ep2, source: ep2Spec),
    );

    await session.start();
    controller.setDuration(const Duration(minutes: 20));
    await controller.seek(const Duration(minutes: 19));
    // Give _maybePreload a turn to start stuck open() on ep2.
    await Future<void>.delayed(Duration.zero);

    // dispose() must complete promptly even while ep2 preload is hung!
    await session.dispose().timeout(const Duration(seconds: 2));

    expect(order, isNotEmpty);
    final saveIdx = order.indexOf('progress.upsert');
    final controllerIdx = order.indexOf('controller.dispose');
    final handleIdx = order.indexOf('handle.dispose');
    expect(saveIdx, greaterThanOrEqualTo(0));
    expect(controllerIdx, greaterThan(saveIdx));
    expect(handleIdx, greaterThan(controllerIdx));
  });

  test('PrefetchSlot, EpisodeHeadStart, and PlaybackSession cancel preloads on memory warning', () async {
    var providerCancels = 0;
    var underPressure = false;
    final slot = PrefetchSlot(
      () => [
        PlayProviderEntry(
          id: 'p1',
          name: 'P1',
          provider: _StubSourceProvider(),
          cancel: () => providerCancels++,
        ),
      ],
      shouldSuppress: () => underPressure,
    );

    const movie = MediaItem(id: 'm1', title: 'M1', kind: MediaKind.movie);
    slot.open(movie);
    expect(slot.current, isNotNull);

    // Warning cancels active prefetch and suppresses new openings.
    underPressure = true;
    slot.onMemoryPressure(MemoryPressureLevel.warning);
    expect(providerCancels, 1);
    expect(slot.current, isNull);
    slot.open(movie);
    expect(slot.current, isNull);

    // EpisodeHeadStart cancels pending dwell timer / active episode.
    var opened = 0;
    var closed = 0;
    final headStart = EpisodeHeadStart(
      open: (_) => opened++,
      close: (_) => closed++,
      dwell: const Duration(milliseconds: 50),
    );
    headStart.settle(const MediaItem(id: 'e1', title: 'E1', kind: MediaKind.episode));
    headStart.onMemoryPressure(MemoryPressureLevel.warning);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(opened, 0);
    expect(closed, 0);

    // PlaybackSession cancels next-episode preload on memory warning.
    final order = <String>[];
    final ep1Spec = SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse('https://example.invalid/ep1-warn.mp4'),
    );
    final ep2Uri = Uri.parse('https://example.invalid/ep2-warn.mp4');
    final source = _HungPreloadSource(ep2Uri, order);
    final controller = _TrackingController(order);
    final session = PlaybackSession(
      media: const MediaItem(id: 'ep1', title: 'Ep 1', kind: MediaKind.episode),
      streamSource: source,
      source: ep1Spec,
      controllerFactory: () => controller,
      settings: AppSettings(MemorySettingsStore()),
      nextSource: (_, _) async => (
        media: const MediaItem(id: 'ep2', title: 'Ep 2', kind: MediaKind.episode),
        source: SourceSpec(kind: SourceKind.httpUrl, uri: ep2Uri),
      ),
    );
    await session.settings!.values.write(
      settingById('performance.backgroundPreload'),
      true,
    );
    await session.start();
    controller.setDuration(const Duration(minutes: 20));
    await controller.seek(const Duration(minutes: 19));
    await Future<void>.delayed(Duration.zero);

    session.onMemoryPressure(MemoryPressureLevel.warning);
    source.stuckOpen.complete(_TrackingHandle(ep2Uri, order));
    await Future<void>.delayed(Duration.zero);
    // Late completion of cancelled preload must be disposed immediately.
    expect(order, contains('handle.dispose'));
    await session.dispose();
  });

  test('PlaybackSession checkpoints confirmed position immediately on terminal error and user stop', () async {
    final progress = FakeProgressRepository();
    final controller = _TrackingController();
    const media = MediaItem(
      id: 'movie-confirm',
      title: 'Confirmed',
      kind: MediaKind.movie,
    );
    final session = PlaybackSession(
      media: media,
      streamSource: FakeStreamSource(),
      source: SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('https://example.invalid/confirmed.mp4'),
      ),
      controllerFactory: () => controller,
      progress: progress,
    );
    addTearDown(session.dispose);

    await session.start();
    controller.setDuration(const Duration(minutes: 60));
    await controller.seek(const Duration(minutes: 22));
    await Future<void>.delayed(Duration.zero);

    // Terminal failure checkpoints the last confirmed position immediately!
    controller.failWith(const PlaybackFailure.decodeFailed(cause: 'corrupt frame'));
    await Future<void>.delayed(Duration.zero);

    final afterError = await progress.get(media.id);
    expect(afterError?.position, const Duration(minutes: 22));

    // User stop also preserves checkpoint cleanly without marking complete.
    await session.stop();
    final afterStop = await progress.get(media.id);
    expect(afterStop?.position, const Duration(minutes: 22));
    expect(afterStop?.completed, isFalse);
  });
}

class _StubSourceProvider extends Fake implements SourceProvider {
  @override
  String get id => 'p1';

  @override
  String get displayName => 'P1';

  @override
  Future<List<SourceSpec>> resolve(MediaItem item) =>
      Completer<List<SourceSpec>>().future;
}

class _OrderProgressRepository extends Fake implements ProgressRepository {
  _OrderProgressRepository(this.order);
  final List<String> order;

  @override
  Future<PlaybackProgress?> get(String mediaId) async => null;

  @override
  Future<void> upsert(PlaybackProgress progress) async {
    order.add('progress.upsert');
  }
}
