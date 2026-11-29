// HLS subtitle renditions, the hls.js way: the player's own subtitle loader fetches the WebVTT playlist and
// segments, never the media demuxer (FFmpeg's HLS demuxer reads every segment one by one at open and delays the
// first frame by the segment count x the round trip). The app downloads each rendition in the background, joins
// it into one local .vtt and adds that file as an external subtitle.
import 'dart:async';
import 'dart:io';

import 'package:core/core.dart';

import 'hls_start.dart';

final RegExp _timestampMap = RegExp(r'X-TIMESTAMP-MAP=(?:MPEGTS:(\d+),LOCAL:([\d:.]+)|LOCAL:([\d:.]+),MPEGTS:(\d+))');
final RegExp _cueTime = RegExp(r'(?:(\d+):)?(\d{1,2}):(\d{2})\.(\d{3})');

double? _seconds(String? t) {
  final m = t == null ? null : _cueTime.firstMatch(t);
  if (m == null) return null;
  return int.parse(m[1] ?? '0') * 3600 + int.parse(m[2]!) * 60 + int.parse(m[3]!) + int.parse(m[4]!) / 1000;
}

String _stamp(double seconds) {
  final ms = (seconds < 0 ? 0 : seconds * 1000).round();
  String p(int v, int n) => v.toString().padLeft(n, '0');
  return '${p(ms ~/ 3600000, 2)}:${p(ms ~/ 60000 % 60, 2)}:${p(ms ~/ 1000 % 60, 2)}.${p(ms % 1000, 3)}';
}

/// The segment URIs of a WebVTT media playlist, resolved against [base].
List<Uri> hlsSegmentUris(String playlist, Uri base) => [
  for (final line in playlist.split('\n').map((l) => l.trim()))
    if (line.isNotEmpty && !line.startsWith('#')) base.resolve(line),
];

/// One WebVTT file from the segments in order: one header, every cue once. A segment's `X-TIMESTAMP-MAP`
/// (MPEGTS ticks of 90 kHz = LOCAL cue time) is applied relative to the first segment's map, which is taken
/// as playback time 0; segments with equal maps (the usual case) keep their cue times.
String joinWebVtt(List<String> segments) {
  final out = StringBuffer('WEBVTT\n');
  final seen = <String>{};
  double? base;
  for (final segment in segments) {
    final map = _timestampMap.firstMatch(segment);
    var shift = 0.0;
    if (map != null) {
      final ticks = int.parse(map[1] ?? map[4]!);
      final delta = ticks / 90000 - (_seconds(map[2] ?? map[3]) ?? 0);
      shift = delta - (base ??= delta);
    }
    for (final block in segment.replaceAll('\r\n', '\n').split(RegExp(r'\n{2,}'))) {
      final lines = block.trim().split('\n');
      final at = lines.indexWhere((l) => l.contains('-->'));
      if (at < 0) continue; // the header, NOTE, STYLE and REGION blocks
      final parts = lines[at].split('-->');
      final settings = parts[1].trim().split(RegExp(r'\s+'));
      final start = _seconds(parts[0]);
      final end = _seconds(settings.first);
      if (start == null || end == null) continue;
      final cue = '${_stamp(start + shift)} --> ${_stamp(end + shift)}'
          '${settings.length > 1 ? ' ${settings.skip(1).join(' ')}' : ''}\n${lines.skip(at + 1).join('\n')}';
      if (seen.add(cue)) out.write('\n$cue\n');
    }
  }
  return out.toString();
}

/// Downloads [rendition] (up to [parallel] segments at a time) into one .vtt under [dir]. Null when [cancelled]
/// turned true on the way. Errors propagate: the caller only warns.
Future<File?> downloadHlsSubtitle(
  HlsRendition rendition, {
  required Directory dir,
  Map<String, String> headers = const {},
  int parallel = 6,
  bool Function() cancelled = _never,
  HttpClient Function() clientFactory = HttpClient.new,
}) async {
  final client = clientFactory();
  try {
    final uris = hlsSegmentUris(await fetchHlsText(client, rendition.uri, headers), rendition.uri);
    final texts = List<String>.filled(uris.length, '');
    var next = 0;
    Future<void> worker() async {
      while (next < uris.length && !cancelled()) {
        final i = next++;
        texts[i] = await fetchHlsText(client, uris[i], headers);
      }
    }

    await Future.wait([for (var i = 0; i < parallel; i++) worker()]);
    if (cancelled()) return null;
    await dir.create(recursive: true);
    final file = File('${dir.path}/sub-${rendition.uri.toString().hashCode.toUnsigned(32)}.vtt');
    await file.writeAsString(joinWebVtt(texts));
    return file;
  } finally {
    client.close(force: true);
  }
}

bool _never() => false;

/// [renditions] in loading order: the user's preferred subtitle language first, then the stream's default,
/// then the rest (each group keeps the playlist's order).
List<HlsRendition> orderHlsSubtitles(List<HlsRendition> renditions, {PlayerLanguage? preferred}) {
  int rank(HlsRendition r) => preferred != null && preferred.matches(r.language) ? 0 : r.isDefault ? 1 : 2;
  final indexed = renditions.indexed.toList()
    ..sort((a, b) {
      final byRank = rank(a.$2).compareTo(rank(b.$2));
      return byRank != 0 ? byRank : a.$1.compareTo(b.$1);
    });
  return [for (final (_, r) in indexed) r];
}

/// Loads the first of [ordered] at once; the others only after [bufferReady] completes (the video has its
/// buffer), so they never take bandwidth from the picture. [load] reports its own failures.
Future<void> loadHlsSubtitlesInOrder(
  List<HlsRendition> ordered, {
  required Future<void> Function(HlsRendition) load,
  required Future<void> Function() bufferReady,
  bool Function() cancelled = _never,
}) async {
  if (ordered.isEmpty) return;
  await load(ordered.first);
  if (ordered.length == 1) return;
  await bufferReady();
  for (final rendition in ordered.skip(1)) {
    if (cancelled()) return;
    await load(rendition);
  }
}
