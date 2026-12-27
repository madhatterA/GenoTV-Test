import 'package:contracts/contracts.dart';

/// The compact, safe-to-display parts of a provider stream.
class StreamDisplay {
  const StreamDisplay({
    required this.badges,
    required this.name,
    required this.fileName,
    this.release = false,
    this.seeders,
  });

  final List<String> badges;
  final String name;
  final String fileName;

  /// True when the info dialog shows a torrent release name, not a file name.
  final bool release;
  final int? seeders;
}

/// A provider that names each stream's site (`Site: <name>` label line, e.g.
/// Playtorrio Direct) lists independent streams; only unnamed HLS variants
/// of one title (30nama) collapse to a single Auto row.
bool _hasSite(SourceSpec spec) =>
    (spec.label ?? '').split('\n').any((l) => l.startsWith('Site: '));

List<SourceSpec> collapseHls(List<SourceSpec> streams) {
  bool collapsible(SourceSpec s) => s.kind == SourceKind.hlsUrl && !_hasSite(s);
  final hls = streams.where(collapsible).toList();
  if (hls.isEmpty) return streams;
  final auto = hls.firstWhere(
    (s) => (s.label ?? '').toLowerCase().contains('auto'),
    orElse: () => hls.first,
  );
  var included = false;
  return [
    for (final stream in streams)
      if (!collapsible(stream))
        stream
      else if (!included && (included = true))
        auto,
  ];
}

StreamDisplay parseStreamDisplay(
  SourceSpec spec, {
  required String providerName,
  String torrentName = 'Torrent',
  bool fast = false,
}) {
  final fileName = streamFileName(spec);
  final torrent =
      spec.kind == SourceKind.torrentMagnet ||
      spec.kind == SourceKind.torrentFile;
  final metadata = <String, String>{
    for (final line in (spec.label ?? '').split('\n'))
      if (line.contains(': '))
        line.substring(0, line.indexOf(': ')): line.substring(
          line.indexOf(': ') + 2,
        ),
  };
  final group = torrent
      ? metadata['Release group']
      : RegExp(r'-([A-Za-z][A-Za-z0-9]{1,20})(?=[._-]|$)')
            .firstMatch(fileName)?[1];
  // The release group is a name, not a spec: `-CC.mkv` must not add a CC badge.
  final specText = group == null
      ? fileName
      : fileName.replaceFirst('-$group', '');
  final structured = '${spec.quality ?? ''} ${spec.label ?? ''}';
  final badges = <String>[];
  if (spec.kind == SourceKind.hlsUrl) {
    // Quality when known, then a plain HLS tag (owner 2026-10-10: the old
    // circular "auto" icon read as a refresh button).
    if (_resolution(spec.quality ?? '') case final resolution?) {
      badges.add(resolution);
    }
    badges.add('HLS');
  } else {
    final resolution =
        _resolution(spec.quality ?? '') ??
        _resolution(spec.label ?? '') ??
        _resolution(specText);
    if (resolution != null) badges.add(resolution);
    if (_has(structured, r'hdr10(?:\+|plus)') ||
        _has(specText, r'hdr10(?:\+|plus)')) {
      badges.add('HDR10+');
    } else if (_has(structured, r'hdr(?:10)?(?!\+|plus)') ||
        _has(specText, r'hdr(?:10)?(?!\+|plus)')) {
      badges.add('HDR');
    }
    if (_has(structured, r'dolby[ ._-]*vision|dovi|dv') ||
        _has(specText, r'dolby[ ._-]*vision|dovi|dv')) {
      badges.add('DV');
    }
    if (_has(structured, r'10[ ._-]*bit') || _has(specText, r'10[ ._-]*bit')) {
      badges.add('10-bit');
    }
    if (_has(structured, r'x26[45]|h[ ._-]*26[45]|hevc|avc') ||
        _has(specText, r'x26[45]|h[ ._-]*26[45]|hevc|avc')) {
      final codecSource = _has(structured, r'x26[45]|h[ ._-]*26[45]|hevc|avc')
          ? structured
          : specText;
      final hevc = _has(codecSource, r'x265|h[ ._-]*265|hevc');
      badges.add(hevc ? 'H.265' : 'H.264');
    }
    if (_has(structured, r'atmos') || _has(specText, r'atmos')) {
      badges.add('Atmos');
    }
    if (_hasAudioChannels(structured, r'7[ ._]1') ||
        _hasAudioChannels(specText, r'7[ ._]1')) {
      badges.add('7.1');
    } else if (_hasAudioChannels(structured, r'5[ ._]1') ||
        _hasAudioChannels(specText, r'5[ ._]1')) {
      badges.add('5.1');
    }
    final isAudioOnly =
        spec.quality == null &&
        (_has(spec.label ?? '', r'dub[ ._-]*audio|audio[ ._-]*only') ||
            fileName.toLowerCase().endsWith('.mka'));
    if (isAudioOnly) {
      badges.add('Audio');
    }
    if (_has(structured, _persianSub) || _has(specText, _persianSub)) {
      badges.add('Persian Sub');
    }
    final isHardSub =
        _has(structured, _hardSub) || _has(specText, _hardSub);
    final isSoftSub =
        _has(structured, _softSub) || _has(specText, _softSub);
    if (isHardSub) badges.add('HardSub');
    if (isSoftSub) badges.add('SoftSub');
    if (_has(structured, _genericCc) || _has(specText, _genericCc)) {
      badges.add('CC');
    }
    // Persian-dubbed releases ("Farsi.Dubbed", "DUBLE", "Dub", "دوبله"); whole
    // tokens only, so "Dubai" is not a dub.
    if (!isAudioOnly &&
        (_has(structured, _dubbed) || _has(specText, _dubbed))) {
      badges.add('Dubbed');
    }
    // Only trust explicit structured provider labels for Original so a movie
    // titled "The Original" does not gain a bogus badge.
    if (!isAudioOnly && _has(spec.label ?? '', r'original')) {
      badges.add('Original');
    }
    if (fast || metadata['Speed']?.trim().toLowerCase() == 'fast') {
      badges.add('Fast');
    }
  }
  final name = metadata['Site'] != null && metadata['Site']!.isNotEmpty
      ? metadata['Site']!
      : torrent
      ? group ?? torrentName
      : group == null ||
            _resolution(group) != null ||
            _has(
              group,
              r'hevc|avc|hdr|dovi|web|dl|bluray|x26[45]|hd|dts|aac|atmos',
            )
      ? providerName
      : group;
  return StreamDisplay(
    badges: badges,
    name: name,
    fileName: fileName,
    release: torrent && (spec.fileHint?.trim().isEmpty ?? true),
    seeders: int.tryParse(metadata['Seeders'] ?? ''),
  );
}

/// Percent-decodes [text]; text that is not valid percent-encoding (a bare
/// '%' as in "Movie 100% Uncut") is already plain, so it is kept as is.
String _decoded(String text) {
  try {
    return Uri.decodeComponent(text);
  } on ArgumentError {
    return text;
  } on FormatException {
    return text;
  }
}

/// The magnet's `dn` (display name), decoded safely; null when absent.
String? _magnetName(Uri uri) {
  for (final pair in uri.query.split('&')) {
    if (pair.startsWith('dn=')) {
      return _decoded(pair.substring(3).replaceAll('+', ' '));
    }
  }
  return null;
}

String streamFileName(SourceSpec spec) {
  final hint = spec.fileHint?.trim();
  if (hint != null && hint.isNotEmpty) {
    return _decoded(hint.split('?').first.split('/').last);
  }
  if (spec.kind == SourceKind.torrentMagnet ||
      spec.kind == SourceKind.torrentFile) {
    return spec.label?.split('\n').firstOrNull ?? _magnetName(spec.uri) ?? '';
  }
  return _decoded(spec.uri.path.split('/').last);
}

String? _resolution(String text) {
  if (_has(text, r'2160p|4k|uhd')) return '4K';
  if (_has(text, r'1080p')) return '1080p';
  if (_has(text, r'720p')) return '720p';
  if (_has(text, r'480p')) return '480p';
  return null;
}

const _dubbed = r'dubbed|dubbing|duble|dub|دوبله';
const _hardSub = r'hard[ ._-]*sub(?:bed|s|title[ds]?)?|هارد[‌ ]?ساب';
const _softSub =
    r'soft[ ._-]*sub(?:bed|s|title[ds]?)?|سافت[‌ ]?ساب|زیرنویس[‌ ]?چسبیده';
const _genericCc = r'subs?|subtitles?|cc|closed[ ._-]*captions?';
const _persianSub =
    r'(?:persian|farsi|fa)[ ._-]*(?:(?:soft|hard)[ ._-]*)?subs?(?:titles?)?|زیرنویس[ ._-]*فارسی';

bool _has(String text, String pattern) => RegExp(
  '(^|[^a-z0-9])(?:$pattern)(?=[^a-z0-9]|\$)',
  caseSensitive: false,
).hasMatch(text);

bool _hasAudioChannels(String text, String pattern) => RegExp(
  '(^|[^0-9])(?:$pattern)(?=[^0-9]|\$)',
  caseSensitive: false,
).hasMatch(text);

/// The stream "Play best" starts: highest resolution (4K > 1080p > 720p >
/// other), then most seeders, then biggest size. A stream with 0 known
/// seeders is skipped while another has some. Null for an empty list.
SourceSpec? bestStream(List<SourceSpec> streams, {String providerName = ''}) {
  if (streams.isEmpty) return null;
  int? seeders(SourceSpec s) =>
      parseStreamDisplay(s, providerName: providerName).seeders;
  final anySeeded = streams.any((s) => (seeders(s) ?? 0) > 0);
  final candidates = anySeeded
      ? streams.where((s) => seeders(s) != 0).toList()
      : streams;
  int resolution(SourceSpec s) {
    final badges = parseStreamDisplay(s, providerName: providerName).badges;
    if (badges.contains('4K')) return 3;
    if (badges.contains('1080p')) return 2;
    return badges.contains('720p') ? 1 : 0;
  }

  // sort is not stable on ties: the index keeps the provider's order.
  final ranked = candidates.indexed.toList()
    ..sort((a, b) {
      final byResolution = resolution(b.$2).compareTo(resolution(a.$2));
      if (byResolution != 0) return byResolution;
      final bySeeders = (seeders(b.$2) ?? 0).compareTo(seeders(a.$2) ?? 0);
      if (bySeeders != 0) return bySeeders;
      final bySize = (b.$2.expectedBytes ?? 0).compareTo(
        a.$2.expectedBytes ?? 0,
      );
      return bySize != 0 ? bySize : a.$1.compareTo(b.$1);
    });
  return ranked.first.$2;
}
