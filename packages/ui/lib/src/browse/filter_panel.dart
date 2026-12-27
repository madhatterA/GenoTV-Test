import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../components/app_button.dart';
import '../components/app_chip.dart';
import '../components/app_dialog.dart';
import '../l10n/app_text.dart';
import '../l10n/formatters.dart';
import '../l10n/genre_labels.dart';
import '../l10n_gen/app_strings.dart';
import '../theme/rivulet_tokens.dart';
import 'choice_dialog.dart';
import 'title_query.dart';
import 'year_picker.dart';

const _decadePresets = <({String labelKey, int from, int to})>[
  (labelKey: '2020s', from: 2020, to: 2026),
  (labelKey: '2010s', from: 2010, to: 2019),
  (labelKey: '2000s', from: 2000, to: 2009),
  (labelKey: '1990s', from: 1990, to: 1999),
  (labelKey: 'classic', from: 1900, to: 1989),
];

const _minImdbOptions = <double?>[null, 6.0, 7.0, 7.5, 8.0];

/// Opens the combined multi-filter and sort dialog returning the updated
/// [TitleQuery]. Dismissing the dialog (Back, Escape, or barrier tap) also
/// returns the edited query whenever it differs from [query], so changes
/// auto-apply without scrolling down to tap Apply.
Future<TitleQuery?> showFilterPanel(
  BuildContext context, {
  required TitleQuery query,
  List<TitleFilterOption<int>> genres = const [],
  List<TitleFilterOption<String>> countries = const [],
  bool showContentFilters = false,
}) async {
  var draft = query;
  final applied = await showAppDialog<TitleQuery>(
    context: context,
    builder: (dialogContext) => FilterPanel(
      query: query,
      genres: genres,
      countries: countries,
      showContentFilters: showContentFilters,
      onChanged: (updated) => draft = updated,
      onApply: (updated) => Navigator.of(dialogContext).pop(updated),
    ),
  );
  if (applied != null) return applied;
  return draft != query ? draft : null;
}

/// Combined multi-filter and sort panel (`#29`): simultaneous multi-genre,
/// decade presets + custom year range, country, minimum IMDb rating, content
/// filters, and sort selection.
class FilterPanel extends StatefulWidget {
  const FilterPanel({
    required this.query,
    required this.onApply,
    this.onChanged,
    this.genres = const [],
    this.countries = const [],
    this.showContentFilters = false,
    super.key,
  });

  final TitleQuery query;
  final ValueChanged<TitleQuery> onApply;
  final ValueChanged<TitleQuery>? onChanged;
  final List<TitleFilterOption<int>> genres;
  final List<TitleFilterOption<String>> countries;
  final bool showContentFilters;

  @override
  State<FilterPanel> createState() => _FilterPanelState();
}

class _FilterPanelState extends State<FilterPanel> {
  late TitleQuery _draft = widget.query;

  void _updateDraft(TitleQuery next) {
    setState(() => _draft = next);
    widget.onChanged?.call(next);
  }

  String _sortLabel(AppStrings s, TitleSort sort) => switch (sort) {
    TitleSort.popularity => s.sort_popularity,
    TitleSort.rating => s.sort_rating,
    TitleSort.releaseDate => s.sort_releaseDate,
    TitleSort.title => s.sort_titleAz,
  };

  void _toggleCountry(String rawCode) {
    final code = rawCode.trim().toUpperCase();
    if (code.isEmpty) return;
    final codes = _draft.countryCodes.contains(code)
        ? _draft.countryCodes.where((c) => c != code).toList()
        : [..._draft.countryCodes, code];
    _updateDraft(_draft.copyWith(countryCodes: codes));
  }

  void _toggleGenre(int id) {
    final ids = _draft.genreIds.contains(id)
        ? _draft.genreIds.where((g) => g != id).toList()
        : [..._draft.genreIds, id];
    _updateDraft(_draft.copyWith(genreIds: ids));
  }

  void _selectDecade(int from, int to) {
    final currentYear = DateTime.now().year;
    final clampedTo = to > currentYear ? currentYear : to;
    final active = _draft.yearFrom == from && _draft.yearTo == clampedTo;
    _updateDraft(
      active
          ? _draft.copyWith(clearYears: true)
          : _draft.copyWith(yearFrom: from, yearTo: clampedTo),
    );
  }

  Future<void> _pickCustomYear(BuildContext context) async {
    final picked = await showYearPicker(
      context,
      from: _draft.yearFrom,
      to: _draft.yearTo,
    );
    if (picked == null || !mounted) return;
    _updateDraft(
      picked.from == null
          ? _draft.copyWith(clearYears: true)
          : _draft.copyWith(yearFrom: picked.from, yearTo: picked.to),
    );
  }

  void _clearAll() {
    _updateDraft(
      _draft.copyWith(
        genreIds: const [],
        clearCountry: true,
        clearYears: true,
        clearContentClass: true,
        clearIsReleased: true,
        clearTag: true,
        clearMinImdb: true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    final tokens = RivuletTokens.of(context);
    final currentYear = DateTime.now().year;
    final hasDecadeMatch = _decadePresets.any(
      (d) =>
          _draft.yearFrom == d.from &&
          _draft.yearTo == (d.to > currentYear ? currentYear : d.to),
    );
    final hasCustomYear = _draft.yearFrom != null && !hasDecadeMatch;
    final customYearLabel = !hasCustomYear
        ? strings.common_anyYear
        : _draft.yearFrom == _draft.yearTo
        ? formatYear(context, _draft.yearFrom!)
        : strings.filter_yearRange(
            formatYear(context, _draft.yearFrom!),
            formatYear(context, _draft.yearTo ?? _draft.yearFrom!),
          );

    Widget sectionHeading(String title) => Padding(
      padding: const EdgeInsets.only(
        top: RivuletSpacing.s12,
        bottom: RivuletSpacing.s8,
      ),
      child: AppText(
        title,
        style: tokens.typeStyles.caption.copyWith(
          color: tokens.colors.textSecondary,
        ),
      ),
    );

    return ChoiceDialogShell(
      title: strings.filter_filters,
      child: FocusTraversalGroup(
        child: SingleChildScrollView(
          key: const ValueKey<String>('filter-panel'),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              sectionHeading(strings.filter_sort),
              Wrap(
                spacing: RivuletSpacing.s8,
                runSpacing: RivuletSpacing.s8,
                children: [
                  for (final sort in TitleSort.values)
                    AppChip(
                      key: ValueKey<String>('filter-panel-sort-${sort.name}'),
                      label: _sortLabel(strings, sort),
                      selected: _draft.sort == sort,
                      onActivate: () =>
                          _updateDraft(_draft.copyWith(sort: sort)),
                    ),
                ],
              ),
              sectionHeading(strings.filter_minImdb),
              Wrap(
                spacing: RivuletSpacing.s8,
                runSpacing: RivuletSpacing.s8,
                children: [
                  for (final rating in _minImdbOptions)
                    AppChip(
                      key: ValueKey<String>(
                        rating == null
                            ? 'filter-panel-imdb-any'
                            : 'filter-panel-imdb-${rating.toStringAsFixed(1)}',
                      ),
                      label: rating == null
                          ? strings.filter_anyRating
                          : '${rating.toStringAsFixed(1)}+',
                      selected: _draft.minImdb == rating,
                      onActivate: () => _updateDraft(
                        rating == null
                            ? _draft.copyWith(clearMinImdb: true)
                            : _draft.copyWith(minImdb: rating),
                      ),
                    ),
                ],
              ),
              sectionHeading(strings.filter_decade),
              Wrap(
                spacing: RivuletSpacing.s8,
                runSpacing: RivuletSpacing.s8,
                children: [
                  for (final d in _decadePresets)
                    AppChip(
                      key: ValueKey<String>('filter-panel-decade-${d.labelKey}'),
                      label: d.labelKey == 'classic'
                          ? strings.filter_decadeClassic
                          : d.labelKey,
                      selected:
                          _draft.yearFrom == d.from &&
                          _draft.yearTo ==
                              (d.to > currentYear ? currentYear : d.to),
                      onActivate: () => _selectDecade(d.from, d.to),
                    ),
                  AppChip(
                    key: const ValueKey<String>('filter-panel-custom-year'),
                    label: customYearLabel,
                    selected: hasCustomYear,
                    onActivate: () => _pickCustomYear(context),
                  ),
                ],
              ),
              if (widget.genres.isNotEmpty) ...[
                sectionHeading(strings.filter_genres),
                Wrap(
                  spacing: RivuletSpacing.s8,
                  runSpacing: RivuletSpacing.s8,
                  children: [
                    for (final g in widget.genres)
                      AppChip(
                        key: ValueKey<String>('filter-panel-genre-${g.value}'),
                        label: genreLabel(context, g.label, id: g.value),
                        selected: _draft.genreIds.contains(g.value),
                        onActivate: () => _toggleGenre(g.value),
                      ),
                  ],
                ),
              ],
              if (widget.countries.isNotEmpty) ...[
                sectionHeading(strings.filter_country),
                Wrap(
                  spacing: RivuletSpacing.s8,
                  runSpacing: RivuletSpacing.s8,
                  children: [
                    AppChip(
                      key: const ValueKey<String>('filter-panel-country-all'),
                      label: strings.filter_allCountries,
                      selected: _draft.countryCodes.isEmpty,
                      onActivate: () => _updateDraft(
                        _draft.copyWith(clearCountry: true),
                      ),
                    ),
                    for (final c in widget.countries)
                      AppChip(
                        key: ValueKey<String>(
                          'filter-panel-country-${c.value.toUpperCase()}',
                        ),
                        label: countryLabel(context, c.value, fallback: c.label),
                        selected: _draft.countryCodes.contains(
                          c.value.trim().toUpperCase(),
                        ),
                        onActivate: () => _toggleCountry(c.value),
                      ),
                  ],
                ),
              ],
              if (widget.showContentFilters ||
                  _draft.enableContentFilters ||
                  _draft.contentClass != null ||
                  _draft.isReleased != null) ...[
                sectionHeading(strings.filter_content),
                Wrap(
                  spacing: RivuletSpacing.s8,
                  runSpacing: RivuletSpacing.s8,
                  children: [
                    AppChip(
                      key: const ValueKey<String>('filter-panel-shorts'),
                      label: strings.filter_shorts,
                      selected: _draft.contentClass == 'short_film',
                      onActivate: () => _updateDraft(
                        _draft.contentClass == 'short_film'
                            ? _draft.copyWith(clearContentClass: true)
                            : _draft.copyWith(contentClass: 'short_film'),
                      ),
                    ),
                    AppChip(
                      key: const ValueKey<String>('filter-panel-upcoming'),
                      label: strings.filter_upcoming,
                      selected: _draft.isReleased == false,
                      onActivate: () => _updateDraft(
                        _draft.isReleased == false
                            ? _draft.copyWith(clearIsReleased: true)
                            : _draft.copyWith(isReleased: false),
                      ),
                    ),
                    AppChip(
                      key: const ValueKey<String>('filter-panel-reality'),
                      label: strings.filter_realityTalkDocs,
                      selected: _draft.contentClass == 'reality_talk_news',
                      onActivate: () => _updateDraft(
                        _draft.contentClass == 'reality_talk_news'
                            ? _draft.copyWith(clearContentClass: true)
                            : _draft.copyWith(
                                contentClass: 'reality_talk_news',
                              ),
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: RivuletSpacing.s16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  AppButton.secondary(
                    key: const ValueKey<String>('filter-panel-clear'),
                    label: strings.filter_clearAll,
                    icon: PhosphorIconsRegular.x,
                    onActivate: _clearAll,
                  ),
                  const SizedBox(width: RivuletSpacing.s12),
                  AppButton.primary(
                    key: const ValueKey<String>('filter-panel-apply'),
                    label: strings.filter_apply,
                    icon: PhosphorIconsRegular.check,
                    onActivate: () => widget.onApply(_draft),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
