import 'package:contracts/contracts.dart';
import 'package:contracts/fakes.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart' show OriginFailureSource;
import 'package:video_player/origin_failure.dart';
import 'package:video_player/playback_session.dart';

final _origin = Uri.parse('https://cdn.example.net/hls/film/master.m3u8?token=secret');

/// The error screen's text: the message plus the cause.
String _text(AppFailure f) => '${f.message} ${f.cause}';

void main() {
  test('a relayed open failure shows the real link, without the query and never 127.0.0.1', () {
    final failure = PlaybackFailure.sourceUnreachable(
      cause: StateError('Failed to open http://127.0.0.1:43215/s/abc/The.End.of.Oak.Street.mkv.'),
    );
    final shown = originFailure(failure, origin: Uri.parse('https://dl.example.org/a/Oak.mkv?sig=1'));
    expect(shown.code, 'playback.source.unreachable');
    expect(shown.cause, 'Bad state: Failed to open dl.example.org/a/Oak.mkv');
    expect(_text(shown), isNot(contains('127.0.0.1')));
    expect(failure.cause.toString(), contains('127.0.0.1'), reason: 'the original failure is untouched');
  });

  test('the origin refusal the transport saw replaces the relay text', () {
    final failure = PlaybackFailure.openFailed(cause: StateError('Failed to open http://127.0.0.1:61380/hls/x/y/1080p.m3u8'));
    final shown = originFailure(failure, origin: _origin, originNote: 'glendale-plumbing.com answered HTTP 525');
    expect(shown.code, 'playback.source.unreachable');
    expect(shown.cause, 'glendale-plumbing.com answered HTTP 525');
  });

  test('a note does not turn a decode failure into an unreachable one', () {
    final failure = PlaybackFailure.decodeFailed(cause: 'bad stream');
    expect(originFailure(failure, origin: _origin, originNote: 'h answered HTTP 525'), same(failure));
  });

  test('a refused ranged probe names the server; other failures pass through', () {
    final probe = TransportFailure.httpUnreachable(cause: 'ranged probe returned 404');
    final shown = originFailure(probe, origin: _origin);
    expect(shown.code, 'transport.http.unreachable');
    expect(shown.cause, 'cdn.example.net answered HTTP 404 (ranged probe returned 404)');
    final noPeers = const TransportFailure.torrentNoPeers();
    expect(originFailure(noPeers, origin: _origin), same(noPeers));
  });

  test('the session shows the HLS origin refusal, not the relay it asked mpv to open', () async {
    final source = _Source();
    final controller = FakePlaybackController();
    final session = PlaybackSession(
      media: const MediaItem(id: 'm', title: 't', kind: MediaKind.movie),
      streamSource: source,
      source: SourceSpec(kind: SourceKind.hlsUrl, uri: _origin),
      controllerFactory: () => controller,
    );
    await session.start();
    controller.failWith(
      PlaybackFailure.sourceUnreachable(cause: StateError('Failed to open http://127.0.0.1:61380/hls/x/y/1080p.m3u8')),
    );
    await pumpEventQueue(times: 10);
    final failure = session.snapshot.failure!;
    expect(failure.cause, 'glendale-plumbing.com answered HTTP 525');
    source.handle.note = null;
    expect('${session.snapshot.failure!.cause}', 'Bad state: Failed to open cdn.example.net/hls/film/master.m3u8');
    await session.dispose();
  });
}

class _Handle extends FakeStreamHandle implements OriginFailureSource {
  _Handle() : super(totalBytes: null);
  String? note = 'glendale-plumbing.com answered HTTP 525';
  @override
  String? get lastOriginFailure => note;
}

class _Source implements StreamSource {
  final handle = _Handle();
  @override
  Future<StreamHandle> open(SourceSpec spec, {TransportOptions options = const TransportOptions()}) async => handle;
  @override
  Future<int> clearCache() async => 0;
  @override
  Future<({int have, int? total})> cachedBytes(String sourceKey) async => (have: 0, total: null);
  @override
  Future<int?> deleteCached(String sourceKey) async => 0;
  @override
  Future<bool> keepDownloading(SourceSpec spec) async => false;
  @override
  Future<void> stopKeeping(String sourceKey) async {}
  @override
  Map<String, KeepStatus> get keeping => const <String, KeepStatus>{};
}
