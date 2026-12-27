import 'package:contracts/contracts.dart';
import 'package:core/core.dart' show RequestCancelToken;
import 'package:flutter/foundation.dart';

import '../models/ui_media.dart';

enum TitleKind { movie, tv }

enum TitleBase { discover, person, search, trending }

enum TitlePersonRole { cast, crew }

enum TitleSort { popularity, rating, releaseDate, title }

@immutable
class TitleQuery {
  TitleQuery({
    required this.kind,
    this.base = TitleBase.discover,
    this.personId,
    this.personRole = TitlePersonRole.cast,
    String searchText = '',
    List<int> genreIds = const [],
    List<int> keywordIds = const [],
    String? keywordName,
    String? countryCode,
    List<String> countryCodes = const [],
    this.yearFrom,
    this.yearTo,
    String? contentClass,
    this.isReleased,
    String? tag,
    this.minImdb,
    this.sort = TitleSort.popularity,
    this.typeahead = false,
    this.enableContentFilters = false,
    this.cancelToken,
  }) : searchText = searchText.trim(),
       genreIds = List.unmodifiable(genreIds.toSet().toList()..sort()),
       keywordIds = List.unmodifiable(keywordIds.toSet().toList()..sort()),
       keywordName = keywordName?.trim().toLowerCase(),
       countryCodes = List.unmodifiable(
         {
           if (countryCode != null && countryCode.trim().isNotEmpty)
             countryCode.trim().toUpperCase(),
           for (final code in countryCodes)
             if (code.trim().isNotEmpty) code.trim().toUpperCase(),
         }.toList()..sort(),
       ),
       contentClass = contentClass == null || contentClass.trim().isEmpty
           ? null
           : contentClass.trim(),
       tag = tag == null || tag.trim().isEmpty
           ? null
           : tag.trim().toLowerCase() {
    if (base == TitleBase.person && (personId == null || personId! <= 0)) {
      throw ArgumentError('Person id must be positive');
    }
    if (base == TitleBase.search && this.searchText.isEmpty) {
      throw ArgumentError('Search text must not be empty');
    }
    if ([...genreIds, ...keywordIds].any((id) => id <= 0)) {
      throw ArgumentError('Genre ids must be positive');
    }
    if (this.keywordName != null && this.keywordName!.isEmpty) {
      throw ArgumentError('Keyword name must not be empty');
    }
    if (this.countryCodes.any(
      (code) => !RegExp(r'^[A-Z]{2}$').hasMatch(code),
    )) {
      throw ArgumentError('Country must be an ISO two-letter code');
    }
    if (minImdb != null && (minImdb! < 0 || minImdb! > 10)) {
      throw ArgumentError('minImdb must be between 0 and 10');
    }
    final current = DateTime.now().year;
    if ((yearFrom != null && (yearFrom! < 1900 || yearFrom! > current)) ||
        (yearTo != null && (yearTo! < 1900 || yearTo! > current)) ||
        (yearFrom != null && yearTo != null && yearFrom! > yearTo!)) {
      throw ArgumentError('Invalid year range');
    }
  }
  final TitleKind kind;
  final TitleBase base;
  final int? personId;
  final TitlePersonRole personRole;
  final String searchText;
  final List<int> genreIds;
  final List<int> keywordIds;
  final String? keywordName;
  final List<String> countryCodes;

  /// Convenience getter returning the single selected country code, or `null`
  /// when zero or multiple countries are selected.
  String? get countryCode => countryCodes.length == 1 ? countryCodes.first : null;
  final int? yearFrom, yearTo;

  /// Optional Discover content_class filter (`short_film`, `reality_talk_news`).
  final String? contentClass;

  /// Optional Discover release-state filter (`false` = Upcoming).
  final bool? isReleased;

  /// Optional preserved title tag filter (`biography`, `sport`, `musical`, ...).
  final String? tag;

  /// Optional minimum IMDb rating filter (`0..10`), forwarded to GenoMeta `/api/discover`.
  final double? minImdb;
  final TitleSort sort;

  /// Typeahead queries use the fast instant budget; explicit submissions and
  /// filtered/paged grid queries use the full search budget. Excluded from
  /// [==] and [hashCode] so chip switches can reuse the initial page.
  final bool typeahead;

  /// Enables optional Discover content chips (`Shorts`, `Upcoming`,
  /// `Reality / Talk / Docs`) in [FilterBar]. Excluded from [==] and
  /// [hashCode] so query equality stays purely semantic.
  final bool enableContentFilters;

  /// Cooperative cancellation handle for superseding in-flight requests.
  final RequestCancelToken? cancelToken;

  TitleQuery copyWith({
    TitleKind? kind,
    TitleBase? base,
    int? personId,
    TitlePersonRole? personRole,
    String? searchText,
    List<int>? genreIds,
    List<int>? keywordIds,
    String? keywordName,
    String? countryCode,
    List<String>? countryCodes,
    int? yearFrom,
    int? yearTo,
    String? contentClass,
    bool? isReleased,
    String? tag,
    double? minImdb,
    TitleSort? sort,
    bool? typeahead,
    bool? enableContentFilters,
    RequestCancelToken? cancelToken,
    bool clearCountry = false,
    bool clearKeywordName = false,
    bool clearYears = false,
    bool clearContentClass = false,
    bool clearIsReleased = false,
    bool clearTag = false,
    bool clearMinImdb = false,
  }) => TitleQuery(
    kind: kind ?? this.kind,
    base: base ?? this.base,
    personId: personId ?? this.personId,
    personRole: personRole ?? this.personRole,
    searchText: searchText ?? this.searchText,
    genreIds: genreIds ?? this.genreIds,
    keywordIds: keywordIds ?? this.keywordIds,
    keywordName: clearKeywordName ? null : keywordName ?? this.keywordName,
    countryCodes: clearCountry
        ? const []
        : countryCodes ??
              (countryCode != null
                  ? (countryCode.trim().isEmpty
                        ? const []
                        : [countryCode.trim().toUpperCase()])
                  : this.countryCodes),
    yearFrom: clearYears ? null : yearFrom ?? this.yearFrom,
    yearTo: clearYears ? null : yearTo ?? this.yearTo,
    contentClass: clearContentClass ? null : contentClass ?? this.contentClass,
    isReleased: clearIsReleased ? null : isReleased ?? this.isReleased,
    tag: clearTag ? null : tag ?? this.tag,
    minImdb: clearMinImdb ? null : minImdb ?? this.minImdb,
    sort: sort ?? this.sort,
    typeahead: typeahead ?? false,
    enableContentFilters: enableContentFilters ?? this.enableContentFilters,
    cancelToken: cancelToken,
  );
  @override
  bool operator ==(Object other) =>
      other is TitleQuery &&
      kind == other.kind &&
      base == other.base &&
      personId == other.personId &&
      personRole == other.personRole &&
      searchText == other.searchText &&
      listEquals(genreIds, other.genreIds) &&
      listEquals(keywordIds, other.keywordIds) &&
      keywordName == other.keywordName &&
      listEquals(countryCodes, other.countryCodes) &&
      yearFrom == other.yearFrom &&
      yearTo == other.yearTo &&
      contentClass == other.contentClass &&
      isReleased == other.isReleased &&
      tag == other.tag &&
      minImdb == other.minImdb &&
      sort == other.sort;
  @override
  int get hashCode => Object.hash(
    kind,
    base,
    personId,
    personRole,
    searchText,
    Object.hashAll(genreIds),
    Object.hashAll(keywordIds),
    keywordName,
    Object.hashAll(countryCodes),
    yearFrom,
    yearTo,
    contentClass,
    isReleased,
    tag,
    minImdb,
    sort,
  );
}

@immutable
class TitleFilterOption<T> {
  const TitleFilterOption(this.value, this.label);
  final T value;
  final String label;
}

@immutable
class TitleMetadata {
  TitleMetadata({
    this.popularity = 0,
    this.rating = 0,
    this.voteCount = 0,
    this.releaseDate,
    this.contentClass,
    this.backdropUrl,
    List<int> genreIds = const [],
    List<String> countryCodes = const [],
  }) : genreIds = List.unmodifiable(genreIds),
       countryCodes = List.unmodifiable(countryCodes);
  final double popularity, rating;
  final int voteCount;
  final DateTime? releaseDate;
  final String? contentClass;
  final String? backdropUrl;
  final List<int> genreIds;
  final List<String> countryCodes;
}

class TitlePage {
  TitlePage({
    required List<MediaItem> items,
    this.nextPage,
    Map<String, TitleMetadata> metadata = const {},
    List<UiPerson> people = const [],
  }) : items = List.unmodifiable(items),
       metadata = Map.unmodifiable(metadata),
       people = List.unmodifiable(people);
  final List<MediaItem> items;
  final int? nextPage;
  final Map<String, TitleMetadata> metadata;
  final List<UiPerson> people;
}

typedef TitlePageSource = Future<TitlePage> Function(
  TitleQuery query,
  int page,
);
List<MediaItem> sortTitles(
  List<MediaItem> items,
  TitleQuery query,
  Map<String, TitleMetadata> metadata,
) {
  final result = List<MediaItem>.of(items);
  final positions = {
    for (var index = 0; index < items.length; index++) items[index].id: index,
  };
  result.sort((a, b) {
    final ma = metadata[a.id], mb = metadata[b.id];
    final comparison = switch (query.sort) {
      TitleSort.title => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
      TitleSort.popularity => () {
        final pa = ma?.popularity ?? 0, pb = mb?.popularity ?? 0;
        final aMissing = pa <= 0 ? 1 : 0, bMissing = pb <= 0 ? 1 : 0;
        if (aMissing != bMissing) return aMissing.compareTo(bMissing);
        return pb.compareTo(pa);
      }(),
      TitleSort.rating => () {
        final ra = ma?.rating ?? 0, rb = mb?.rating ?? 0;
        final aUnrated = ra <= 0 ? 1 : 0, bUnrated = rb <= 0 ? 1 : 0;
        if (aUnrated != bUnrated) return aUnrated.compareTo(bUnrated);
        final score = rb.compareTo(ra);
        return score != 0
            ? score
            : (mb?.voteCount ?? 0).compareTo(ma?.voteCount ?? 0);
      }(),
      TitleSort.releaseDate =>
        (mb?.releaseDate?.millisecondsSinceEpoch ?? 0).compareTo(
          ma?.releaseDate?.millisecondsSinceEpoch ?? 0,
        ),
    };
    return comparison != 0
        ? comparison
        : positions[a.id]!.compareTo(positions[b.id]!);
  });
  return result;
}
