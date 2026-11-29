import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/play_link.dart';

const _hex = '0123456789abcdef0123456789abcdef01234567';
const _b32 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';

/// Fails its first [failures] `openUrl` calls with a [SocketException], then hands over to a real client.
class _FlakyClient implements HttpClient {
  _FlakyClient(this.failures);
  int failures;
  final HttpClient real = HttpClient();
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    if (failures > 0) {
      failures--;
      return Future.error(const SocketException('connection reset'));
    }
    return real.openUrl(method, url);
  }

  @override
  void close({bool force = false}) => real.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late HttpServer server;
  late Directory dir;
  late String base;
  var heads = 0;

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('play-link-');
    addTearDown(() => dir.delete(recursive: true));
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    base = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      final response = request.response;
      final path = request.uri.path;
      if (request.method == 'HEAD') heads++;
      switch (path) {
        case '/bt':
          response.headers.contentType = ContentType(
            'application',
            'x-bittorrent',
          );
        case '/hls':
          response.headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
          );
        case '/hls2':
          response.headers.contentType = ContentType(
            'application',
            'x-mpegURL',
          );
        case '/big.torrent':
          response.headers.contentType = ContentType(
            'application',
            'x-bittorrent',
          );
          response.add(List<int>.filled(maxTorrentBytes + 1, 0x64));
        case '/html.torrent':
          response.write('<html>');
        case '/real.torrent':
          response.write('d4:infod4:name1:aee');
        case '/gone':
          response.statusCode = 404;
        default:
          response.headers.contentType = ContentType('video', 'x-matroska');
      }
      await response.close();
    });
  });

  File torrent(String name) =>
      File('${dir.path}/$name')..writeAsStringSync('d');

  test('classifier table', () async {
    final local = torrent('a.torrent').path;
    final table = <String, LinkKind>{
      'magnet:?xt=urn:btih:$_hex': LinkKind.magnet,
      '  MAGNET:?xt=urn:btih:${_hex.toUpperCase()}&dn=x  ': LinkKind.magnet,
      'magnet:?dn=x&xt=urn:btih:$_b32': LinkKind.magnet,
      'magnet:?xt=urn:btih:${_b32.toLowerCase()}': LinkKind.magnet,
      local: LinkKind.torrentFile,
      ' ${local.replaceAll('.torrent', '.TORRENT')} ': LinkKind.torrentFile,
      Uri.file(local).toString(): LinkKind.torrentFile,
      'https://e.example/a/b.torrent': LinkKind.torrentUrl,
      'HTTPS://E.EXAMPLE/a/b.torrent?x=1': LinkKind.torrentUrl,
      'https://e.example/a.m3u8': LinkKind.hls,
      'https://e.example/a/b.M3U8?token=abc&e=2': LinkKind.hls,
      'https://e.example/a.m3u': LinkKind.hls,
      '$base/bt': LinkKind.torrentUrl,
      '$base/hls': LinkKind.hls,
      '$base/hls2?q=1': LinkKind.hls,
      '$base/movie.mkv?sig=a b'.replaceAll(' ', '%20'): LinkKind.directFile,
      '$base/gone': LinkKind.directFile,
      '  $base/x  ': LinkKind.directFile,
    };
    for (final entry in table.entries) {
      expect(await classifyLink(entry.key), entry.value, reason: entry.key);
    }
  });

  test('extension decides without a HEAD request', () async {
    heads = 0;
    await classifyLink('$base/a.m3u8');
    await classifyLink('$base/a.torrent');
    expect(heads, 0);
    await classifyLink('$base/a');
    expect(heads, 0, reason: 'a content-type probe is a ranged GET, never a HEAD');
  });

  test('a presigned-style origin that 403s HEAD classifies by ranged GET', () async {
    final methods = <String>[];
    final signed = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => signed.close(force: true));
    signed.listen((request) async {
      methods.add(request.method);
      final response = request.response;
      if (request.method != 'GET' || request.headers.value('range') != 'bytes=0-0') {
        response.statusCode = HttpStatus.forbidden;
      } else {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set('Content-Range', 'bytes 0-0/99');
        final type = switch (request.uri.path) {
          '/bt' => ContentType('application', 'x-bittorrent'),
          '/hls' => ContentType('application', 'vnd.apple.mpegurl'),
          _ => ContentType('video', 'mp4'),
        };
        response.headers.contentType = type;
        response.add([0]);
      }
      await response.close();
    });
    final origin = 'http://127.0.0.1:${signed.port}';
    expect(await classifyLink('$origin/bt'), LinkKind.torrentUrl);
    expect(await classifyLink('$origin/hls'), LinkKind.hls);
    expect(await classifyLink('$origin/v'), LinkKind.directFile);
    expect(methods, ['GET', 'GET', 'GET']);
  });

  test('a 200 answer is aborted, not downloaded', () async {
    var sent = 0;
    final big = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => big.close(force: true));
    big.listen((request) async {
      final response = request.response..headers.contentType = ContentType('video', 'mp4');
      final chunk = List<int>.filled(16 * 1024, 1);
      try {
        for (var i = 0; i < 3200; i++) {
          response.add(chunk);
          await response.flush();
          sent += chunk.length;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await response.close();
      } on Object {
        // the client hung up, as intended
      }
    });
    expect(await classifyLink('http://127.0.0.1:${big.port}/v'), LinkKind.directFile);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(sent, lessThan(1024 * 1024));
  });

  test('one connection error is retried, two fail', () async {
    var made = 0;
    final kind = await classifyLink(
      '$base/video.mkv',
      clientFactory: () => _FlakyClient(made++ == 0 ? 1 : 0),
    );
    expect(kind, LinkKind.directFile);
    expect(made, 2);
    made = 0;
    await expectLater(
      classifyLink('$base/video.mkv', clientFactory: () {
        made++;
        return _FlakyClient(1);
      }),
      throwsA(isA<PlayLinkFailure>().having((f) => f.cause, 'cause', isA<SocketException>())),
    );
    expect(made, 2);
  });

  test('invalid input is a typed failure', () async {
    final bad = <String>[
      '',
      '   ',
      'hello world',
      'ftp://e.example/a.mkv',
      'http://',
      'magnet:',
      'magnet:?dn=x',
      'magnet:?xt=urn:btih:xyz',
      'magnet:?xt=urn:sha1:$_hex',
      '${dir.path}/missing.torrent',
      '${dir.path}/movie.mkv',
    ];
    for (final input in bad) {
      await expectLater(
        classifyLink(input),
        throwsA(isA<PlayLinkFailure>()),
        reason: input,
      );
    }
    await expectLater(
      classifyLink('http://127.0.0.1:1/x'),
      throwsA(isA<PlayLinkFailure>()),
      reason: 'unreachable host',
    );
  });

  group('resolver', () {
    late LinkResolver resolver;
    setUp(
      () => resolver = LinkResolver(torrentDir: Directory('${dir.path}/t')),
    );

    test('each kind becomes the matching SourceSpec', () async {
      final magnet = await resolver.resolve(' magnet:?xt=urn:btih:$_hex ');
      expect(magnet.kind, SourceKind.torrentMagnet);
      expect(magnet.uri.toString(), 'magnet:?xt=urn:btih:$_hex');
      final file = await resolver.resolve(torrent('b.torrent').path);
      expect(file.kind, SourceKind.torrentFile);
      expect(file.uri.toFilePath(), '${dir.path}/b.torrent');
      final hls = await resolver.resolve('$base/a.m3u8?t=1');
      expect(hls.kind, SourceKind.hlsUrl);
      final direct = await resolver.resolve('$base/movie.mkv');
      expect(direct.kind, SourceKind.httpUrl);
    });

    test('a torrent URL is downloaded to a stable local file', () async {
      final first = await resolver.resolve('$base/real.torrent');
      final again = await resolver.resolve('$base/real.torrent');
      expect(first.kind, SourceKind.torrentFile);
      expect(first.uri, again.uri);
      expect(File.fromUri(first.uri).readAsStringSync(), 'd4:infod4:name1:aee');
    });

    test('bad torrent downloads are failures', () async {
      for (final path in ['/big.torrent', '/html.torrent']) {
        await expectLater(
          resolver.resolve('$base$path'),
          throwsA(isA<PlayLinkFailure>()),
          reason: path,
        );
      }
    });
  });

  test('linkTitle: magnet dn, URL file name, local file name, else null', () {
    expect(
      linkTitle('magnet:?xt=urn:btih:$_hex&dn=Sample+Film'),
      'Sample Film',
    );
    expect(linkTitle('magnet:?xt=urn:btih:$_hex'), isNull);
    expect(linkTitle('https://x.test/a/My%20Film.mp4?t=1'), 'My Film.mp4');
    expect(linkTitle('/tmp/dir/x.torrent'), 'x.torrent');
    expect(linkTitle('https://x.test/'), isNull);
  });

  test('torrentName reads info.name; malformed or nameless is null', () {
    Uint8List b(String s) => Uint8List.fromList(utf8.encode(s));
    expect(
      torrentName(
        b(
          'd8:announce3:udp4:infod6:lengthi5e4:name10:Sample.mkv12:piece lengthi16384eee',
        ),
      ),
      'Sample.mkv',
    );
    expect(torrentName(b('d4:infod6:lengthi5eee')), isNull);
    expect(torrentName(b('d4:infod4:name99:shorte')), isNull);
    expect(torrentName(b('not a torrent')), isNull);
    expect(torrentName(Uint8List(0)), isNull);
  });
}
