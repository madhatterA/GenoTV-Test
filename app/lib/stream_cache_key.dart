import 'package:contracts/contracts.dart';

String _cleanPart(String? value) =>
    (value ?? '').trim().replaceAll('|', '_');

/// `<provider id>|<mediaId>|<season>x<episode or ->|<variant>|<mirror>[|<size>]`:
/// identifies the same stream/mirror of a title across rotating signed URLs
/// (query parameters are excluded), while keeping distinct mirrors, filenames,
/// encodes, and file sizes separate so switching mirrors does not collide on
/// one partial download. Torrents and local sources keep their own stable keys.
SourceSpec withStreamCacheKey(SourceSpec spec, String providerId, MediaItem media) {
  if (spec.kind != SourceKind.httpUrl) return spec;
  final season = media.seasonNumber ?? spec.seasonNumber;
  final episode = media.episodeNumber ?? spec.episodeNumber;
  final variant = _cleanPart(
    spec.fileHint ?? spec.quality ?? spec.label ?? spec.uri.pathSegments.lastOrNull,
  );
  final host = _cleanPart(spec.uri.host.toLowerCase());
  final fileSegment = _cleanPart(
    spec.uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull,
  );
  final mirror = [
    if (host.isNotEmpty) host,
    if (fileSegment.isNotEmpty && fileSegment != variant) fileSegment,
  ].join('/');
  final size = spec.expectedBytes;
  final parts = <String>[
    providerId,
    media.id,
    '${season ?? '-'}x${episode ?? '-'}',
    variant,
    if (mirror.isNotEmpty) mirror,
    if (size != null && size > 0) '${size}b',
  ];
  return spec.withCacheKey(parts.join('|'));
}
