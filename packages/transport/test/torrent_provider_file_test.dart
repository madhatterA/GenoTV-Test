import 'dart:io';
import 'dart:typed_data';

import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transport/src/torrent/torrent_fetch.dart';
import 'package:transport/transport.dart';

const _hash = '0123456789abcdef0123456789abcdef01234567';
// Smallest thing the fetch accepts as a torrent: a dictionary with an info key.
final _torrent = Uint8List.fromList('d4:infod4:name1:aee'.codeUnits);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late HttpServer server;
  late int status;
  late List<int> body;
  setUp(() async {
    status = 200;
    body = _torrent;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) {
      r.response.statusCode = status;
      r.response.add(body);
      r.response.close();
    });
    addTearDown(() => server.close(force: true));
  });

  Future<_Session> open(String magnet) async {
    final session = _Session();
    final cache = Directory.systemTemp.createTempSync('provider-file-');
    addTearDown(() => cache.delete(recursive: true));
    final source = StreamSourceImpl(
      logger: MemoryLogger(),
      cacheDir: cache,
      torrentSessionFactory: (_) async => session,
    );
    addTearDown(source.dispose);
    await expectLater(
      source.open(
        SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse(magnet)),
      ),
      throwsA(isA<StateError>()),
    );
    return session;
  }

  String magnetWith(String xs) =>
      'magnet:?xt=urn:btih:$_hash&xs=${Uri.encodeComponent(xs)}';

  test(
    'provider .torrent link is fetched and opened instead of the magnet',
    () async {
      final s = await open(
        magnetWith('http://127.0.0.1:${server.port}/a.torrent'),
      );
      expect(s.torrentBytes, _torrent);
      expect(s.magnets, isEmpty);
    },
  );

  test(
    'a failing link falls back to the magnet with http trackers added',
    () async {
      status = 404;
      final s = await open(
        magnetWith('http://127.0.0.1:${server.port}/a.torrent'),
      );
      expect(s.torrentBytes, isNull);
      final trackers = Uri.parse(s.magnets.single).queryParametersAll['tr']!;
      expect(trackers, containsAll(httpTrackers));
    },
  );

  test('a body that is not a torrent falls back to the magnet', () async {
    body = 'not a torrent'.codeUnits;
    final s = await open(
      magnetWith('http://127.0.0.1:${server.port}/a.torrent'),
    );
    expect(s.torrentBytes, isNull);
    expect(s.magnets, hasLength(1));
  });

  test('a magnet without a link gets the trackers once, none repeated', () {
    final tr = Uri.encodeComponent(httpTrackers.first);
    final out = withHttpTrackers('magnet:?xt=urn:btih:$_hash&tr=$tr');
    final all = Uri.parse(out).queryParametersAll['tr']!;
    expect(all.length, httpTrackers.length);
    expect(all.toSet().length, all.length);
  });

  test('fake-IP range is 198.18.0.0/15 only', () {
    bool f(String a) => isFakeIpAddress(InternetAddress(a));
    expect(f('198.18.0.1'), isTrue);
    expect(f('198.19.255.1'), isTrue);
    expect(f('198.20.0.1'), isFalse);
    expect(f('198.17.0.1'), isFalse);
    expect(f('192.168.1.2'), isFalse);
  });

  test('udp trackers are dropped from a magnet and counted', () {
    final m =
        'magnet:?xt=urn:btih:$_hash&dn=x'
        '&tr=${Uri.encodeComponent('udp://a.example:1/announce')}'
        '&tr=${Uri.encodeComponent('http://b.example/announce')}';
    final out = withoutUdpTrackers(m);
    expect(out, contains('xt=urn:btih:$_hash'));
    expect(out, isNot(contains('udp')));
    expect(out, contains(Uri.encodeComponent('http://b.example/announce')));
    expect(
      udpTrackerCount(Uri.parse(m), [
        'udp://a.example:1/announce',
        'udp://c.example:2/a',
      ]),
      2,
    );
  });

  test('fake-IP and no metadata ends with the UDP-blocked failure after the grace', () async {
    final session = _Session(neverReady: true);
    final cache = Directory.systemTemp.createTempSync('udp-blocked-');
    addTearDown(() => cache.delete(recursive: true));
    final source = StreamSourceImpl(
      logger: MemoryLogger(),
      cacheDir: cache,
      torrentSessionFactory: (_) async => session,
      fakeIpProbe: () async => true,
      udpBlockedGrace: const Duration(milliseconds: 300),
    );
    addTearDown(source.dispose);
    final watch = Stopwatch()..start();
    await expectLater(
      source.open(
        SourceSpec(
          kind: SourceKind.torrentMagnet,
          uri: Uri.parse(
            'magnet:?xt=urn:btih:$_hash&tr=${Uri.encodeComponent('udp://a.example:1/announce')}',
          ),
        ),
      ),
      throwsA(
        isA<TransportFailure>().having(
          (f) => f.code,
          'code',
          'transport.torrent.udp_blocked',
        ),
      ),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    expect(session.magnets.single, isNot(contains('udp')));
  });
}

final class _Session implements TorrentSessionAdapter {
  _Session({this.neverReady = false});
  final bool neverReady;
  Uint8List? torrentBytes;
  final magnets = <String>[];

  @override
  Future<void> start() async {}

  @override
  Future<TorrentHandleAdapter> addMagnet(
    String magnet, {
    required String savePath,
    bool payloadPaused = false,
  }) async {
    magnets.add(magnet);
    return _Torrent(neverReady);
  }

  @override
  Future<TorrentHandleAdapter> addTorrent(
    Uint8List data, {
    required String savePath,
    bool payloadPaused = false,
  }) async {
    torrentBytes = data;
    return _Torrent(neverReady);
  }

  @override
  Future<TorrentHandleAdapter> loadResume(
    Uint8List data, {
    required String savePath,
    bool payloadPaused = false,
  }) => throw UnimplementedError();

  @override
  Future<void> dispose() async {}
}

/// Metadata read fails at once: the open ends after the add, which is all
/// these tests look at.
final class _Torrent implements TorrentHandleAdapter {
  _Torrent(this.neverReady);
  final bool neverReady;

  @override
  bool get metadataReady =>
      neverReady ? false : throw StateError('stop after add');

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
