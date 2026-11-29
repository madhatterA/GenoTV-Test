import 'package:contracts/contracts.dart';

/// `<provider id>|<mediaId>|<season>x<episode or ->|<file name or quality label>`: the same stream of the same
/// title on the same provider, whatever signed URL the provider hands out this time. Torrents and local
/// sources keep their own stable keys.
SourceSpec withStreamCacheKey(SourceSpec spec, String providerId, MediaItem media) {
  if (spec.kind != SourceKind.httpUrl) return spec;
  final season = media.seasonNumber ?? spec.seasonNumber;
  final episode = media.episodeNumber ?? spec.episodeNumber;
  final stream = spec.fileHint ?? spec.quality ?? spec.label ?? spec.uri.pathSegments.lastOrNull ?? '';
  return spec.withCacheKey('$providerId|${media.id}|${season ?? '-'}x${episode ?? '-'}|$stream');
}
