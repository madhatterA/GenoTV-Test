import '../l10n_gen/app_strings.dart';
import '../components/ambient_background.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:core/core.dart';
import 'package:contracts/contracts.dart';

import '../components/app_chip.dart';
import '../components/app_row.dart';
import '../components/app_text_field.dart';
import '../components/routed_network_image.dart';
import '../components/tinted_surface.dart';
import '../focus/focus_memory.dart';
import '../focus/focusable_action.dart';
import '../focus/focusable_card.dart';
import '../l10n/app_text.dart';
import '../models/ui_media.dart';
import '../navigation/page_entry_focus.dart';
import '../navigation/page_top_inset.dart';
import '../navigation/sidebar.dart';
import '../platform/adaptive_behavior.dart';
import '../platform/form_factor.dart';
import '../states/empty_view.dart';
import '../states/error_view.dart';
import '../states/loading_view.dart';
import '../theme/rivulet_tokens.dart';
import 'search_controller.dart';

/// Keeps recent searches, debounce and keyboard input above the shared paged grid.
import '../browse/filter_bar.dart';
import '../browse/paged_title_grid.dart';
import '../browse/poster_card.dart';
import '../browse/title_query.dart';
import '../browse/media_row.dart';

import 'package:phosphor_flutter/phosphor_flutter.dart';

/// Returns a compact subtle badge label ONLY for non-feature content classes
/// (`short_film`, `tv_special_or_episode`, `compilation_video`), and null for
/// normal feature films/series (Phase 05 S13).
String? searchContentClassBadge(AppStrings strings, String? contentClass) =>
    switch (contentClass?.trim()) {
      'short_film' => strings.search_badgeShort,
      'tv_special_or_episode' => strings.search_badgeSpecial,
      'compilation_video' => strings.search_badgeCompilation,
      _ => null,
    };

class SearchScreen extends StatefulWidget {
  const SearchScreen({
    this.search,
    this.localSearch,
    this.source,
    this.peopleSearch,
    this.genresByKind = const {},
    this.countries = const [],
    this.controller,
    this.debounce = defaultTypeaheadDebounce,
    this.onItemTap,
    this.onPersonTap,
    super.key,
  }) : assert(search != null || source != null);

  static const Duration defaultTypeaheadDebounce =
      RivuletMotion.typeaheadDebounce;

  final LibrarySearchFunction? search;
  final LibraryLocalSearchFunction? localSearch;
  final TitlePageSource? source;
  final Future<List<UiPerson>> Function(
    String query, {
    RequestCancelToken? cancel,
  })?
  peopleSearch;
  final Map<TitleKind, List<TitleFilterOption<int>>> genresByKind;
  final List<TitleFilterOption<String>> countries;
  final LibrarySearchController? controller;
  final Duration debounce;
  final ValueChanged<MediaItem>? onItemTap;
  final ValueChanged<UiPerson>? onPersonTap;

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  late final LibrarySearchController _controller =
      widget.controller ??
      LibrarySearchController(
        search: widget.search ?? _searchPage,
        localSearch: widget.localSearch,
        debounce: widget.debounce,
      );
  late final TextEditingController _textController = TextEditingController(
    text: _controller.query,
  );
  late final FocusNode _fieldNode = FocusNode(debugLabel: 'search-field');
  late final FocusNode _fieldRowNode = FocusNode(
    debugLabel: 'search-field-row',
  );
  late final FocusNode _chipsNode = FocusNode(debugLabel: 'search-chips');
  late final FocusNode _bodyNode = FocusNode(debugLabel: 'search-body');
  late final FocusNode _firstResultNode = FocusNode(
    debugLabel: 'search-first-result',
  );
  late final FocusNode _firstGroupNode = FocusNode(
    debugLabel: 'search-first-group',
  );
  late final FocusNode _firstRecentNode = FocusNode(
    debugLabel: 'search-first-recent',
  );
  final FocusMemory _memory = FocusMemory();
  // Source mode: null = movies and shows together in two groups; a chip
  // narrows them to one kind (a filter over the same results, not a search).
  late TitleKind? _kind = widget.source == null ? TitleKind.movie : null;
  final Map<TitleKind, (TitleQuery, TitlePage)> _firstPages = {};
  List<UiPerson> _people = const <UiPerson>[];
  int _fullRevision = 0;
  bool _syncingText = false;
  bool _focusResultsAfterSubmit = false;

  bool get _grouped => widget.source != null && _kind == null;

  Future<List<MediaItem>> _searchPage(String text) async {
    final clamped = LibrarySearchController.clampQuery(_controller.query);
    final normalized = clamped.toLowerCase();
    final isFull = _controller.activeSearchIsFull;
    final cancel = _controller.activeCancelToken;
    final queries = [
      for (final kind in TitleKind.values)
        TitleQuery(
          kind: kind,
          base: TitleBase.search,
          searchText: clamped,
          typeahead: !isFull,
          cancelToken: cancel,
        ),
    ];
    final peopleFuture = widget.peopleSearch != null
        ? widget.peopleSearch!(clamped, cancel: cancel).catchError(
            (Object error) => const <UiPerson>[],
          )
        : Future<List<UiPerson>>.value(const <UiPerson>[]);
    final pages = await Future.wait([
      for (final query in queries) widget.source!(query, 1),
    ]);
    final searchedPeople = await peopleFuture;
    // A slower, older search must not replace what a newer one stored.
    if (cancel?.isCancelled != true &&
        normalized ==
            LibrarySearchController.normalizeQuery(_controller.query)) {
      _firstPages
        ..clear()
        ..addEntries([
          for (var i = 0; i < queries.length; i++)
            MapEntry(queries[i].kind, (queries[i], pages[i])),
        ]);
      final mergedPeople = <UiPerson>[];
      final seenPeople = <String>{};
      for (final person in <UiPerson>[
        for (final page in pages) ...page.people,
        ...searchedPeople,
      ]) {
        if (seenPeople.add(person.id)) mergedPeople.add(person);
      }
      _people = List<UiPerson>.unmodifiable(mergedPeople);
      if (isFull && !_grouped) {
        _fullRevision++;
      }
    }
    return [for (final page in pages) ...page.items];
  }

  Future<TitlePage> _pageSource(TitleQuery query, int page) async {
    if (widget.source != null) {
      final first = _firstPages[query.kind];
      if (page == 1 && first != null && first.$1 == query) return first.$2;
      return widget.source!(query, page);
    }
    // The existing finite-library callback uses the same grid as the paged catalogue.
    final items = _controller.flatResults
        .where(
          (item) =>
              (query.kind == TitleKind.movie
                  ? item.kind == MediaKind.movie
                  : item.kind == MediaKind.episode) &&
              (query.yearFrom == null ||
                  (item.year != null && item.year! >= query.yearFrom!)) &&
              (query.yearTo == null ||
                  (item.year != null && item.year! <= query.yearTo!)),
        )
        .toList();
    return TitlePage(
      items: items,
      metadata: {
        for (final item in items)
          item.id: TitleMetadata(
            releaseDate: item.year == null ? null : DateTime(item.year!),
          ),
      },
    );
  }

  Widget _grid() => PagedTitleGrid(
    key: const ValueKey('search-results'),
    revision: _fullRevision,
    source: _pageSource,
    initialQuery: TitleQuery(
      kind: _kind ?? TitleKind.movie,
      base: TitleBase.search,
      searchText: LibrarySearchController.clampQuery(_controller.query),
    ),
    title: AppStrings.of(context).common_search,
    showAppBar: false,
    autofocus: false,
    firstFocusNode: _firstResultNode,
    memory: _memory,
    genres: widget.genresByKind[_kind ?? TitleKind.movie] ?? const [],
    countries: widget.countries,
    onItemTap: widget.onItemTap,
    empty: _noResults(),
  );

  Widget _noResults() => EmptyView(
    key: const ValueKey<String>('search-no-results'),
    icon: PhosphorIconsRegular.magnifyingGlass,
    headline: AppStrings.of(context).search_noResults,
    body: AppStrings.of(context).search_noResultsBody,
  );

  PageEntry? _entry;
  bool _visible = true;

  // The shell keeps this page alive while hidden; a search that failed in the
  // meantime would otherwise stay failed (same text typed again fires no
  // onChanged), so coming back on screen retries it.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncPageEntry(AdaptiveBehavior.formFactorOf(context));
    final visible = TickerMode.valuesOf(context).enabled;
    final shown = visible && !_visible;
    _visible = visible;
    if (shown && _controller.status == LibrarySearchStatus.error) {
      _controller.retry();
    }
  }

  @override
  void initState() {
    super.initState();
    _controller.addListener(_changed);
    _textController.addListener(_onTextControllerChanged);
    _entry = PageEntryFocus.register(context, _fieldNode);
    _entry?.typeAhead = _typeAhead;
    if (LibrarySearchController.normalizeQuery(_controller.query).length >= 2 &&
        (_controller.status == LibrarySearchStatus.prompt ||
            _controller.status == LibrarySearchStatus.recents)) {
      _controller.updateQuery(_controller.query);
    }
  }

  void _syncPageEntry(FormFactor formFactor) {
    final wantRecent =
        formFactor == FormFactor.tv &&
        _controller.status == LibrarySearchStatus.recents &&
        _controller.recents.isNotEmpty;
    final target = wantRecent ? _firstRecentNode : _fieldNode;
    if (_entry != null && _entry!.node != target) {
      _entry!.node = target;
    }
  }

  void _onTextControllerChanged() {
    if (_syncingText) return;
    if (_textController.text != _controller.query) {
      _focusResultsAfterSubmit = false;
      _controller.updateQuery(_textController.text);
    }
  }

  /// DESIGN_SPEC §6.5: typing a printable character while focus is elsewhere
  /// moves focus to the field and inserts it.
  void _typeAhead(String character) {
    _fieldNode.requestFocus();
    final text = _textController.text + character;
    _syncingText = true;
    try {
      _textController.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
    } finally {
      _syncingText = false;
    }
    _focusResultsAfterSubmit = false;
    _controller.updateQuery(text);
  }

  void _invalidateFocusScope() {
    final scope =
        _fieldNode.nearestScope ?? FocusManager.instance.primaryFocus?.nearestScope;
    if (scope != null) {
      FocusTraversalGroup.maybeOf(context)?.invalidateScopeData(scope);
    }
  }

  bool _focusFirstFocusable(FocusNode scope, {FocusNode? exclude}) {
    final candidate = scope.traversalDescendants
        .where(
          (n) =>
              n != exclude &&
              n is! FocusScopeNode &&
              n.canRequestFocus &&
              !n.skipTraversal,
        )
        .firstOrNull;
    if (candidate == null) return false;
    candidate.requestFocus();
    _invalidateFocusScope();
    return true;
  }

  bool _focusFirstResult() {
    if (!_grouped) {
      if (_firstResultNode.context != null && _firstResultNode.canRequestFocus) {
        _firstResultNode.requestFocus();
        _invalidateFocusScope();
        return true;
      }
      return _focusFirstFocusable(_bodyNode);
    }
    if (_focusFirstFocusable(_firstGroupNode)) return true;
    return _focusFirstFocusable(_bodyNode);
  }

  bool _focusFirstRecent() {
    if (_firstRecentNode.context != null && _firstRecentNode.canRequestFocus) {
      _firstRecentNode.requestFocus();
      _invalidateFocusScope();
      return true;
    }
    return _focusFirstFocusable(_bodyNode);
  }

  bool _focusDesktopSidebar(FocusNode from) {
    FocusNode? scope = from.enclosingScope;
    while (scope != null) {
      for (final descendant in scope.descendants) {
        final sidebar = descendant.context
            ?.findAncestorStateOfType<DesktopSidebarState>();
        if (sidebar != null) {
          sidebar.focusActive();
          return true;
        }
      }
      scope = scope.parent;
    }
    return false;
  }

  KeyEventResult _onBodyKey(FocusNode node, KeyEvent event) {
    if ((event is KeyDownEvent || event is KeyRepeatEvent) &&
        event.logicalKey == LogicalKeyboardKey.arrowUp &&
        !_fieldRowNode.hasFocus) {
      if (_chipsNode.hasFocus) {
        if (_fieldNode.context != null && _fieldNode.canRequestFocus) {
          _fieldNode.requestFocus();
          _invalidateFocusScope();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }
      final primary = FocusManager.instance.primaryFocus;
      if (primary?.context?.findAncestorWidgetOfExactType<FilterBar>() !=
          null) {
        if (_focusFirstFocusable(_chipsNode)) {
          return KeyEventResult.handled;
        }
        if (_fieldNode.context != null && _fieldNode.canRequestFocus) {
          _fieldNode.requestFocus();
          _invalidateFocusScope();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }
      final wasInBody = _bodyNode.hasFocus;
      _invalidateFocusScope();
      if (primary != null && primary.focusInDirection(TraversalDirection.up)) {
        FocusManager.instance.applyFocusChangesIfNeeded();
        // When stepping up from a right-hand grid/row card, the wider search
        // field can sit closer geometrically than the left-aligned kind chips;
        // stop at the kind chips row first so Up never skips them.
        if (wasInBody &&
            _fieldRowNode.hasFocus &&
            _focusFirstFocusable(_chipsNode)) {
          return KeyEventResult.handled;
        }
        if (wasInBody && _bodyNode.hasFocus) {
          return KeyEventResult.handled;
        }
        if (!_chipsNode.hasFocus && _focusFirstFocusable(_chipsNode)) {
          return KeyEventResult.handled;
        }
        return KeyEventResult.handled;
      }
      if (!_chipsNode.hasFocus && _focusFirstFocusable(_chipsNode)) {
        return KeyEventResult.handled;
      }
      if (_fieldNode.context != null && _fieldNode.canRequestFocus) {
        _fieldNode.requestFocus();
        _invalidateFocusScope();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _onFieldRowKey(FocusNode node, KeyEvent event) {
    final key = event.logicalKey;
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.arrowDown && _fieldRowNode.hasFocus) {
      final primary = FocusManager.instance.primaryFocus;
      if (primary != null &&
          primary.focusInDirection(TraversalDirection.down)) {
        return KeyEventResult.handled;
      }
      if (_focusFirstFocusable(_chipsNode)) return KeyEventResult.handled;
      if (_focusFirstFocusable(_bodyNode)) return KeyEventResult.handled;
      return KeyEventResult.ignored;
    }
    final formFactor = AdaptiveBehavior.formFactorOf(context);
    if (formFactor == FormFactor.tv || event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.escape && _fieldRowNode.hasFocus) {
      if (_controller.status == LibrarySearchStatus.results &&
          _focusFirstResult()) {
        return KeyEventResult.handled;
      }
      if (_controller.status == LibrarySearchStatus.recents &&
          _focusFirstRecent()) {
        return KeyEventResult.handled;
      }
      if (_textController.text.isNotEmpty) {
        _syncingText = true;
        try {
          _textController.clear();
        } finally {
          _syncingText = false;
        }
        _focusResultsAfterSubmit = false;
        _controller.updateQuery('');
      }
      if (!_focusDesktopSidebar(_fieldNode)) {
        _fieldNode.unfocus();
      }
      return KeyEventResult.handled;
    }
    if (_fieldNode.hasPrimaryFocus && key == LogicalKeyboardKey.arrowLeft) {
      final selection = _textController.selection;
      final atStart =
          _textController.text.isEmpty ||
          (selection.isCollapsed && selection.baseOffset <= 0);
      if (atStart && _focusDesktopSidebar(_fieldNode)) {
        return KeyEventResult.handled;
      }
    }
    if (_fieldNode.hasPrimaryFocus && key == LogicalKeyboardKey.arrowRight) {
      final selection = _textController.selection;
      final atEnd =
          _textController.text.isNotEmpty &&
          selection.isCollapsed &&
          selection.baseOffset >= _textController.text.length;
      if (atEnd && _focusFirstFocusable(_fieldRowNode, exclude: _fieldNode)) {
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  void dispose() {
    _entry?.release(_fieldNode);
    _entry?.release(_firstRecentNode);
    _entry?.typeAhead = null;
    _controller.removeListener(_changed);
    _textController.removeListener(_onTextControllerChanged);
    if (widget.controller == null) _controller.dispose();
    _textController.dispose();
    _fieldNode.dispose();
    _fieldRowNode.dispose();
    _chipsNode.dispose();
    _bodyNode.dispose();
    _firstResultNode.dispose();
    _firstGroupNode.dispose();
    _firstRecentNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final formFactor = AdaptiveBehavior.formFactorOf(context);
    final gutter = RivuletSpacing.gutterOf(context);
    // The field and the recents share one centred column on desktop (§8.4).
    final maxWidth = formFactor == FormFactor.desktop ? 720.0 : double.infinity;
    return AmbientBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Focus(
          canRequestFocus: false,
          onKeyEvent: _onBodyKey,
          child: SafeArea(
            top: false,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  // Start below the floating menu pill row.
                  padding: EdgeInsets.fromLTRB(
                    gutter,
                    pageTopInsetOf(context),
                    gutter,
                    RivuletSpacing.s8,
                  ),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxWidth),
                      child: FocusTraversalOrder(
                        order: const NumericFocusOrder(0),
                        child: Focus(
                          focusNode: _fieldRowNode,
                          canRequestFocus: false,
                          skipTraversal: true,
                          onKeyEvent: _onFieldRowKey,
                          child: AppTextField(
                            fieldKey: const ValueKey<String>('search-field'),
                            controller: _textController,
                            focusNode: _fieldNode,
                            autofocus: !(formFactor == FormFactor.tv &&
                                _controller.recents.isNotEmpty),
                            busy: _controller.isBusy,
                            icon: PhosphorIconsRegular.magnifyingGlass,
                            hint: AppStrings.of(context).search_hint,
                            onChanged: (value) {
                              _focusResultsAfterSubmit = false;
                              _controller.updateQuery(value);
                            },
                            onSubmitted: (_) {
                              if (_controller.status ==
                                  LibrarySearchStatus.error) {
                                _controller.retry();
                                return;
                              }
                              final normalized =
                                  LibrarySearchController.normalizeQuery(
                                    _textController.text,
                                  );
                              if (normalized.length >= 2 &&
                                  !_controller.lastSearchWasFull) {
                                _focusResultsAfterSubmit = true;
                                _controller.submit();
                                return;
                              }
                              if (_controller.status ==
                                  LibrarySearchStatus.results) {
                                _focusFirstResult();
                              }
                            },
                            onTapOutside: (_) => _fieldNode.unfocus(),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                Focus(
                  focusNode: _chipsNode,
                  canRequestFocus: false,
                  skipTraversal: true,
                  child: Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: gutter,
                      vertical: RivuletSpacing.s8,
                    ),
                    child: Row(
                      children: <Widget>[
                        for (final kind in TitleKind.values) ...<Widget>[
                          AppChip(
                            key: ValueKey('title-kind-${kind.name}'),
                            label: kind == TitleKind.movie
                                ? AppStrings.of(context).common_movies
                                : AppStrings.of(context).common_tv,
                            selected: _kind == kind,
                            onActivate: () {
                              if (widget.source == null && _kind == kind) {
                                return;
                              }
                              setState(
                                () => _kind = _kind == kind ? null : kind,
                              );
                            },
                          ),
                          const SizedBox(width: RivuletSpacing.s8),
                        ],
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: Focus(
                    focusNode: _bodyNode,
                    canRequestFocus: false,
                    skipTraversal: true,
                    child: _body(maxWidth),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _body(double maxWidth) {
    switch (_controller.status) {
      case LibrarySearchStatus.prompt:
        return EmptyView(
          key: const ValueKey<String>('search-prompt'),
          icon: PhosphorIconsRegular.magnifyingGlass,
          headline: AppStrings.of(context).search_promptTitle,
          body: AppStrings.of(context).search_promptBody,
        );
      case LibrarySearchStatus.recents:
        return _RecentsList(
          key: const ValueKey<String>('search-recents'),
          maxWidth: maxWidth,
          terms: _controller.recents,
          firstFocusNode: _firstRecentNode,
          onSelected: (term) {
            _syncingText = true;
            try {
              _textController.value = TextEditingValue(
                text: term,
                selection: TextSelection.collapsed(offset: term.length),
              );
            } finally {
              _syncingText = false;
            }
            _focusResultsAfterSubmit = false;
            _controller.activateRecent(term);
          },
        );
      case LibrarySearchStatus.loading:
        return const LoadingView(key: ValueKey<String>('search-loading'));
      case LibrarySearchStatus.noResults:
        if (_grouped && _people.isNotEmpty) return _groups();
        return widget.source != null && _kind != null ? _grid() : _noResults();
      case LibrarySearchStatus.error:
        return ErrorView(
          key: const ValueKey<String>('search-error'),
          failure: _SearchFailure(_controller.error),
          onRetry: _controller.retry,
        );
      case LibrarySearchStatus.results:
        return _grouped ? _groups() : _grid();
    }
  }

  Widget _groups() {
    final strings = AppStrings.of(context);
    final List<(TitleKind, TitlePage)> shown;
    if (_controller.isShowingLocalMatches || widget.source == null) {
      final byKind = <TitleKind, List<MediaItem>>{};
      for (final group in _controller.groups) {
        if (group.items.isEmpty) continue;
        final kind = group.kind == MediaKind.movie
            ? TitleKind.movie
            : TitleKind.tv;
        (byKind[kind] ??= <MediaItem>[]).addAll(group.items);
      }
      shown = [
        for (final kind in TitleKind.values)
          if (byKind[kind] case final items? when items.isNotEmpty)
            (
              kind,
              TitlePage(
                items: items,
                metadata: {
                  for (final item in items)
                    item.id: TitleMetadata(
                      releaseDate: item.year == null
                          ? null
                          : DateTime(item.year!),
                    ),
                },
              ),
            ),
      ];
    } else {
      shown = [
        for (final kind in TitleKind.values)
          if (_firstPages[kind]?.$2 case final page? when page.items.isNotEmpty)
            (kind, page),
      ];
    }
    if (shown.isEmpty && _people.isEmpty) return _noResults();
    Widget rowFor(TitleKind kind, TitlePage page, int index) {
      final title = kind == TitleKind.movie
          ? strings.common_movies
          : strings.common_tvShows;
      final hasBadges = page.items.any(
        (item) =>
            searchContentClassBadge(
              strings,
              page.metadata[item.id]?.contentClass,
            ) !=
            null,
      );
      if (!hasBadges) {
        return MediaRow(
          key: ValueKey('search-group-${kind.name}'),
          title: title,
          items: page.items,
          memory: _memory,
          onFocused: (_) {},
          onItemTap: widget.onItemTap,
          onSeeAll: () => setState(() => _kind = kind),
          rowIndex: index,
        );
      }
      return _SearchBadgedMediaRow(
        key: ValueKey('search-group-${kind.name}'),
        title: title,
        items: page.items,
        metadata: page.metadata,
        memory: _memory,
        onItemTap: widget.onItemTap,
        rowIndex: index,
      );
    }

    return ListView(
      key: const ValueKey('search-groups'),
      children: <Widget>[
        for (var i = 0; i < shown.length; i++)
          if (i == 0)
            Focus(
              focusNode: _firstGroupNode,
              canRequestFocus: false,
              skipTraversal: true,
              child: rowFor(shown[i].$1, shown[i].$2, i),
            )
          else
            rowFor(shown[i].$1, shown[i].$2, i),
        if (_people.isNotEmpty)
          _SearchPeopleRow(
            key: const ValueKey<String>('search-group-people'),
            people: _people,
            onPersonTap: widget.onPersonTap,
          ),
      ],
    );
  }

  void _changed() {
    if (!mounted) return;
    if (_textController.text != _controller.query) {
      _syncingText = true;
      try {
        _textController.value = TextEditingValue(
          text: _controller.query,
          selection: TextSelection.collapsed(offset: _controller.query.length),
        );
      } finally {
        _syncingText = false;
      }
    }
    _syncPageEntry(AdaptiveBehavior.formFactorOf(context));
    final focusAfter =
        _focusResultsAfterSubmit &&
        _controller.status == LibrarySearchStatus.results &&
        !_controller.isBusy;
    if (focusAfter) {
      _focusResultsAfterSubmit = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _controller.status == LibrarySearchStatus.results) {
          _focusFirstResult();
        }
      });
    }
    setState(() {});
  }
}

/// Up-to-10 recent search terms, shown when the field is empty/under
/// threshold and recents exist (`phase-03` Decisions: "Recent capacity 10"):
/// a "Recent searches" heading over one [AppRowGroup] (DESIGN_SPEC §8.4).
class _RecentsList extends StatelessWidget {
  const _RecentsList({
    required this.terms,
    required this.onSelected,
    required this.maxWidth,
    this.firstFocusNode,
    super.key,
  });

  final List<String> terms;
  final ValueChanged<String> onSelected;
  final double maxWidth;
  final FocusNode? firstFocusNode;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final gutter = RivuletSpacing.gutterOf(context);
    return Align(
      alignment: Alignment.topLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: ListView(
          padding: EdgeInsets.symmetric(
            horizontal: gutter,
            vertical: RivuletSpacing.s8,
          ),
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(
                left: RivuletSpacing.s4,
                bottom: RivuletSpacing.s12,
              ),
              child: AppText(
                AppStrings.of(context).search_recent,
                style: tokens.typeStyles.headline.copyWith(
                  color: tokens.colors.textSecondary,
                ),
              ),
            ),
            AppRowGroup(
              children: <Widget>[
                for (var i = 0; i < terms.length; i++)
                  FocusTraversalOrder(
                    order: NumericFocusOrder(i.toDouble()),
                    child: AppRow(
                      key: ValueKey<String>('recent-${terms[i]}'),
                      focusNode: i == 0 ? firstFocusNode : null,
                      icon: PhosphorIconsRegular.clockCounterClockwise,
                      label: terms[i],
                      autofocus:
                          i == 0 &&
                          AdaptiveBehavior.formFactorOf(context) ==
                              FormFactor.tv,
                      onActivate: () => onSelected(terms[i]),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// Preserves a wrapped AppFailure's own code (transport/playback/etc. already
// map to a specific message in `failure_messages.dart`) instead of always
// collapsing to the generic 'app.unexpected' copy Rivulet never shows
// (`SearchCells.swift:354-360` passes the real `message` through).
final class _SearchFailure extends AppFailure {
  _SearchFailure(Object? cause)
    : super(
        code: cause is AppFailure ? cause.code : 'app.unexpected',
        message: cause is AppFailure ? cause.message : 'Search is unavailable',
        cause: cause ?? StateError('search failed'),
      );
}

/// Horizontal search result row that overlays subtle non-feature badges
/// (`Short`, `Special`, `Compilation`) ONLY on non-feature entries while
/// leaving normal feature films and series visually untouched (Phase 05 S13).
class _SearchBadgedMediaRow extends StatelessWidget {
  const _SearchBadgedMediaRow({
    required this.title,
    required this.items,
    required this.metadata,
    required this.memory,
    required this.rowIndex,
    this.onItemTap,
    super.key,
  });

  final String title;
  final List<MediaItem> items;
  final Map<String, TitleMetadata> metadata;
  final FocusMemory memory;
  final int rowIndex;
  final ValueChanged<MediaItem>? onItemTap;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final strings = AppStrings.of(context);
    final formFactor = AdaptiveBehavior.formFactorOf(context);
    final metrics = RowMetrics.of(context, continueRow: false);
    final header = rowHeaderHeight(context);
    return SizedBox(
      height: header + RivuletSpacing.headerGap(formFactor) + metrics.height,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            height: header,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: metrics.gutter),
              child: AppText(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: tokens.typeStyles.headline,
              ),
            ),
          ),
          SizedBox(height: RivuletSpacing.headerGap(formFactor)),
          Expanded(
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              itemCount: items.length,
              itemExtent: metrics.pitch,
              padding: EdgeInsets.symmetric(horizontal: metrics.gutter),
              itemBuilder: (context, index) {
                final item = items[index];
                final badge = searchContentClassBadge(
                  strings,
                  metadata[item.id]?.contentClass,
                );
                return Padding(
                  padding: EdgeInsets.only(right: metrics.gap),
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: FocusableCard(
                      surfaceId: title,
                      itemId: item.id,
                      memory: memory,
                      focusKey: ValueKey<String>('row-$rowIndex-item-$index'),
                      semanticLabel: item.title,
                      width: metrics.width,
                      height: metrics.height,
                      onFocused: () {},
                      onTap: () => onItemTap?.call(item),
                      child: Stack(
                        fit: StackFit.expand,
                        children: <Widget>[
                          PosterCard(item: item),
                          if (badge != null)
                            Positioned(
                              top: RivuletSpacing.s8,
                              left: RivuletSpacing.s8,
                              child: DecoratedBox(
                                key: ValueKey<String>(
                                  'content-class-badge-${item.id}',
                                ),
                                decoration: BoxDecoration(
                                  color: tokens.colors.bgBase.withValues(
                                    alpha: 0.78,
                                  ),
                                  borderRadius: BorderRadius.circular(
                                    RivuletRadius.xs,
                                  ),
                                  border: Border.all(
                                    color: tokens.colors.hairline,
                                  ),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: RivuletSpacing.s8,
                                    vertical: RivuletSpacing.s4,
                                  ),
                                  child: AppText(
                                    badge,
                                    style: tokens.typeStyles.caption.copyWith(
                                      color: tokens.colors.textSecondary,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Cast / people search shelf rendering `profile_path` photos through
/// [RoutedNetworkImage] with a crisp initials avatar fallback (Phase 05 S13).
class _SearchPeopleRow extends StatelessWidget {
  const _SearchPeopleRow({
    required this.people,
    this.onPersonTap,
    super.key,
  });

  final List<UiPerson> people;
  final ValueChanged<UiPerson>? onPersonTap;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final gutter = RivuletSpacing.gutterOf(context);
    final formFactor = AdaptiveBehavior.formFactorOf(context);
    return Padding(
      padding: EdgeInsets.only(top: RivuletSpacing.rowGap(formFactor)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: EdgeInsets.symmetric(horizontal: gutter),
            child: AppText(
              AppStrings.of(context).search_people,
              style: tokens.typeStyles.headline,
            ),
          ),
          const SizedBox(height: RivuletSpacing.s12),
          SizedBox(
            height: 136,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: EdgeInsets.symmetric(horizontal: gutter),
              itemCount: people.length,
              separatorBuilder: (_, _) =>
                  const SizedBox(width: RivuletSpacing.s12),
              itemBuilder: (context, index) {
                final person = people[index];
                final photoUrl = person.photoUrl?.trim();
                final hasPhoto = photoUrl != null && photoUrl.isNotEmpty;
                return FocusableAction(
                  key: ValueKey<String>('search-person-${person.id}'),
                  semanticLabel: person.name,
                  focusRadius: BorderRadius.circular(RivuletRadius.medium),
                  onActivate: onPersonTap == null
                      ? null
                      : () => onPersonTap!(person),
                  child: SizedBox(
                    width: 88,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        SizedBox.square(
                          dimension: 72,
                          child: ClipOval(
                            child: hasPhoto
                                ? Image(
                                    key: ValueKey<String>(
                                      'search-person-photo-${person.id}',
                                    ),
                                    image: RoutedNetworkImage(photoUrl),
                                    width: 72,
                                    height: 72,
                                    fit: BoxFit.cover,
                                    alignment: Alignment.topCenter,
                                    errorBuilder: (_, _, _) =>
                                        _PersonInitialsAvatar(person: person),
                                  )
                                : _PersonInitialsAvatar(person: person),
                          ),
                        ),
                        const SizedBox(height: RivuletSpacing.s8),
                        AppText.content(
                          person.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: tokens.typeStyles.caption.copyWith(
                            color: tokens.colors.textPrimary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _PersonInitialsAvatar extends StatelessWidget {
  const _PersonInitialsAvatar({required this.person});

  final UiPerson person;

  static String initialsOf(String name) {
    final parts = name
        .trim()
        .split(RegExp(r'\s+'))
        .where((p) => p.isNotEmpty)
        .toList();
    if (parts.isEmpty) return '?';
    if (parts.length == 1) {
      return parts.first.characters.take(2).toString().toUpperCase();
    }
    return '${parts.first.characters.first}${parts.last.characters.first}'
        .toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    return TintedSurface(
      key: ValueKey<String>('search-person-initials-${person.id}'),
      radius: RivuletRadius.full,
      child: Center(
        child: AppText.content(
          initialsOf(person.name),
          style: tokens.typeStyles.headline.copyWith(
            color: tokens.colors.textSecondary,
          ),
        ),
      ),
    );
  }
}
