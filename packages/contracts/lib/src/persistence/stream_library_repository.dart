/// One stream the app has opened and may still hold bytes of, for the Downloads page.
/// Provided by `packages/persistence`.
class StreamLibraryEntry {
  StreamLibraryEntry({
    required this.cacheKey,
    required this.mediaId,
    required this.title,
    this.season,
    this.episode,
    this.artworkUrl,
    this.providerId,
    this.providerName,
    this.streamLabel,
    required this.sourceKey,
    required this.updatedAt,
  }) : assert(updatedAt.isUtc, 'updatedAt must be stored as UTC — convert at the edge');

  /// Stable id of the stream (see `SourceSpec.cacheKey`; the source key for streams without one).
  final String cacheKey;
  final String mediaId;
  final String title;
  final int? season;
  final int? episode;
  final String? artworkUrl;
  final String? providerId;
  final String? providerName;

  /// File name or quality label of the stream.
  final String? streamLabel;

  /// The transport's key for the cached bytes (`deriveSourceKey`).
  final String sourceKey;
  final DateTime updatedAt;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is StreamLibraryEntry &&
          other.cacheKey == cacheKey &&
          other.mediaId == mediaId &&
          other.title == title &&
          other.season == season &&
          other.episode == episode &&
          other.artworkUrl == artworkUrl &&
          other.providerId == providerId &&
          other.providerName == providerName &&
          other.streamLabel == streamLabel &&
          other.sourceKey == sourceKey &&
          other.updatedAt == updatedAt);

  @override
  int get hashCode => Object.hash(
    cacheKey,
    mediaId,
    title,
    season,
    episode,
    artworkUrl,
    providerId,
    providerName,
    streamLabel,
    sourceKey,
    updatedAt,
  );
}

/// Provided by `packages/persistence`.
abstract interface class StreamLibraryRepository {
  /// Inserts or replaces the row with the same [StreamLibraryEntry.cacheKey].
  Future<void> upsert(StreamLibraryEntry entry);

  /// Newest first.
  Future<List<StreamLibraryEntry>> all();

  /// Removes the row with [cacheKey]; unknown keys are ignored.
  Future<void> delete(String cacheKey);
}
