import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../components/ambient_background.dart';
import '../components/app_row.dart';
import '../components/app_toast.dart';
import '../l10n/app_text.dart';
import '../l10n/formatters.dart';
import '../l10n_gen/app_strings.dart';
import '../navigation/page_back_button.dart';
import '../navigation/page_top_inset.dart';
import '../platform/adaptive_behavior.dart';
import '../theme/rivulet_tokens.dart';
import 'play_flow_models.dart';
import 'stream_display.dart';

/// Dedicated mirror/server chooser screen shown after selecting a stream that
/// carries [SourceSpec.serverVariants] (e.g. Germany / Netherlands / US).
///
/// Lazily resolves each server's redirect URL via [resolveServer] and probes
/// reachability via [checkHealth], displaying the same `checking` / `works` /
/// `dead` status badges as [PlaySourceScreen]. Selecting a server invokes
/// [onServerSelected] without popping this route so pressing Back from the
/// player returns directly here with all servers and health marks preserved.
class ServerChooserScreen extends StatefulWidget {
  const ServerChooserScreen({
    required this.mediaTitle,
    required this.source,
    required this.providerName,
    this.providerSubtitle,
    required this.resolveServer,
    required this.checkHealth,
    required this.onServerSelected,
    required this.onBack,
    super.key,
  });

  final String mediaTitle;
  final SourceSpec source;
  final String providerName;
  final String? providerSubtitle;

  /// Resolves a server variant (e.g. `/dln/...?lc=nl`) to its final playable
  /// cookie-less HTTPS CDN URL.
  final Future<Uri> Function(ServerVariant variant) resolveServer;

  /// Checks reachability of the resolved CDN [SourceSpec] (e.g. 1 KB ranged GET).
  final Future<bool> Function(SourceSpec resolved) checkHealth;

  /// Called when the user selects a server to start playback. Must NOT pop
  /// this route so Back from the player returns here.
  final void Function(ServerVariant variant, SourceSpec resolved)
  onServerSelected;

  final VoidCallback onBack;

  @override
  State<ServerChooserScreen> createState() => _ServerChooserScreenState();
}

class _ServerChooserScreenState extends State<ServerChooserScreen> {
  final Map<String, StreamHealth> _health = <String, StreamHealth>{};
  final Map<String, Uri> _resolvedUris = <String, Uri>{};
  final Map<String, String> _errors = <String, String>{};
  final Map<String, Future<Uri?>> _inflight = <String, Future<Uri?>>{};
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    for (final variant in widget.source.serverVariants) {
      _health[variant.id] = StreamHealth.checking;
      unawaited(_resolveAndProbe(variant));
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  Future<Uri?> _resolveAndProbe(ServerVariant variant) {
    final existing = _inflight[variant.id];
    if (existing != null) return existing;

    final future = () async {
      try {
        final uri = await widget.resolveServer(variant);
        if (_disposed) return null;
        final resolvedSpec = widget.source.withUri(
          uri,
          headers: const <String, String>{},
          cacheKey: widget.source.cacheKey == null
              ? null
              : '${widget.source.cacheKey}:${variant.id}',
        );
        if (mounted) {
          setState(() {
            _resolvedUris[variant.id] = uri;
            _errors.remove(variant.id);
          });
        }
        final ok = await widget
            .checkHealth(resolvedSpec)
            .catchError((Object _) => false);
        if (!_disposed && mounted) {
          setState(() {
            _health[variant.id] = ok ? StreamHealth.works : StreamHealth.dead;
          });
        }
        return uri;
      } on Object catch (error) {
        if (!_disposed && mounted) {
          setState(() {
            _health[variant.id] = StreamHealth.dead;
            _errors[variant.id] = error.toString();
          });
        }
        return null;
      } finally {
        unawaited(_inflight.remove(variant.id));
      }
    }();
    _inflight[variant.id] = future;
    return future;
  }

  Future<void> _activate(ServerVariant variant) async {
    var uri = _resolvedUris[variant.id];
    if (uri == null) {
      setState(() {
        _health[variant.id] = StreamHealth.checking;
        _errors.remove(variant.id);
      });
      uri = await _resolveAndProbe(variant);
    }
    if (!mounted) return;
    if (uri == null) {
      final err = _errors[variant.id];
      if (mounted) {
        unawaited(
          Future<void>.microtask(() {
            if (!mounted) return;
            showAppToast(
              context,
              PhosphorIconsRegular.warningCircle,
              err != null && err.isNotEmpty
                  ? err
                  : AppStrings.of(context).play_linkDead,
            );
          }),
        );
      }
      return;
    }
    final resolvedSpec = widget.source.withUri(
      uri,
      headers: const <String, String>{},
      cacheKey: widget.source.cacheKey == null
          ? null
          : '${widget.source.cacheKey}:${variant.id}',
    );
    widget.onServerSelected(variant, resolvedSpec);
  }

  String _qualitySummary(BuildContext context) {
    final display = parseStreamDisplay(
      widget.source,
      providerName: widget.providerName,
    );
    final parts = <String>[
      if (display.badges.isNotEmpty) display.badges.join(' • '),
      if (widget.source.expectedBytes != null)
        formatFileSize(context, widget.source.expectedBytes!, decimalBytes: true),
    ];
    return parts.join(' • ');
  }

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final colors = tokens.colors;
    final styles = tokens.typeStyles;
    final strings = AppStrings.of(context);
    final summary = _qualitySummary(context);
    final providerLine =
        widget.providerSubtitle == null || widget.providerSubtitle!.isEmpty
        ? widget.providerName
        : '${widget.providerName} — ${widget.providerSubtitle}';

    return Scaffold(
      body: AmbientBackground(
        child: SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              RivuletSpacing.s24,
              pageTopInsetOf(context),
              RivuletSpacing.s24,
              RivuletSpacing.s24,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    PageBackButton(onPressed: widget.onBack),
                    const SizedBox(width: RivuletSpacing.s12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          AppText(
                            widget.mediaTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: styles.title,
                          ),
                          AppText(
                            providerLine,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: styles.caption.copyWith(
                              color: colors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                if (summary.isNotEmpty) ...<Widget>[
                  const SizedBox(height: RivuletSpacing.s12),
                  AppText(
                    summary,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: styles.body.copyWith(color: colors.textSecondary),
                  ),
                ],
                const SizedBox(height: RivuletSpacing.s24),
                AppText(
                  'Select server',
                  style: styles.headline,
                ),
                const SizedBox(height: RivuletSpacing.s12),
                Expanded(
                  child: ListView.separated(
                    itemCount: widget.source.serverVariants.length,
                    separatorBuilder: (_, _) =>
                        const SizedBox(height: RivuletSpacing.s8),
                    itemBuilder: (context, index) {
                      final variant = widget.source.serverVariants[index];
                      final health =
                          _health[variant.id] ?? StreamHealth.checking;
                      final statusLabel = switch (health) {
                        StreamHealth.checking => strings.play_linkChecking,
                        StreamHealth.works => strings.play_linkWorks,
                        StreamHealth.dead => strings.play_linkDead,
                      };
                      final statusColor = switch (health) {
                        StreamHealth.checking => colors.textTertiary,
                        StreamHealth.works => colors.success,
                        StreamHealth.dead => colors.danger,
                      };
                      return AppRow(
                        key: ValueKey<String>('server-row-${variant.id}'),
                        autofocus: index == 0,
                        label: variant.label,
                        labelMaxLines: 1,
                        leading: Icon(
                          variant.role == 'Primary'
                              ? PhosphorIconsRegular.hardDrives
                              : PhosphorIconsRegular.globe,
                          size: AdaptiveBehavior.sizesOf(context).iconGlyph,
                          color: colors.textSecondary,
                        ),
                        descriptionWidget: Wrap(
                          spacing: RivuletSpacing.s8,
                          children: <Widget>[
                            if (variant.role != null &&
                                variant.role!.isNotEmpty)
                              AppText(
                                variant.role!,
                                style: styles.caption.copyWith(
                                  color: colors.textSecondary,
                                ),
                              ),
                            AppText(
                              statusLabel,
                              key: ValueKey<String>(
                                'server-health-${variant.id}-${health.name}',
                              ),
                              style: styles.caption.copyWith(
                                color: statusColor,
                              ),
                            ),
                          ],
                        ),
                        trailing: Icon(
                          PhosphorIconsRegular.play,
                          size: AdaptiveBehavior.sizesOf(context).iconGlyph,
                          color: colors.textSecondary,
                        ),
                        onActivate: () => unawaited(_activate(variant)),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
