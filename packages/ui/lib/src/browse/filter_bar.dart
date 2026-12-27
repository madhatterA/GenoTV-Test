import '../l10n/genre_labels.dart';
import '../l10n_gen/app_strings.dart';

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../components/app_chip.dart';
import '../focus/line_end_stop.dart';
import '../navigation/page_entry_focus.dart';
import '../platform/adaptive_behavior.dart';
import '../platform/form_factor.dart';
import '../theme/rivulet_tokens.dart';
import 'choice_dialog.dart';
import 'filter_panel.dart';
import 'title_query.dart';

/// The compact filter and sort bar of the paged grids (DESIGN_SPEC §8.2): a
/// single left-aligned, horizontally scrolling row of [AppChip]s starting with
/// the `Filters` trigger (with active count badge), followed by up to
/// [maxBarGenres] quick-pick genre chips, a `Clear` chip while any filter is
/// active, and the compact sort chip. Full filters (years, countries, all
/// genres, minimum IMDb rating, content filters, and sort) live in
/// [FilterPanel]. Quick-pick/clear/sort chips are keyed `filter-chip-<i>` in
/// order; the Filters trigger is keyed `filter-panel-trigger`.
class FilterBar extends StatefulWidget {
  const FilterBar({
    required this.query,
    required this.onChanged,
    this.genres = const [],
    this.countries = const [],
    this.showContentFilters = false,
    this.primary = false,
    this.autofocus = false,
    super.key,
  });
  static const int maxBarGenres = 5;

  final TitleQuery query;
  final ValueChanged<TitleQuery> onChanged;
  final List<TitleFilterOption<int>> genres;
  final List<TitleFilterOption<String>> countries;

  /// Controls whether optional non-feature Discover filters (`Shorts`,
  /// `Upcoming`, `Reality / Talk / Docs`) are shown inside [FilterPanel].
  /// Content filters are never rendered directly in the top bar.
  final bool showContentFilters;

  /// Registers the first chip as the page's primary focus element (TV,
  /// DESIGN_SPEC §8.2: the bar is the first focus row).
  final bool primary;

  /// Takes focus on mount (TV lands on the first chip).
  final bool autofocus;

  @override
  State<FilterBar> createState() => _FilterBarState();
}

class _FilterBarState extends State<FilterBar> {
  late final FocusNode _first = FocusNode(debugLabel: 'filter-first');
  PageEntry? _entry;

  TitleQuery get query => widget.query;
  ValueChanged<TitleQuery> get onChanged => widget.onChanged;
  List<TitleFilterOption<int>> get genres => widget.genres;
  List<TitleFilterOption<String>> get countries => widget.countries;

  @override
  void initState() {
    super.initState();
    if (widget.primary) _entry = PageEntryFocus.register(context, _first);
  }

  @override
  void dispose() {
    _entry?.release(_first);
    _first.dispose();
    super.dispose();
  }

  String _sortLabel(AppStrings s, TitleSort sort) => switch (sort) {
    TitleSort.popularity when query.base == TitleBase.trending =>
      query.kind == TitleKind.movie
          ? s.home_trendingMovies
          : s.home_trendingShows,
    TitleSort.popularity => s.sort_popularity,
    TitleSort.rating => s.sort_rating,
    TitleSort.releaseDate => s.sort_releaseDate,
    TitleSort.title => s.sort_titleAz,
  };

  Future<void> _openFilterPanel(BuildContext context) async {
    final updated = await showFilterPanel(
      context,
      query: query,
      genres: genres,
      countries: countries,
      showContentFilters:
          widget.showContentFilters ||
          query.enableContentFilters ||
          query.contentClass != null ||
          query.isReleased != null,
    );
    if (updated != null) onChanged(updated);
  }

  int _activeFilterCount(TitleQuery q) =>
      q.genreIds.length +
      q.countryCodes.length +
      (q.yearFrom != null ? 1 : 0) +
      (q.contentClass != null ? 1 : 0) +
      (q.isReleased != null ? 1 : 0) +
      (q.tag != null ? 1 : 0) +
      (q.minImdb != null ? 1 : 0);

  Future<void> _pickSort(BuildContext context) async {
    final picked = await showChoiceDialog<TitleSort>(
      context,
      title: AppStrings.of(context).filter_sort,
      current: query.sort,
      options: [
        for (final e in TitleSort.values)
          (value: e, label: _sortLabel(AppStrings.of(context), e)),
      ],
    );
    if (picked != null) onChanged(query.copyWith(sort: picked));
  }

  @override
  Widget build(BuildContext context) {
    final q = query;
    final formFactor = AdaptiveBehavior.formFactorOf(context);
    final strings = AppStrings.of(context);
    final topGenres = genres.take(FilterBar.maxBarGenres);
    final chips = <AppChip Function(Key key)>[
      for (final o in topGenres)
        (key) => AppChip(
          key: key,
          label: genreLabel(context, o.label, id: o.value),
          selected: q.genreIds.contains(o.value),
          onActivate: () => onChanged(
            q.copyWith(
              genreIds: q.genreIds.contains(o.value)
                  ? q.genreIds.where((id) => id != o.value).toList()
                  : [...q.genreIds, o.value],
            ),
          ),
        ),
      if (q.genreIds.isNotEmpty ||
          q.countryCodes.isNotEmpty ||
          q.yearFrom != null ||
          q.contentClass != null ||
          q.isReleased != null ||
          q.tag != null ||
          q.minImdb != null)
        (key) => AppChip(
          key: key,
          icon: PhosphorIconsRegular.x,
          label: strings.common_clear,
          onActivate: () => onChanged(
            q.copyWith(
              genreIds: [],
              clearCountry: true,
              clearYears: true,
              clearContentClass: true,
              clearIsReleased: true,
              clearTag: true,
              clearMinImdb: true,
            ),
          ),
        ),
      (key) => AppChip(
        key: key,
        icon: PhosphorIconsRegular.sortAscending,
        label: strings.filter_sortBy(_sortLabel(strings, q.sort)),
        onActivate: () => _pickSort(context),
      ),
    ];
    final activeCount = _activeFilterCount(q);
    // The ring and hover growth of a chip sit outside its box.
    const room = RivuletSpacing.s4;
    final chipHeight = formFactor == FormFactor.tv ? 44.0 : 36.0;
    final height =
        math.max(chipHeight, AdaptiveBehavior.hitTargetOf(context)) + 2 * room;
    return SizedBox(
      width: double.infinity,
      height: height,
      // Keep the bar flowing strictly from the left edge in every locale
      // (including RTL/Farsi); Persian text inside AppChip still shapes RTL.
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Align(
          alignment: Alignment.centerLeft,
          // Every chip is built so directional focus can reach the far end.
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: EdgeInsets.symmetric(
              horizontal: RivuletSpacing.gutterOf(context),
              vertical: room,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.start,
              textDirection: TextDirection.ltr,
              children: [
                AppChip(
                  key: const ValueKey<String>('filter-panel-trigger'),
                  focusNode: _first,
                  autofocus: widget.autofocus,
                  icon: PhosphorIconsRegular.slidersHorizontal,
                  label: activeCount > 0
                      ? strings.filter_filtersCount(activeCount)
                      : strings.filter_filters,
                  selected: activeCount > 0,
                  onActivate: () => _openFilterPanel(context),
                ),
                for (var i = 0; i < chips.length; i++) ...[
                  const SizedBox(width: RivuletSpacing.s8),
                  LineEndStop(
                    active: i == chips.length - 1,
                    child: chips[i](ValueKey<String>('filter-chip-$i')),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
