// Fast HLS start. FFmpeg's HLS demuxer reads every variant and rendition
// playlist of a master playlist, one after another, before it plays anything
// (FFmpeg trac #2886): 20+ playlists is 10-50 s on a slow link. The app picks one
// variant itself and hands mpv a master playlist of just that variant and its
// group's audio renditions (each stays a selectable track). Subtitle renditions stay out of
// it: FFmpeg's HLS demuxer would read every WebVTT segment at open (hls_subtitles.dart).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Maximum age of a persisted HLS bandwidth estimate before cold-start fallback.
const Duration hlsBandwidthMaxAge = Duration(days: 7);

/// Age after which a persisted HLS bandwidth estimate begins decaying smoothly.
const Duration hlsBandwidthDecayStart = Duration(days: 1);

/// Maximum height and bitrate allowed on a cold start (no fresh `< 7 d` estimate)
/// so playback avoids stalling on heavy 4K initial probes before `HlsAbr` ramps.
const int coldStartMaxHeight = 1080;
const int coldStartMaxBandwidth = 6000000;

/// One persisted per-host EWMA throughput estimate.
final class HlsBandwidthRecord {
  const HlsBandwidthRecord({
    required this.bitsPerSecond,
    required this.updatedAt,
  });

  final double bitsPerSecond;
  final DateTime updatedAt;
}

/// Lightweight JSON-backed cache for per-host HLS EWMA throughput estimates
/// with 7-day expiry and smooth staleness decay.
final class HlsBandwidthStore {
  HlsBandwidthStore(this.file);

  final File file;
  final Map<String, HlsBandwidthRecord> _records = {};
  Future<void> _writeTail = Future<void>.value();

  /// Loads persisted entries from [file], discarding expired (`>= 7 d`) or
  /// malformed entries safely.
  Future<void> load({DateTime? now}) async {
    if (!await file.exists()) return;
    try {
      final raw = jsonDecode(await file.readAsString());
      if (raw is! Map) return;
      final clock = (now ?? DateTime.now()).toUtc();
      _records.clear();
      for (final entry in raw.entries) {
        final host = entry.key;
        final value = entry.value;
        if (host is! String || value is! Map) continue;
        final bps = (value['bps'] as num?)?.toDouble();
        final updatedMs = (value['updatedAtMs'] as num?)?.toInt();
        if (bps == null || !bps.isFinite || bps <= 0 || updatedMs == null) {
          continue;
        }
        final updatedAt = DateTime.fromMillisecondsSinceEpoch(
          updatedMs,
          isUtc: true,
        );
        if (clock.difference(updatedAt) >= hlsBandwidthMaxAge) continue;
        _records[host] = HlsBandwidthRecord(
          bitsPerSecond: bps,
          updatedAt: updatedAt,
        );
      }
    } on Object {
      // Corrupt or unreadable cache falls back cleanly to cold-start caps.
    }
  }

  /// Persists the current in-memory map atomically to [file].
  Future<void> save() {
    final snapshot = <String, Map<String, Object>>{
      for (final entry in _records.entries)
        entry.key: {
          'bps': entry.value.bitsPerSecond,
          'updatedAtMs': entry.value.updatedAt.toUtc().millisecondsSinceEpoch,
        },
    };
    _writeTail = _writeTail.then((_) async {
      try {
        await file.parent.create(recursive: true);
        final tmp = File('${file.path}.tmp');
        await tmp.writeAsString(jsonEncode(snapshot), flush: true);
        await tmp.rename(file.path);
      } on Object {
        // Non-fatal: cache persistence never interrupts playback.
      }
    });
    return _writeTail;
  }

  void record(String host, double bitsPerSecond, {DateTime? now}) {
    if (host.isEmpty || !bitsPerSecond.isFinite || bitsPerSecond <= 0) return;
    _records[host] = HlsBandwidthRecord(
      bitsPerSecond: bitsPerSecond,
      updatedAt: (now ?? DateTime.now()).toUtc(),
    );
    unawaited(save());
  }

  /// Returns the effective bandwidth estimate for [host] at [now], or `null`
  /// when absent or older than [hlsBandwidthMaxAge] (7 days). Entries older
  /// than [hlsBandwidthDecayStart] decay linearly to 50% at 7 days.
  double? estimateFor(String host, {DateTime? now}) {
    final entry = _records[host];
    if (entry == null) return null;
    final age = (now ?? DateTime.now()).toUtc().difference(entry.updatedAt);
    if (age >= hlsBandwidthMaxAge) {
      _records.remove(host);
      return null;
    }
    if (age <= hlsBandwidthDecayStart) return entry.bitsPerSecond;
    final windowUs =
        hlsBandwidthMaxAge.inMicroseconds -
        hlsBandwidthDecayStart.inMicroseconds;
    final elapsedUs = age.inMicroseconds - hlsBandwidthDecayStart.inMicroseconds;
    final fraction = (elapsedUs / windowUs).clamp(0.0, 1.0);
    return entry.bitsPerSecond * (1.0 - 0.5 * fraction);
  }

  void clear() => _records.clear();
}

class HlsRendition {
  const HlsRendition({required this.uri, this.name, this.language, this.isDefault = false});
  final Uri uri;
  final String? name;
  final String? language;
  final bool isDefault;
}

class HlsVariant {
  const HlsVariant({required this.uri, required this.bandwidth, this.height, this.audioGroup, this.subtitleGroup, this.codecs});
  final Uri uri;
  final int bandwidth;

  /// RESOLUTION height; null when the playlist does not say.
  final int? height;
  final String? audioGroup;
  final String? subtitleGroup;

  /// CODECS attribute, e.g. `avc1.64002a,mp4a.40.2`.
  final String? codecs;

  /// The codec families (`avc1,mp4a`): variants of another set are no alternative for the playing one.
  String get codecSet => ((codecs ?? '').split(',').map((c) => c.trim().split('.').first).toList()..sort()).join(',');
}

class HlsMaster {
  const HlsMaster(this.variants, this.audio, this.subtitles);
  final List<HlsVariant> variants;

  /// Renditions by GROUP-ID; only those with their own URI.
  final Map<String, List<HlsRendition>> audio;
  final Map<String, List<HlsRendition>> subtitles;
}

/// The playlist's attribute list (`KEY=value,KEY="quoted, value"`).
Map<String, String> _attributes(String list) => {
  for (final m in RegExp(r'([A-Z0-9-]+)=("([^"]*)"|[^,]*)').allMatches(list))
    m[1]!: m[3] ?? m[2]!,
};

/// Parses a master playlist; null when [text] is a media playlist (no
/// variants), so it plays as it is.
HlsMaster? parseHlsMaster(String text, Uri base) {
  final variants = <HlsVariant>[];
  final audio = <String, List<HlsRendition>>{};
  final subtitles = <String, List<HlsRendition>>{};
  final lines = const LineSplitter().convert(text).map((l) => l.trim()).toList();
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (line.startsWith('#EXT-X-STREAM-INF:')) {
      final a = _attributes(line.substring('#EXT-X-STREAM-INF:'.length));
      final next = lines.skip(i + 1).firstWhere((l) => l.isNotEmpty && !l.startsWith('#'), orElse: () => '');
      if (next.isEmpty) continue;
      variants.add(HlsVariant(
        uri: base.resolve(next),
        bandwidth: int.tryParse(a['BANDWIDTH'] ?? '') ?? 0,
        height: int.tryParse((a['RESOLUTION'] ?? '').split('x').last),
        audioGroup: a['AUDIO'],
        subtitleGroup: a['SUBTITLES'],
        codecs: a['CODECS'],
      ));
    } else if (line.startsWith('#EXT-X-MEDIA:')) {
      final a = _attributes(line.substring('#EXT-X-MEDIA:'.length));
      final uri = a['URI'];
      final group = a['GROUP-ID'];
      if (uri == null || group == null) continue; // muxed into the variant
      final rendition = HlsRendition(
        uri: base.resolve(uri),
        name: a['NAME'],
        language: a['LANGUAGE'],
        isDefault: a['DEFAULT'] == 'YES',
      );
      if (a['TYPE'] == 'AUDIO') (audio[group] ??= []).add(rendition);
      if (a['TYPE'] == 'SUBTITLES') (subtitles[group] ??= []).add(rendition);
    }
  }
  return variants.isEmpty ? null : HlsMaster(variants, audio, subtitles);
}

/// Speed (bit/s) the connection to a server last measured, persisted when
/// [configureHlsBandwidthStore] attaches an app-cache store.
final Map<String, HlsBandwidthRecord> _knownSpeeds = {};
HlsBandwidthStore? _bandwidthStore;

/// Attaches (or detaches when `null`) the persistent HLS bandwidth store.
void configureHlsBandwidthStore(HlsBandwidthStore? store) {
  _bandwidthStore = store;
}

/// Clears in-memory speed estimates (primarily for isolated tests).
void clearKnownHlsSpeeds() {
  _knownSpeeds.clear();
}

void rememberHlsSpeed(String host, double bitsPerSecond, {DateTime? now}) {
  if (host.isEmpty || !bitsPerSecond.isFinite || bitsPerSecond <= 0) return;
  final timestamp = (now ?? DateTime.now()).toUtc();
  _knownSpeeds[host] = HlsBandwidthRecord(
    bitsPerSecond: bitsPerSecond,
    updatedAt: timestamp,
  );
  _bandwidthStore?.record(host, bitsPerSecond, now: timestamp);
}

double? knownHlsSpeed(String host, {DateTime? now}) {
  final stored = _bandwidthStore?.estimateFor(host, now: now);
  if (stored != null) return stored;
  final entry = _knownSpeeds[host];
  if (entry == null) return null;
  final age = (now ?? DateTime.now()).toUtc().difference(entry.updatedAt);
  if (age >= hlsBandwidthMaxAge) {
    _knownSpeeds.remove(host);
    return null;
  }
  if (age <= hlsBandwidthDecayStart) return entry.bitsPerSecond;
  final windowUs =
      hlsBandwidthMaxAge.inMicroseconds - hlsBandwidthDecayStart.inMicroseconds;
  final elapsedUs = age.inMicroseconds - hlsBandwidthDecayStart.inMicroseconds;
  final fraction = (elapsedUs / windowUs).clamp(0.0, 1.0);
  return entry.bitsPerSecond * (1.0 - 0.5 * fraction);
}

/// Part of a measured speed a start variant may use.
const startSpeedShare = 0.7;

/// The start variant. With a measured [speed] (bit/s): the highest bandwidth that fits [startSpeedShare] of it
/// (the lowest variant when none does). Otherwise (cold start, no fresh `< 7 d` estimate) cap below heavy 4K
/// streams (`<= 1080p` / `<= 6 Mbps` fast-start tier) and pick the height closest to 720 (lower on a tie,
/// higher bandwidth among equals); without any RESOLUTION, pick the middle capped bandwidth (or lowest when
/// every variant exceeds the cold-start cap).
HlsVariant pickVariant(HlsMaster master, {double? speed}) {
  if (speed != null) {
    final byBandwidth = [...master.variants]..sort((a, b) => a.bandwidth - b.bandwidth);
    return byBandwidth.lastWhere((v) => v.bandwidth <= speed * startSpeedShare, orElse: () => byBandwidth.first);
  }
  final sized = master.variants.where((v) => v.height != null).toList();
  if (sized.isEmpty) {
    final byBandwidth = [...master.variants]..sort((a, b) => a.bandwidth - b.bandwidth);
    final capped = byBandwidth.where((v) => v.bandwidth <= coldStartMaxBandwidth).toList();
    if (capped.isEmpty) return byBandwidth.first;
    return capped[(capped.length - 1) ~/ 2];
  }
  final non4k = sized.where((v) => v.height! <= coldStartMaxHeight).toList();
  if (non4k.isEmpty) {
    final byBandwidth = [...sized]..sort((a, b) => a.bandwidth - b.bandwidth);
    return byBandwidth.first;
  }
  final fastStart = non4k.where((v) => v.bandwidth <= coldStartMaxBandwidth).toList();
  final pool = fastStart.isNotEmpty ? fastStart : non4k;
  int distance(HlsVariant v) => (v.height! - startHeight).abs();
  return pool.reduce((a, b) {
    if (distance(a) != distance(b)) return distance(a) < distance(b) ? a : b;
    if (a.height != b.height) return a.height! < b.height! ? a : b;
    return b.bandwidth > a.bandwidth ? b : a;
  });
}

/// Where an HLS stream starts; the connection moves it from there.
const startHeight = 720;

/// The variant's audio renditions, the default one first.
List<HlsRendition> audioFor(HlsMaster master, HlsVariant variant) {
  final group = [...?master.audio[variant.audioGroup]];
  group.sort((a, b) => (b.isDefault ? 1 : 0) - (a.isDefault ? 1 : 0));
  return group;
}

String _quoted(String value) => value.replaceAll('"', "'");

/// A master playlist of just [variant] with its [audio] renditions (default first), every URI
/// absolute. One FFmpeg HLS demuxer opens it, so each rendition stays a named track (an mpv EDL opened them
/// one after the other and stalled).
String buildHlsMaster(HlsVariant variant, List<HlsRendition> audio) {
  final audioGroup = variant.audioGroup ?? 'audio';
  final out = StringBuffer('#EXTM3U\n');
  void media(String type, String group, List<HlsRendition> renditions) {
    for (final r in renditions) {
      out.writeln([
        '#EXT-X-MEDIA:TYPE=$type,GROUP-ID="${_quoted(group)}"',
        if (r.language != null) 'LANGUAGE="${_quoted(r.language!)}"',
        if (r.name != null) 'NAME="${_quoted(r.name!)}"',
        'DEFAULT=${r.isDefault ? 'YES' : 'NO'},AUTOSELECT=YES',
        'URI="${r.uri}"',
      ].join(','));
    }
  }

  media('AUDIO', audioGroup, audio);
  out
    ..writeln(
      '#EXT-X-STREAM-INF:BANDWIDTH=${variant.bandwidth}'
      '${audio.isEmpty ? '' : ',AUDIO="${_quoted(audioGroup)}"'}',
    )
    ..writeln(variant.uri);
  return out.toString();
}

/// What to open instead of an HLS master playlist.
class HlsStart {
  const HlsStart(this.playUri, this.subtitles, this.note, this.master, this.variant);
  final Uri playUri;
  final List<HlsRendition> subtitles;

  /// One line for the log: the chosen variant and track counts.
  final String note;

  /// The parsed master and the variant [playUri] plays, for switching variants.
  final HlsMaster master;
  final HlsVariant variant;
}

/// The one-variant master of [variant] (written under [tempDir]), or the variant's own playlist when it has no separate audio.
Future<HlsStart> hlsStartFor(HlsMaster master, HlsVariant variant, Directory tempDir, Uri masterUri) async {
  final audio = audioFor(master, variant);
  final subtitles = [...?master.subtitles[variant.subtitleGroup]];
  final note = 'variant ${variant.bandwidth} bit/s (${variant.height ?? '?'}p) of ${master.variants.length}, '
      '${audio.length} audio, ${subtitles.length} subtitle renditions';
  if (audio.isEmpty) return HlsStart(variant.uri, subtitles, note, master, variant);
  await tempDir.create(recursive: true);
  final file = File('${tempDir.path}/hls-${masterUri.toString().hashCode.toUnsigned(32)}-${variant.bandwidth}.m3u8');
  await file.writeAsString(buildHlsMaster(variant, audio));
  return HlsStart(file.uri, subtitles, note, master, variant);
}

Future<String> fetchHlsText(HttpClient client, Uri uri, Map<String, String> headers) async {
  final request = await client.getUrl(uri).timeout(const Duration(seconds: 10));
  headers.forEach(request.headers.set);
  final response = await request.close().timeout(const Duration(seconds: 10));
  if (response.statusCode != HttpStatus.ok) {
    throw HttpException('HTTP ${response.statusCode}', uri: uri);
  }
  return utf8.decoder.bind(response).join().timeout(const Duration(seconds: 10));
}

/// Resolves [master] to one variant ([speed]: see [pickVariant]). Null when it is not a master playlist (it plays as
/// it is). The master is read twice at most (one retry after a failure, a first read often fails on a cold
/// connection); the second error propagates. Only the master is fetched.
Future<HlsStart?> resolveHlsStart(
  Uri master, {
  required Directory tempDir,
  Map<String, String> headers = const {},
  HttpClient Function() clientFactory = HttpClient.new,
  double? speed,
  Duration retryAfter = const Duration(milliseconds: 300),
}) async {
  final client = clientFactory();
  try {
    String text;
    try {
      text = await fetchHlsText(client, master, headers);
    } on Object {
      await Future<void>.delayed(retryAfter);
      text = await fetchHlsText(client, master, headers);
    }
    final parsed = parseHlsMaster(text, master);
    return parsed == null ? null : await hlsStartFor(parsed, pickVariant(parsed, speed: speed), tempDir, master);
  } finally {
    client.close(force: true);
  }
}
