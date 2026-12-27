import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';

import 'dart:async';

import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../browse/poster_card.dart' show ProgressBar;
import '../components/ambient_background.dart';
import '../components/app_button.dart';
import '../components/app_dialog.dart';
import '../components/app_icon_button.dart';
import '../components/app_row.dart';
import '../components/app_toast.dart';
import '../components/artwork.dart';
import '../l10n/app_text.dart';
import '../l10n/formatters.dart';
import '../l10n_gen/app_strings.dart';
import '../navigation/page_back_button.dart';
import '../navigation/page_top_inset.dart';
import '../theme/rivulet_tokens.dart';

/// Whether a stored stream is being kept downloading after its player closed.
enum DownloadKeep { none, downloading, paused }

/// One stored stream on the Downloads page.
class DownloadItem {
  const DownloadItem({
    required this.id,
    required this.title,
    required this.kind,
    this.season,
    this.episode,
    this.artwork,
    this.providerName,
    this.streamLabel,
    this.cacheKey = '',
    this.sourceKey = '',
    this.providerId,
    this.keep = DownloadKeep.none,
    required this.have,
    this.total,
    this.bytesPerSecond = 0,
    this.error,
  });

  /// Opens the title's detail page: the app maps it back to a title.
  final String id;
  final String title;
  final MediaKind kind;
  final int? season;
  final int? episode;
  final Uri? artwork;
  final String? providerName;
  final String? streamLabel;

  /// The stream's stable id and the transport's key for its bytes, and the provider that offered it: what the
  /// app needs to play it again and to delete it.
  final String cacheKey;
  final String sourceKey;
  final String? providerId;
  final DownloadKeep keep;

  /// Bytes on disk and the full size, when known.
  final int have;
  final int? total;

  /// Live download speed in bytes per second when actively downloading.
  final double bytesPerSecond;

  /// Failure that halted this download (e.g. insufficient disk space), if any.
  final TransportFailure? error;

  double? get fraction =>
      total == null || total! <= 0 ? null : (have / total!).clamp(0.0, 1.0);
}

/// The Downloads sidebar page: every stream whose bytes are on disk, with how much of each. A tap plays that
/// exact stream; each row can be deleted, kept downloading or stopped. The callbacks return a message to show
/// (a refusal), or null when it worked.
class DownloadsPage extends StatefulWidget {
  const DownloadsPage({
    required this.load,
    required this.onPlay,
    required this.onDelete,
    required this.onDeleteAll,
    required this.onKeep,
    required this.onStop,
    this.isDiskLow,
    super.key,
  });

  final Future<List<DownloadItem>> Function() load;
  final ValueChanged<DownloadItem> onPlay;
  final Future<String?> Function(DownloadItem item) onDelete;
  final Future<String?> Function() onDeleteAll;
  final Future<String?> Function(DownloadItem item) onKeep;
  final Future<void> Function(DownloadItem item) onStop;

  /// Optional probe returning true when free storage is critically low so a
  /// non-intrusive recommendation banner can suggest deleting downloads.
  final Future<bool> Function()? isDiskLow;

  @override
  State<DownloadsPage> createState() => _DownloadsPageState();
}

class _DownloadsPageState extends State<DownloadsPage> {
  late Future<({List<DownloadItem> items, bool diskLow})> _data = _load();
  bool _visible = true;
  Timer? _refresh;

  Future<({List<DownloadItem> items, bool diskLow})> _load() async {
    final items = await widget.load();
    final diskLow =
        items.isNotEmpty && (await widget.isDiskLow?.call() ?? false);
    // Kept downloads move on their own: look again while any runs and the page is on screen.
    _refresh?.cancel();
    if (items.any((i) => i.keep == DownloadKeep.downloading) && _visible) {
      _refresh = Timer(const Duration(seconds: 2), () {
        if (mounted) _reload();
      });
    }
    return (items: items, diskLow: diskLow);
  }

  @override
  void dispose() {
    _refresh?.cancel();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The shell keeps every page alive offstage: reload when this one comes back on screen.
    final visible = TickerMode.of(context);
    _visible = visible;
    if (visible && !_wasVisible) _data = _load();
    if (!visible) _refresh?.cancel();
    _wasVisible = visible;
  }

  bool _wasVisible = true;

  void _reload() {
    final next = _load();
    setState(() {
      _data = next;
    });
  }

  String _name(DownloadItem item) {
    if (item.season == null || item.episode == null) return item.title;
    String two(int v) => v.toString().padLeft(2, '0');
    return '${item.title} · S${two(item.season!)}E${two(item.episode!)}';
  }

  void _say(String? message) {
    if (message != null && mounted) {
      showAppToast(context, PhosphorIconsRegular.info, message);
    }
  }

  Future<bool> _confirm(String text, String action) async {
    final strings = AppStrings.of(context);
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (context) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppText(action, style: RivuletTokens.of(context).typeStyles.title),
          const SizedBox(height: RivuletSpacing.s16),
          AppText(text, style: RivuletTokens.of(context).typeStyles.body),
          const SizedBox(height: RivuletSpacing.s24),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: RivuletSpacing.s8,
            children: [
              AppButton.secondary(
                key: const ValueKey<String>('confirm-cancel'),
                label: strings.common_cancel,
                onActivate: () => Navigator.pop(context, false),
              ),
              AppButton.primary(
                key: const ValueKey<String>('confirm-ok'),
                label: action,
                onActivate: () => Navigator.pop(context, true),
              ),
            ],
          ),
        ],
      ),
    );
    return ok == true && mounted;
  }

  Future<void> _delete(DownloadItem item) async {
    final strings = AppStrings.of(context);
    if (!await _confirm(
      strings.downloads_deleteConfirm(_name(item)),
      strings.downloads_delete,
    ))
      return;
    _say(await widget.onDelete(item));
    _reload();
  }

  Future<void> _deleteAll() async {
    final strings = AppStrings.of(context);
    if (!await _confirm(
      strings.downloads_deleteAllConfirm,
      strings.downloads_deleteAll,
    ))
      return;
    _say(await widget.onDeleteAll());
    _reload();
  }

  Future<void> _toggleKeep(DownloadItem item) async {
    if (item.keep == DownloadKeep.none) {
      _say(await widget.onKeep(item));
    } else {
      await widget.onStop(item);
    }
    _reload();
  }

  /// Long press: the row's actions as a short list (the same buttons the row shows).
  Future<void> _actions(DownloadItem item) async {
    final strings = AppStrings.of(context);
    final keeping = item.keep != DownloadKeep.none;
    final choice = await showAppDialog<String>(
      context: context,
      builder: (context) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppText(
            _name(item),
            style: RivuletTokens.of(context).typeStyles.title,
          ),
          const SizedBox(height: RivuletSpacing.s16),
          AppRowGroup(
            children: [
              AppRow(
                key: const ValueKey<String>('action-keep'),
                label: keeping
                    ? strings.downloads_stop
                    : strings.downloads_keep,
                icon: keeping
                    ? PhosphorIconsRegular.stop
                    : PhosphorIconsRegular.downloadSimple,
                onActivate: () => Navigator.pop(context, 'keep'),
              ),
              AppRow(
                key: const ValueKey<String>('action-delete'),
                label: strings.downloads_delete,
                icon: PhosphorIconsRegular.trash,
                onActivate: () => Navigator.pop(context, 'delete'),
              ),
            ],
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (choice == 'keep') {
      await _toggleKeep(item);
    } else if (choice == 'delete') {
      await _delete(item);
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    final tokens = RivuletTokens.of(context);
    return AmbientBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: PreferredSize(
          preferredSize: Size.fromHeight(pageTopInsetOf(context)),
          child: PageHeader(
            title: strings.common_downloads,
            showBackButton: ModalRoute.of(context)?.canPop ?? false,
          ),
        ),
        body: FutureBuilder<({List<DownloadItem> items, bool diskLow})>(
          future: _data,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done &&
                !snapshot.hasData) {
              return const SizedBox.shrink();
            }
            final items = snapshot.data?.items ?? const <DownloadItem>[];
            final diskLow = snapshot.data?.diskLow ?? false;
            if (items.isEmpty) {
              return Padding(
                padding: const EdgeInsets.all(RivuletSpacing.s24),
                child: AppText(
                  strings.downloads_empty,
                  style: tokens.typeStyles.body,
                ),
              );
            }
            final used = items.fold<int>(0, (sum, i) => sum + i.have);
            return FocusTraversalGroup(
              policy: ReadingOrderTraversalPolicy(),
              child: ListView(
                key: const ValueKey<String>('downloads-list'),
                padding: const EdgeInsets.fromLTRB(
                  RivuletSpacing.s24,
                  RivuletSpacing.s24,
                  RivuletSpacing.s24,
                  RivuletSpacing.s48,
                ),
                children: [
                  if (diskLow)
                    Padding(
                      padding: const EdgeInsets.only(bottom: RivuletSpacing.s16),
                      child: Container(
                        key: const ValueKey<String>('downloads-low-disk-banner'),
                        padding: const EdgeInsets.all(RivuletSpacing.s12),
                        decoration: BoxDecoration(
                          color: tokens.colors.surfaceRaised,
                          borderRadius: BorderRadius.circular(RivuletRadius.medium),
                          border: Border.all(
                            color: tokens.colors.accent.withValues(alpha: 0.45),
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              PhosphorIconsRegular.warning,
                              size: 18,
                              color: tokens.colors.accentHighlight,
                            ),
                            const SizedBox(width: RivuletSpacing.s12),
                            Expanded(
                              child: AppText(
                                strings.downloads_lowDiskWarning,
                                style: tokens.typeStyles.caption.copyWith(
                                  color: tokens.colors.textPrimary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.only(bottom: RivuletSpacing.s16),
                    child: Row(
                      children: [
                        Expanded(
                          child: AppText(
                            strings.downloads_used(
                              formatFileSize(context, used),
                            ),
                            key: const ValueKey<String>('downloads-used'),
                            style: tokens.typeStyles.body,
                          ),
                        ),
                        AppButton.secondary(
                          key: const ValueKey<String>('downloads-delete-all'),
                          label: strings.downloads_deleteAll,
                          onActivate: _deleteAll,
                        ),
                      ],
                    ),
                  ),
                  AppRowGroup(
                    children: [
                      for (final item in items)
                        GestureDetector(
                          behavior: HitTestBehavior.translucent,
                          onLongPress: () => _actions(item),
                          child: AppRow(
                            key: ValueKey<String>(
                              'download-${item.id}-${item.streamLabel}',
                            ),
                            label: _name(item),
                            leading: _Thumb(item: item),
                            descriptionWidget: _Detail(item: item),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                // A fully stored file has nothing left to download.
                                if (item.keep != DownloadKeep.none ||
                                    (item.fraction ?? 0) < 1) ...[
                                  AppIconButton(
                                    key: ValueKey<String>(
                                      'download-keep-${item.cacheKey}',
                                    ),
                                    icon: item.keep == DownloadKeep.none
                                        ? PhosphorIconsRegular.downloadSimple
                                        : PhosphorIconsRegular.stop,
                                    semanticLabel:
                                        item.keep == DownloadKeep.none
                                        ? strings.downloads_keep
                                        : strings.downloads_stop,
                                    onActivate: () => _toggleKeep(item),
                                  ),
                                  const SizedBox(width: RivuletSpacing.s8),
                                ],
                                AppIconButton(
                                  key: ValueKey<String>(
                                    'download-delete-${item.cacheKey}',
                                  ),
                                  icon: PhosphorIconsRegular.trash,
                                  semanticLabel: strings.downloads_delete,
                                  onActivate: () => _delete(item),
                                ),
                              ],
                            ),
                            onActivate: () => widget.onPlay(item),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

class _Thumb extends StatelessWidget {
  const _Thumb({required this.item});
  final DownloadItem item;

  @override
  Widget build(BuildContext context) {
    final artwork = item.artwork;
    final tokens = RivuletTokens.of(context);
    return ExcludeSemantics(
      child: SizedBox(
        width: 96,
        height: 54,
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(RivuletRadius.medium),
            border: Border.all(color: tokens.colors.artworkOutline),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(RivuletRadius.medium),
            child: ArtworkView(
              requestId: artwork?.toString() ?? 'no-artwork',
              provider: artwork == null
                  ? null
                  : ArtworkResolverScope.of(context)(artwork.toString()),
              aspect: 96 / 54,
              fallbackKind: item.kind,
            ),
          ),
        ),
      ),
    );
  }
}

class _Detail extends StatelessWidget {
  const _Detail({required this.item});
  final DownloadItem item;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final caption = tokens.typeStyles.caption.copyWith(
      color: tokens.colors.textSecondary,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    );
    final strings = AppStrings.of(context);
    final fraction = item.fraction;
    final source = [
      if (item.providerName != null && item.providerName!.isNotEmpty)
        item.providerName!,
      if (item.streamLabel != null && item.streamLabel!.isNotEmpty)
        item.streamLabel!,
    ].join(' · ');
    final have = formatFileSize(context, item.have);
    final isDiskError =
        item.error?.code == const TransportFailure.diskInsufficient(cause: '').code;
    final size = item.keep == DownloadKeep.paused
        ? (isDiskError
              ? strings.downloads_noSpace
              : item.error != null
              ? strings.downloads_failed
              : strings.downloads_paused)
        : item.keep == DownloadKeep.downloading && fraction != null
        ? (item.bytesPerSecond > 0
              ? strings.downloads_downloadingSpeed(
                  formatPercent(context, fraction),
                  have,
                  formatFileSize(context, item.total!),
                  formatSpeed(context, item.bytesPerSecond),
                )
              : strings.downloads_downloadingDetail(
                  formatPercent(context, fraction),
                  have,
                  formatFileSize(context, item.total!),
                ))
        : fraction == null
        ? strings.downloads_unknownSize(have)
        : strings.downloads_progress(
            formatPercent(context, fraction),
            have,
            formatFileSize(context, item.total!),
          );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (source.isNotEmpty)
          AppText(
            source,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: caption,
          ),
        if (fraction != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: RivuletSpacing.s4),
            child: SizedBox(
              height: 3,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(RivuletRadius.xs),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ColoredBox(
                      color: tokens.colors.textSecondary.withValues(
                        alpha: 0.25,
                      ),
                    ),
                    ProgressBar(fraction: fraction, showTrack: false),
                  ],
                ),
              ),
            ),
          ),
        AppText(
          size,
          key: const ValueKey<String>('download-size'),
          style: caption,
        ),
      ],
    );
  }
}
