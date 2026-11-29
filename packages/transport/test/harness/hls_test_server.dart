// Local slow-network HLS origin for tests (plain dart:io, tiny generated pieces, no media files).
//   /master.m3u8                 2 video variants (360p, 720p) + separate audio group "a" + 3 subtitle groups
//   /v/<360|720>/index.m3u8      [pieces] video pieces  /v/<h>/p<i>.ts
//   /a/en.m3u8                   [pieces] audio pieces  /a/p<i>.aac
//   /s/<lang>.m3u8               [pieces] WebVTT pieces /s/<lang>/p<i>.vtt  (en, fa, de)
// Every request waits [delay] before it answers. Counters per kind: total, in flight now, peak in flight;
// plus the TCP connections open now and their peak. Later phases assert lanes on them.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

enum HlsKind { master, playlist, video, audio, subtitle }

class HlsTestServer {
  HlsTestServer._(this._server, this.pieces, this.delay);

  static const languages = ['en', 'fa', 'de'];
  static const heights = [360, 720];

  final HttpServer _server;
  final int pieces;

  /// Wait before every answer; change it between requests as needed.
  Duration delay;

  /// Video pieces are this big (default 2 KiB) and sent in 16 KiB chunks with [chunkDelay] between them,
  /// so a test can drop a request mid-piece.
  int videoPieceBytes = 2048;
  Duration chunkDelay = Duration.zero;

  /// Video bytes written to sockets so far, and the distinct video connections (by remote port) seen.
  int videoBytesSent = 0;
  final Set<int> clientPorts = {};

  final Map<HlsKind, int> total = {for (final k in HlsKind.values) k: 0};
  final Map<HlsKind, int> inFlight = {for (final k in HlsKind.values) k: 0};
  final Map<HlsKind, int> peak = {for (final k in HlsKind.values) k: 0};
  int peakConnections = 0;
  int get openConnections => _server.connectionsInfo().total;
  final List<String> log = [];

  String get base => 'http://127.0.0.1:${_server.port}';
  Uri get master => Uri.parse('$base/master.m3u8');

  static Future<HlsTestServer> start({
    int pieces = 600,
    Duration delay = Duration.zero,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final s = HlsTestServer._(server, pieces, delay);
    server.listen(s._handle);
    return s;
  }

  Future<void> close() => _server.close(force: true);

  /// Bytes of one piece; 2 KiB, content derived from the path so tests can compare.
  static List<int> pieceBytes(String path) =>
      List<int>.generate(2048, (i) => (path.hashCode + i * 7) & 0xff);

  /// Piece URIs are relative to the playlist, like real CDNs: [prefix] is '' or 'lang/'.
  String _playlist(String prefix, String ext) =>
      '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:0\n'
      '${List.generate(pieces, (i) => '#EXTINF:2.0,\n${prefix}p$i.$ext\n').join()}#EXT-X-ENDLIST\n';

  (HlsKind, List<int>)? _route(String path) {
    List<int> text(String s) => utf8.encode(s);
    if (path == '/master.m3u8') {
      return (
        HlsKind.master,
        text(
          '#EXTM3U\n'
          '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="English",LANGUAGE="en",DEFAULT=YES,URI="a/en.m3u8"\n'
          '${languages.map((l) => '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="$l",LANGUAGE="$l",URI="s/$l.m3u8"\n').join()}'
          '${heights.map((h) => '#EXT-X-STREAM-INF:BANDWIDTH=${h * 4000},RESOLUTION=${h * 16 ~/ 9}x$h,AUDIO="a",SUBTITLES="s"\nv/$h/index.m3u8\n').join()}',
        ),
      );
    }
    final m = RegExp(r'^/(v/(\d+)|a|s/(\w+))/(index\.m3u8|en\.m3u8|p(\d+)\.(ts|aac|vtt))$').firstMatch(path);
    final lang = RegExp(r'^/s/(\w+)\.m3u8$').firstMatch(path);
    if (lang != null && languages.contains(lang[1])) {
      return (HlsKind.playlist, text(_playlist('${lang[1]}/', 'vtt')));
    }
    if (path == '/a/en.m3u8') return (HlsKind.playlist, text(_playlist('', 'aac')));
    if (m == null) return null;
    final dir = m[1]!;
    if (m[4] == 'index.m3u8' && dir.startsWith('v/') && heights.contains(int.parse(m[2]!))) {
      return (HlsKind.playlist, text(_playlist('', 'ts')));
    }
    final i = m[5] == null ? null : int.parse(m[5]!);
    if (i == null || i >= pieces) return null;
    if (dir.startsWith('v/') && m[6] == 'ts' && heights.contains(int.parse(m[2]!))) {
      return (HlsKind.video, pieceBytes(path));
    }
    if (dir == 'a' && m[6] == 'aac') return (HlsKind.audio, pieceBytes(path));
    if (m[3] != null && languages.contains(m[3]) && m[6] == 'vtt') {
      return (HlsKind.subtitle, text('WEBVTT\n\n00:00:00.000 --> 00:00:01.000\n$path\n'));
    }
    return null;
  }

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final route = _route(path);
    final res = req.response;
    if (route == null) {
      res.statusCode = HttpStatus.notFound;
      await res.close();
      return;
    }
    final (kind, body) = route;
    total[kind] = total[kind]! + 1;
    inFlight[kind] = inFlight[kind]! + 1;
    peak[kind] = max(peak[kind]!, inFlight[kind]!);
    peakConnections = max(peakConnections, openConnections);
    log.add('${kind.name} $path');
    final port = req.connectionInfo?.remotePort;
    if (port != null && kind == HlsKind.video) clientPorts.add(port);
    try {
      if (delay > Duration.zero) await Future<void>.delayed(delay);
      res.headers.contentType = ContentType(
        kind == HlsKind.playlist || kind == HlsKind.master ? 'application' : 'video',
        kind == HlsKind.playlist || kind == HlsKind.master ? 'vnd.apple.mpegurl' : 'mp2t',
      );
      final data = kind == HlsKind.video ? List<int>.filled(videoPieceBytes, 1) : body;
      res.contentLength = data.length;
      if (kind == HlsKind.video && chunkDelay > Duration.zero) {
        for (var o = 0; o < data.length; o += 16384) {
          res.add(data.sublist(o, min(o + 16384, data.length)));
          videoBytesSent += min(16384, data.length - o);
          await res.flush();
          await Future<void>.delayed(chunkDelay);
        }
      } else {
        res.add(data);
        if (kind == HlsKind.video) videoBytesSent += data.length;
      }
      await res.close();
    } on Object {
      // client went away mid-answer (seek abort tests); nothing to report
    } finally {
      inFlight[kind] = inFlight[kind]! - 1;
    }
  }
}
