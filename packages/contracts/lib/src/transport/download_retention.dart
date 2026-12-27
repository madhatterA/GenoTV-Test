/// How long completed kept downloads remain on disk before automatic cleanup.
enum DownloadRetention {
  days3('3 days', Duration(days: 3)),
  days7('7 days', Duration(days: 7)),
  days14('14 days', Duration(days: 14)),
  days30('30 days', Duration(days: 30)),
  indefinite('Indefinite', null);

  const DownloadRetention(this.settingValue, this.duration);

  /// Stable string stored in `downloads.retention`.
  final String settingValue;

  /// Null means never auto-delete completed downloads.
  final Duration? duration;

  /// Default retention period for completed downloads.
  static const DownloadRetention defaultRetention = DownloadRetention.days7;

  /// Maps a persisted setting string to its [DownloadRetention] value,
  /// defaulting to [days7] when unrecognized.
  static DownloadRetention fromSetting(String? raw) {
    final normalized = raw?.trim();
    for (final value in values) {
      if (value.settingValue == normalized) return value;
    }
    return defaultRetention;
  }

  /// Whether a completed download saved at [completedAt] is older than this
  /// retention period relative to [now]. Always false for [indefinite].
  bool isExpired(DateTime completedAt, {DateTime? now}) {
    final maxAge = duration;
    if (maxAge == null) return false;
    final reference = (now ?? DateTime.now().toUtc()).toUtc();
    return completedAt.toUtc().isBefore(reference.subtract(maxAge));
  }
}
