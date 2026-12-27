import 'package:contracts/contracts.dart';
import 'package:contracts/fakes.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart' show PlaybackLedger;
import 'package:video_player/playback_session.dart';

PlaybackSession sessionWith(
  AppLogger logger,
  FakePlaybackController controller,
) => PlaybackSession(
  media: const MediaItem(
    id: 'hidden',
    title: 'secret-title',
    kind: MediaKind.movie,
  ),
  source: SourceSpec(
    kind: SourceKind.httpUrl,
    uri: Uri.parse('https://secret-host/video?token=hidden'),
  ),
  streamSource: FakeStreamSource(),
  controllerFactory: () => controller,
  logger: logger,
  playbackLedger: PlaybackLedger(),
);

class _Unavailable extends MemoryLogger {
  @override
  void info(String message, {Object? data}) {
    if (message.startsWith('playback-resource')) throw StateError('disk full');
    super.info(message, data: data);
  }
}

class _Engine extends FakePlaybackController implements EngineProperties {
  @override
  Future<Map<String, String>> readProperties(List<String> names) async => {
    'cache-on-disk': 'yes',
    'demuxer-max-bytes': '134217728',
    'video-codec': 'hevc',
    'file-pos': 'secret-url',
    'cache': 'secret-token',
  };
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  test('effective cache readback allows only known settings and numbers on each open', () async {
    final log = MemoryLogger();
    for (var i = 0; i < 2; i++) {
      final session = sessionWith(log, _Engine());
      await session.start();
      await Future<void>.delayed(Duration.zero);
      await session.dispose();
    }
    final logs = log.records
        .where((r) => r.message.contains(' effective '))
        .map((r) => r.message);
    expect(logs, hasLength(2));
    expect(logs.map((s) => s.split(' ')[1]).toSet(), hasLength(2));
    for (final line in logs) {
      expect(line, contains('cache-on-disk=yes'));
      expect(line, contains('demuxer-max-bytes=134217728'));
      expect(line, isNot(contains('secret')));
    }
  });
  test('timeline samples, pins first failure, and releases without leaking raw data', () async {
    final log = MemoryLogger();
    final engine = FakePlaybackController();
    final session = sessionWith(log, engine);
    await session.start();
    await engine.play();
    engine.emitDiagnostics({
      'video-codec': 'secret-codec',
      'video-params/w': '1920',
      'video-params/h': '1080',
    });
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(const Duration(milliseconds: 5100));
    binding.handleMemoryPressure();
    for (var i = 0; i < 20; i++) {
      await engine.seek(Duration(seconds: i));
    }
    await Future<void>.delayed(Duration.zero);
    engine.failWith(PlaybackFailure.decodeFailed(cause: 'secret-error'));
    await Future<void>.delayed(Duration.zero);
    engine.failWith(PlaybackFailure.engineCrashed(cause: 'secret-second'));
    await Future<void>.delayed(Duration.zero);
    await session.dispose();
    final entries = log.records
        .where((r) => r.message.startsWith('playback-resource'))
        .toList();
    final text = entries.join('\n');
    expect(text, contains('route=range'));
    expect(text, contains('sample'));
    expect(text, contains('pressure'));
    expect(text, contains('shadow writer=engine'));
    expect(text, contains('reason=pressure'));
    expect(text, contains('1920'));
    expect(text, contains('handleReleased'));
    expect(entries.last.message, contains('firstCode=playback.decode.failed'));
    expect(text, isNot(contains('secret')));
    expect(text, isNot(contains('hidden')));
    final failure = entries.singleWhere(
      (r) => r.message.contains('firstFailure'),
    );
    expect(failure.message, contains('playback.decode.failed'));
    expect(failure.message.length, lessThan(6000));
    final count = entries.length;
    await Future<void>.delayed(Duration.zero);
    expect(
      log.records.where((r) => r.message.startsWith('playback-resource')),
      hasLength(count),
    );
  });

  test('diagnostic write errors do not stop playback or cleanup', () async {
    final engine = FakePlaybackController();
    final session = sessionWith(_Unavailable(), engine);
    await session.start();
    await session.dispose();
  });
}
