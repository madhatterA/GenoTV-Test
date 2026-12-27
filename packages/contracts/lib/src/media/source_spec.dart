/// How to obtain a [MediaItem]'s bytes.
enum SourceKind { httpUrl, torrentMagnet, torrentFile, localFile, hlsUrl }

/// A selectable mirror/edge server for a single resolved [SourceSpec].
class ServerVariant {
  const ServerVariant({
    required this.id,
    required this.label,
    required this.uri,
    this.role,
  });

  /// Stable server identifier (e.g. `'de'`, `'nl'`, `'us'`).
  final String id;

  /// Human-readable server name (e.g. `'Germany Server'`).
  final String label;

  /// URL to resolve or play for this server.
  final Uri uri;

  /// Optional role tag (e.g. `'Primary'`, `'Relay'`).
  final String? role;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ServerVariant &&
          other.id == id &&
          other.label == label &&
          other.uri == uri &&
          other.role == role);

  @override
  int get hashCode => Object.hash(id, label, uri, role);
}

/// A direct subtitle track bundled by a provider for a specific [SourceSpec].
class ProviderSubtitleSpec {
  const ProviderSubtitleSpec({
    required this.id,
    required this.language,
    required this.label,
    required this.uri,
    this.providerId,
    this.aiGenerated = false,
  });

  final String id;

  /// Normalized language code (e.g. `'fa'`, `'en'`).
  final String language;

  /// Display label shown in the player subtitle menu (e.g. `'Persian'`).
  final String label;

  /// Direct subtitle download URI (may require the owning provider's session).
  final Uri uri;

  /// Owning provider ID used to enforce login-gated fetching.
  final String? providerId;

  /// True when the provider marks this track as AI/machine-translated.
  final bool aiGenerated;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ProviderSubtitleSpec &&
          other.id == id &&
          other.language == language &&
          other.label == label &&
          other.uri == uri &&
          other.providerId == providerId &&
          other.aiGenerated == aiGenerated);

  @override
  int get hashCode =>
      Object.hash(id, language, label, uri, providerId, aiGenerated);
}

/// How to obtain the bytes. See `planning/CONTRACTS.md` §1.
class SourceSpec {
  SourceSpec({
    required this.kind,
    required this.uri,
    Map<String, String> headers = const <String, String>{},
    this.fileHint,
    this.expectedBytes,
    this.label,
    this.quality,
    this.seasonNumber,
    this.episodeNumber,
    this.episodeTitle,
    this.cacheKey,
    List<ServerVariant> serverVariants = const <ServerVariant>[],
    List<ProviderSubtitleSpec> providerSubtitles =
        const <ProviderSubtitleSpec>[],
  }) : headers = Map<String, String>.unmodifiable(headers),
       serverVariants = List<ServerVariant>.unmodifiable(serverVariants),
       providerSubtitles =
           List<ProviderSubtitleSpec>.unmodifiable(providerSubtitles);

  final SourceKind kind;
  final Uri uri;

  /// HTTP only.
  final Map<String, String> headers;

  /// Multi-file torrents: which file is the media. Providers may also supply
  /// the known download filename here for display.
  final String? fileHint;

  /// When the caller already knows.
  final int? expectedBytes;

  /// Description shown in the stream list.
  final String? label;

  /// Resolution shown in the stream list, e.g. `1080p`.
  final String? quality;

  /// Requested season for episode-aware torrent file selection.
  final int? seasonNumber;

  /// Requested episode for episode-aware torrent file selection.
  final int? episodeNumber;

  /// Optional episode title used when matching torrent filenames.
  final String? episodeTitle;

  /// Identifies the stream for the cache when the URL changes on every request (signed links). When set,
  /// [deriveSourceKey] uses it instead of the URL.
  final String? cacheKey;

  /// Optional selectable mirror servers for this file (e.g. Germany / Netherlands / US).
  final List<ServerVariant> serverVariants;

  /// Optional direct subtitle tracks provided alongside this media item.
  final List<ProviderSubtitleSpec> providerSubtitles;

  /// This spec with [cacheKey] set.
  SourceSpec withCacheKey(String key) => SourceSpec(
    kind: kind,
    uri: uri,
    headers: headers,
    fileHint: fileHint,
    expectedBytes: expectedBytes,
    label: label,
    quality: quality,
    seasonNumber: seasonNumber,
    episodeNumber: episodeNumber,
    episodeTitle: episodeTitle,
    cacheKey: key,
    serverVariants: serverVariants,
    providerSubtitles: providerSubtitles,
  );

  /// Returns a copy targeting [nextUri] while preserving metadata and subtitles.
  SourceSpec withUri(
    Uri nextUri, {
    Map<String, String>? headers,
    String? cacheKey,
    List<ServerVariant>? serverVariants,
    List<ProviderSubtitleSpec>? providerSubtitles,
  }) => SourceSpec(
    kind: kind,
    uri: nextUri,
    headers: headers ?? this.headers,
    fileHint: fileHint,
    expectedBytes: expectedBytes,
    label: label,
    quality: quality,
    seasonNumber: seasonNumber,
    episodeNumber: episodeNumber,
    episodeTitle: episodeTitle,
    cacheKey: cacheKey ?? this.cacheKey,
    serverVariants: serverVariants ?? this.serverVariants,
    providerSubtitles: providerSubtitles ?? this.providerSubtitles,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is SourceSpec &&
          other.kind == kind &&
          other.uri == uri &&
          other.fileHint == fileHint &&
          other.expectedBytes == expectedBytes &&
          other.label == label &&
          other.quality == quality &&
          other.seasonNumber == seasonNumber &&
          other.episodeNumber == episodeNumber &&
          other.episodeTitle == episodeTitle &&
          other.cacheKey == cacheKey &&
          _mapEquals(other.headers, headers) &&
          _listEquals(other.serverVariants, serverVariants) &&
          _listEquals(other.providerSubtitles, providerSubtitles));

  @override
  int get hashCode => Object.hash(
    kind,
    uri,
    fileHint,
    expectedBytes,
    label,
    quality,
    seasonNumber,
    episodeNumber,
    episodeTitle,
    cacheKey,
    _mapHash(headers),
    Object.hashAll(serverVariants),
    Object.hashAll(providerSubtitles),
  );

  @override
  String toString() => 'SourceSpec($kind, $uri)';
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _mapEquals(Map<String, String> a, Map<String, String> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (final entry in a.entries) {
    if (b[entry.key] != entry.value) return false;
  }
  return true;
}

// Order-independent, unlike Object.hash, since Map iteration order is not
// part of Map equality.
int _mapHash(Map<String, String> map) {
  var hash = 0;
  for (final entry in map.entries) {
    hash ^= Object.hash(entry.key, entry.value);
  }
  return hash;
}
