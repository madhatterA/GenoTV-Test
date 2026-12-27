import 'dart:convert';

import 'package:contracts/contracts.dart';

/// Maps raw `(start, title)` tuples into a sorted, unmodifiable [List<Chapter>].
List<Chapter> mapChapters(
  Iterable<({Duration start, String? title})> chapters,
) {
  final result =
      chapters
          .map(
            (chapter) => Chapter(
              start: chapter.start,
              title: _normalizeTitle(chapter.title),
            ),
          )
          .toList()
        ..sort((a, b) => a.start.compareTo(b.start));
  return List.unmodifiable(result);
}

/// Parses mpv's raw `chapter-list` JSON array (`[{"title": "...", "time": 0.0}, ...]`)
/// into a sorted, unmodifiable [List<Chapter>].
///
/// Malformed JSON, non-list roots, missing/negative/non-finite timestamps, and
/// non-map elements are ignored safely. Empty or whitespace-only titles are
/// normalized to `null`. Duplicate start timestamps are collapsed (preferring a
/// non-null title) so zero-duration duplicate boundaries do not clutter the rail.
List<Chapter> chaptersFromChapterListJson(String raw) {
  if (raw.trim().isEmpty) return const <Chapter>[];
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException {
    return const <Chapter>[];
  }
  if (decoded is! List) return const <Chapter>[];
  final byStart = <Duration, String?>{};
  for (final item in decoded) {
    if (item is! Map) continue;
    final rawTime = item['time'];
    final double? seconds = switch (rawTime) {
      num n => n.toDouble(),
      String s => double.tryParse(s),
      _ => null,
    };
    if (seconds == null || !seconds.isFinite || seconds < 0) continue;
    final start = Duration(
      microseconds: (seconds * Duration.microsecondsPerSecond).round(),
    );
    final title = _normalizeTitle(item['title']?.toString());
    if (!byStart.containsKey(start) || (byStart[start] == null && title != null)) {
      byStart[start] = title;
    }
  }
  return mapChapters([
    for (final entry in byStart.entries)
      (start: entry.key, title: entry.value),
  ]);
}

String? _normalizeTitle(String? title) {
  if (title == null) return null;
  final trimmed = title.trim();
  return trimmed.isEmpty ? null : trimmed;
}
