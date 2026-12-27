import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../components/app_chip.dart';
import '../theme/rivulet_tokens.dart';
import 'series_view_model.dart';

/// The season chips row above the episode list (DESIGN_SPEC §8.5, §9.7): one
/// [AppChip] per season, the selected one filled with `accent`. Choosing a
/// chip swaps the episodes in place. Every chip stays mounted inside the
/// horizontal scroll view so high seasons (e.g. Season 12) can always be
/// scrolled into view and focused directly.
class SeasonSelector extends StatefulWidget {
  const SeasonSelector({
    required this.seasons,
    required this.selected,
    required this.onSelected,
    required this.padding,
    this.groupNode,
    super.key,
  });

  final List<SeriesSeason> seasons;
  final int? selected;
  final ValueChanged<int> onSelected;

  /// The page gutter on both sides.
  final EdgeInsetsGeometry padding;

  /// A node that is an ancestor of every chip, so the page can find the
  /// selected chip's focus (Down from the hero enters on it).
  final FocusNode? groupNode;

  @override
  State<SeasonSelector> createState() => SeasonSelectorState();
}

class SeasonSelectorState extends State<SeasonSelector> {
  final ScrollController _scroll = ScrollController();
  final Map<int, FocusNode> _nodes = <int, FocusNode>{};

  FocusNode _nodeFor(int seasonNumber) => _nodes.putIfAbsent(
    seasonNumber,
    () => FocusNode(debugLabel: 'season-$seasonNumber'),
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollSelectedIntoView(animate: false);
    });
  }

  @override
  void didUpdateWidget(SeasonSelector oldWidget) {
    super.didUpdateWidget(oldWidget);
    final validNumbers = widget.seasons.map((s) => s.number).toSet();
    _nodes.removeWhere((number, node) {
      if (validNumbers.contains(number)) return false;
      node.dispose();
      return true;
    });
    if (oldWidget.selected != widget.selected ||
        oldWidget.seasons.length != widget.seasons.length) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollSelectedIntoView(animate: true);
      });
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    for (final node in _nodes.values) {
      node.dispose();
    }
    _nodes.clear();
    super.dispose();
  }

  void _scrollChipHorizontally(
    BuildContext chipContext, {
    required bool animate,
  }) {
    if (!mounted || !_scroll.hasClients) return;
    final renderObject = chipContext.findRenderObject();
    if (renderObject == null) return;
    final viewport = RenderAbstractViewport.maybeOf(renderObject);
    if (viewport == null) return;
    final revealed = viewport.getOffsetToReveal(renderObject, 0.5).offset;
    final target = revealed.clamp(
      _scroll.position.minScrollExtent,
      _scroll.position.maxScrollExtent,
    );
    scrollPositionTo(
      _scroll.position,
      target,
      duration: animate
          ? effectiveDuration(context, RivuletMotion.fast)
          : Duration.zero,
      curve: RivuletMotion.easeOut,
    );
  }

  void _scrollSelectedIntoView({required bool animate}) {
    if (!mounted) return;
    final number = widget.selected;
    if (number == null) return;
    final chipContext = _nodes[number]?.context;
    if (chipContext == null) return;
    _scrollChipHorizontally(chipContext, animate: animate);
  }

  /// Scrolls the selected season chip into view and focuses it.
  bool focusSelected() {
    final number = widget.selected ?? widget.seasons.firstOrNull?.number;
    if (number == null) return false;
    final node = _nodes[number];
    if (node == null || !node.canRequestFocus) return false;
    final chipContext = node.context;
    if (chipContext != null) {
      _scrollChipHorizontally(chipContext, animate: true);
    }
    node.requestFocus();
    return true;
  }

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: widget.groupNode,
    canRequestFocus: false,
    skipTraversal: true,
    includeSemantics: false,
    child: SizedBox(
      key: const ValueKey<String>('season-selector'),
      height: RivuletSizes.touchHitTarget,
      child: SingleChildScrollView(
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        padding: widget.padding,
        child: Row(
          children: <Widget>[
            for (var index = 0; index < widget.seasons.length; index++) ...[
              if (index > 0) const SizedBox(width: RivuletSpacing.s8),
              Builder(
                builder: (_) {
                  final season = widget.seasons[index];
                  final isSelected = season.number == widget.selected;
                  final chip = AppChip(
                    key: ValueKey<String>('season-chip-$index'),
                    focusNode: _nodeFor(season.number),
                    label: season.title,
                    selected: isSelected,
                    onActivate: () => widget.onSelected(season.number),
                  );
                  return Center(
                    child: season.allWatched
                        ? Opacity(
                            key: ValueKey<String>('season-chip-watched-$index'),
                            opacity: isSelected ? 0.72 : 0.58,
                            child: chip,
                          )
                        : chip,
                  );
                },
              ),
            ],
          ],
        ),
      ),
    ),
  );
}
