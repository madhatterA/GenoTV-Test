import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../components/ambient_background.dart';
import '../components/app_button.dart';
import '../components/app_row.dart';
import '../components/app_toast.dart';
import '../l10n/app_text.dart';
import '../l10n_gen/app_strings.dart';
import '../navigation/page_back_button.dart';
import '../navigation/page_top_inset.dart';
import '../platform/adaptive_behavior.dart';
import '../theme/rivulet_tokens.dart';

/// What the last check or live request said about one route.
enum UiRouteResult { untested, working, blocked, noAnswer, wrongAnswer }

/// One route of a target, as the page shows it. [label] is `direct`, `proxy`
/// or the route's host name.
class UiRouteRow {
  const UiRouteRow({
    required this.label,
    required this.result,
    this.ms,
    this.checkedAt,
    this.inUse = false,
  });

  final String label;
  final UiRouteResult result;
  final int? ms;
  final DateTime? checkedAt;
  final bool inUse;
}

/// One target: [id] `meta` and `img` are named here; any other shows [name].
class UiRouteTarget {
  const UiRouteTarget({required this.id, required this.rows, this.name});

  final String id;
  final String? name;
  final List<UiRouteRow> rows;
}

/// Settings > Advanced > Network routes (ROUTE_CHECK_PLAN.md 2.8): every
/// target with its routes, the verdict of the last check, and Test again /
/// Copy results. Display only: the caller supplies [load] and starts the run.
class NetworkRoutesScreen extends StatefulWidget {
  const NetworkRoutesScreen({
    required this.load,
    required this.onTestAgain,
    this.changes,
    this.now,
    this.copyText,
    super.key,
  });

  final List<UiRouteTarget> Function() load;

  /// Starts a run of all checks and completes when it is done.
  final Future<void> Function() onTestAgain;

  /// Fires when a result changes (the page reloads from [load]).
  final Listenable? changes;
  final DateTime Function()? now;

  /// Tests replace the clipboard.
  final Future<void> Function(String text)? copyText;

  @override
  State<NetworkRoutesScreen> createState() => _NetworkRoutesScreenState();
}

class _NetworkRoutesScreenState extends State<NetworkRoutesScreen> {
  bool _testing = false;

  String _name(UiRouteTarget t, AppStrings s) => switch (t.id) {
    'meta' => s.routes_database,
    'img' => s.routes_pictures,
    _ => t.name ?? t.id,
  };

  String _route(String label, AppStrings s) => switch (label) {
    'direct' => s.routes_direct,
    'proxy' => s.routes_proxy,
    'directProxy' => s.routes_directProxy,
    _ => label,
  };

  String _result(UiRouteResult r, AppStrings s) => switch (r) {
    UiRouteResult.untested => s.routes_untested,
    UiRouteResult.working => s.routes_working,
    UiRouteResult.blocked => s.routes_blocked,
    UiRouteResult.noAnswer => s.routes_noAnswer,
    UiRouteResult.wrongAnswer => s.routes_wrongAnswer,
  };

  String _ago(DateTime at, AppStrings s) {
    final d = (widget.now ?? DateTime.now)().difference(at);
    if (d.inMinutes < 1) return s.routes_justNow;
    if (d.inHours < 1) return s.routes_minutesAgo(d.inMinutes);
    return s.routes_hoursAgo(d.inHours);
  }

  String _detail(UiRouteRow row, AppStrings s) => [
    _result(row.result, s),
    if (row.ms != null && row.result == UiRouteResult.working) '${row.ms} ms',
    if (row.checkedAt != null) _ago(row.checkedAt!, s),
  ].join(' · ');

  String _text(List<UiRouteTarget> targets, AppStrings s) => [
    for (final t in targets) ...[
      _name(t, s),
      for (final r in t.rows)
        '  ${_route(r.label, s)}: ${_detail(r, s)}${r.inUse ? ' *' : ''}',
    ],
  ].join('\n');

  Future<void> _testAgain() async {
    setState(() => _testing = true);
    try {
      await widget.onTestAgain();
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _copy(List<UiRouteTarget> targets) async {
    final s = AppStrings.of(context);
    final text = _text(targets, s);
    await (widget.copyText ??
        (value) => Clipboard.setData(ClipboardData(text: value)))(text);
    if (mounted) {
      showAppToast(context, PhosphorIconsRegular.copy, s.routes_copied);
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    final styles = RivuletTokens.of(context).typeStyles;
    final colors = RivuletTokens.of(context).colors;
    final sizes = AdaptiveBehavior.sizesOf(context);
    final gutter = RivuletSpacing.gutterOf(context);
    return AmbientBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Stack(
          children: [
            Align(
              alignment: Alignment.topLeft,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: sizes.settingsContentMaxWidth,
                ),
                child: ListenableBuilder(
                  listenable: widget.changes ?? const _Never(),
                  builder: (context, _) {
                    final targets = widget.load();
                    return ListView(
                      key: const ValueKey<String>('network-routes-list'),
                      padding: EdgeInsets.fromLTRB(
                        gutter,
                        pageTopInsetOf(context),
                        gutter,
                        gutter,
                      ),
                      children: [
                        AppText(strings.routes_title, style: styles.title),
                        const SizedBox(height: RivuletSpacing.s8),
                        AppText(strings.routes_hint, style: styles.caption),
                        const SizedBox(height: RivuletSpacing.s16),
                        for (final t in targets) ...[
                          Padding(
                            padding: const EdgeInsets.only(
                              bottom: RivuletSpacing.s8,
                            ),
                            child: AppText(
                              _name(t, strings),
                              key: ValueKey<String>('routes-target-${t.id}'),
                              style: styles.headline,
                            ),
                          ),
                          AppRowGroup(
                            children: [
                              for (final r in t.rows)
                                AppRow(
                                  key: ValueKey<String>(
                                    'routes-${t.id}-${r.label}',
                                  ),
                                  label: _route(r.label, strings),
                                  description: _detail(r, strings),
                                  leading: Icon(
                                    switch (r.result) {
                                      UiRouteResult.working =>
                                        PhosphorIconsRegular.checkCircle,
                                      UiRouteResult.untested =>
                                        PhosphorIconsRegular.circle,
                                      _ => PhosphorIconsRegular.warningCircle,
                                    },
                                    size: sizes.iconGlyph,
                                    color: switch (r.result) {
                                      UiRouteResult.working => colors.success,
                                      UiRouteResult.untested =>
                                        colors.textTertiary,
                                      _ => colors.danger,
                                    },
                                  ),
                                  trailing: r.inUse
                                      ? AppText(
                                          strings.routes_inUse,
                                          style: styles.caption,
                                        )
                                      : null,
                                ),
                            ],
                          ),
                          const SizedBox(height: RivuletSpacing.s16),
                        ],
                        Wrap(
                          spacing: RivuletSpacing.s8,
                          runSpacing: RivuletSpacing.s8,
                          children: [
                            AppButton.secondary(
                              key: const ValueKey<String>('routes-test-again'),
                              label: _testing
                                  ? strings.routes_testing
                                  : strings.routes_testAgain,
                              onActivate: _testing ? null : _testAgain,
                            ),
                            AppButton.secondary(
                              key: const ValueKey<String>('routes-copy'),
                              label: strings.routes_copy,
                              onActivate: () => _copy(targets),
                            ),
                          ],
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
            const PageBackButton(),
          ],
        ),
      ),
    );
  }
}

/// A listenable that never fires, for a page with nothing to follow.
class _Never implements Listenable {
  const _Never();
  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}
}
