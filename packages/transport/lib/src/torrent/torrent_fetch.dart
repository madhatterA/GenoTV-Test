import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import '../http/http_options.dart';

/// Public TCP trackers (HTTPS first). UDP trackers and DHT do not get through
/// most xray tunnels; these announces are plain TCP. List and reasoning:
/// research/VortX/app/SourcesShared/TorrentTrackers.swift `defaults`.
const List<String> httpTrackers = [
  'https://tracker.alaskantf.com:443/announce',
  'https://tracker.bt4g.com:443/announce',
  'https://tracker.moeblog.cn:443/announce',
  'https://tracker.pmman.tech:443/announce',
  'https://tracker.zhuqiy.com:443/announce',
  'http://open.tracker.cl:1337/announce',
  'http://tracker.opentrackr.org:1337/announce',
  'http://tracker.files.fm:6969/announce',
];

const int _maxTorrentFileBytes = 8 * 1024 * 1024;
const Duration _torrentFileTimeout = Duration(seconds: 15);

/// The magnet with every [httpTrackers] entry it does not already carry.
String withHttpTrackers(String magnet) {
  final have = Uri.parse(magnet).queryParametersAll['tr'] ?? const <String>[];
  final extra = [
    for (final t in httpTrackers)
      if (!have.contains(t)) '&tr=${Uri.encodeComponent(t)}',
  ];
  return '$magnet${extra.join()}';
}

/// The provider's own `.torrent` link carried in the magnet's `xs` field, or null.
Uri? torrentFileLink(Uri magnet) {
  for (final value in magnet.queryParametersAll['xs'] ?? const <String>[]) {
    final uri = Uri.tryParse(value);
    if (uri != null &&
        uri.host.isNotEmpty &&
        (uri.scheme == 'https' || uri.scheme == 'http')) {
      return uri;
    }
  }
  return null;
}

/// The 40-hex info hash of a magnet, lower case, or null (base32 and other forms).
String? magnetInfoHash(Uri magnet) {
  for (final value in magnet.queryParametersAll['xt'] ?? const <String>[]) {
    final m = RegExp(r'^urn:btih:([0-9a-fA-F]{40})$').firstMatch(value);
    if (m != null) return m.group(1)!.toLowerCase();
  }
  return null;
}

/// Downloads the `.torrent` file at [link] (HTTPS first; a plain-http link is
/// upgraded and, if that fails, tried as given). Returns null and logs when
/// nothing usable arrives: the caller then opens the magnet.
Future<Uint8List?> fetchTorrentFile(
  Uri link,
  TransportOptions options,
  AppLogger logger, {
  int? maxBytes,
}) async {
  final tries = link.scheme == 'http' ? [link.replace(scheme: 'https'), link] : [link];
  for (final url in tries) {
    final client = configureOriginClient(HttpClient(), options);
    try {
      final bytes = await _get(client, url, maxBytes ?? _maxTorrentFileBytes).timeout(_torrentFileTimeout);
      // A bencoded torrent is a dictionary with an info dictionary.
      if (bytes.isNotEmpty && bytes.first == 0x64 && _hasInfo(bytes)) return bytes;
      logger.warn('torrent file $url is not a torrent (${bytes.length} bytes)');
    } on Object catch (error) {
      logger.warn('torrent file $url failed: $error');
    } finally {
      client.close(force: true);
    }
  }
  return null;
}

bool _hasInfo(Uint8List bytes) {
  const needle = [0x34, 0x3a, 0x69, 0x6e, 0x66, 0x6f]; // "4:info"
  for (var i = 0; i + needle.length <= bytes.length; i++) {
    var j = 0;
    while (j < needle.length && bytes[i + j] == needle[j]) {
      j++;
    }
    if (j == needle.length) return true;
  }
  return false;
}

Future<Uint8List> _get(HttpClient client, Uri url, int maxBytes) async {
  final request = await client.getUrl(url);
  final response = await request.close();
  if (response.statusCode != 200) {
    await response.drain<void>();
    throw HttpException('status ${response.statusCode}', uri: url);
  }
  final out = BytesBuilder(copy: false);
  await for (final chunk in response) {
    out.add(chunk);
    if (out.length > maxBytes) {
      throw HttpException('over $maxBytes bytes', uri: url);
    }
  }
  return out.takeBytes();
}

/// 198.18.0.0/15: the range TUN "fake-IP" clients hand out (RFC 2544); UDP to
/// it usually goes nowhere (planning/torrents-over-xray.md).
bool isFakeIpAddress(InternetAddress a) =>
    a.type == InternetAddressType.IPv4 &&
    a.rawAddress[0] == 198 &&
    (a.rawAddress[1] == 18 || a.rawAddress[1] == 19);

/// True when one of this machine's own addresses is in the fake-IP range.
Future<bool> fakeIpActive() async {
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
  );
  return interfaces.any((i) => i.addresses.any(isFakeIpAddress));
}

/// The magnet without its `udp://` trackers (they only time out where UDP is dead).
String withoutUdpTrackers(String magnet) => magnet
    .split('&')
    .where(
      (part) =>
          !(part.startsWith('tr=') &&
              Uri.decodeComponent(part.substring(3)).startsWith('udp://')),
    )
    .join('&');

/// How many distinct `udp://` trackers a torrent will announce to.
int udpTrackerCount(Uri magnet, List<String> optionTrackers) => {
  ...(magnet.queryParametersAll['tr'] ?? const <String>[]),
  ...optionTrackers,
}.where((t) => t.startsWith('udp://')).length;
