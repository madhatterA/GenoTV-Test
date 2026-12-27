import 'player_state_views.dart';
import '../l10n_gen/app_strings.dart';
import '../l10n/app_text.dart';

import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart' show playerLanguages;
import 'package:flutter/material.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../focus/focusable_action.dart';
import '../theme/rivulet_tokens.dart';
import 'panel_row.dart';
import 'player_view_model.dart';

/// Normalizes a language tag for comparison: `en`/`eng`/`ENG` all compare
/// equal. Only the common ISO 639-1/639-2 pairing the phase names is
/// handled explicitly; anything else is lower-cased verbatim.
///
/// `Track.language`/`Track.codec` (`packages/contracts/lib/src/playback/track.dart`)
/// are free-form engine strings with no normalization contract of their own
/// — this table is Part 04's own comparison rule, not a contracts-owned
/// mapping.
String? normalizeTrackLanguage(String? language) {
  if (language == null) return null;
  final lower = language.toLowerCase();
  const eng = <String>{'en', 'eng'};
  if (eng.contains(lower)) return 'en';
  return lower;
}

/// Names a codec rather than a track ("SubRip", "ASS", "PGS"): files often store that as the track title,
/// which says nothing to the viewer.
bool _titleNamesCodec(String title, String? codec) {
  final t = title.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');
  if (t.isEmpty) return true;
  if (codec != null &&
      t == codec.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '')) {
    return true;
  }
  const names = <String>{
    'subrip', 'srt', 'ass', 'ssa', 'substationalpha', 'advancedsubstationalpha',
    'pgs', 'hdmvpgssubtitle', 'dvdsubtitle', 'vobsub', 'webvtt', 'vtt',
    'movtext', 'subtitle', 'subtitles', 'text', 'utf8', 'dvbsubtitle',
    'aac', 'ac3', 'eac3', 'dts', 'truehd', 'audio', 'stereo',
  };
  return names.contains(t);
}

/// What a track row shows: the language (from the file's language tag) first, then an informative title,
/// and the codec only when nothing else names the track. [detail] is the small second line.
({String title, String detail}) trackLabel(Track track) {
  final tag = track.language;
  final language = tag == null || tag.isEmpty || tag.toLowerCase() == 'und'
      ? null
      : playerLanguages.where((l) => l.matches(tag)).firstOrNull?.name ??
            tag.toUpperCase();
  final rawTitle = track.title?.trim();
  final title = rawTitle == null || _titleNamesCodec(rawTitle, track.codec)
      ? null
      : rawTitle;
  final String primary;
  if (title != null && language != null) {
    primary = title.toLowerCase().contains(language.toLowerCase())
        ? title
        : '$language — $title';
  } else {
    primary = title ?? language ?? track.codec ?? rawTitle ?? '';
  }
  final detail = <String>[
    if (tag != null && tag.isNotEmpty && tag.toLowerCase() != 'und')
      tag.toUpperCase(),
    if (track.codec != null) track.codec!,
  ].join(' · ');
  return (title: primary, detail: detail == primary ? '' : detail);
}

/// Normalizes a subtitle/audio codec name: `subrip`/`srt` compare equal.
String? normalizeTrackCodec(String? codec) {
  if (codec == null) return null;
  final lower = codec.toLowerCase();
  const srt = <String>{'subrip', 'srt'};
  if (srt.contains(lower)) return 'srt';
  return lower;
}

/// True when a track's title marks it as commentary or an audio-description
/// track. `Track` (contracts) carries no dedicated flag for either — this is
/// a title-text heuristic, the only signal Part 04's contract exposes; see
/// the phase report's "what still differs" section.
bool isCommentaryOrDescriptiveTrack(Track track) {
  final title = track.title?.toLowerCase() ?? '';
  return title.contains('commentary') ||
      title.contains('audio description') ||
      title.contains('described');
}

/// What the caller would like selected, in preference order (step 4):
/// exact requested track id; then same-language (quality/channels/codec are
/// not in the `Track` contract, so that tier degrades to a language+codec
/// match — see the phase report); then English; then the file's own
/// default; then the first valid, non-commentary/description track.
class TrackPreference {
  const TrackPreference({this.trackId, this.language, this.codec});

  final String? trackId;
  final String? language;
  final String? codec;
}

/// Ranks [candidates] per [TrackPreference.resolve]'s tiers. Pure and
/// synchronous so the ranking table can be tested without pumping a widget.
Track? resolveTrackPreference(
  List<Track> candidates,
  TrackPreference preference,
) {
  final eligible = candidates
      .where((track) => !isCommentaryOrDescriptiveTrack(track))
      .toList();
  if (eligible.isEmpty) return null;

  if (preference.trackId case final id?) {
    for (final track in eligible) {
      if (track.id == id) return track;
    }
  }

  final wantLanguage = normalizeTrackLanguage(preference.language);
  final wantCodec = normalizeTrackCodec(preference.codec);
  if (wantLanguage != null) {
    for (final track in eligible) {
      if (normalizeTrackLanguage(track.language) == wantLanguage &&
          (wantCodec == null ||
              normalizeTrackCodec(track.codec) == wantCodec)) {
        return track;
      }
    }
    for (final track in eligible) {
      if (normalizeTrackLanguage(track.language) == wantLanguage) return track;
    }
  }

  for (final track in eligible) {
    if (normalizeTrackLanguage(track.language) == 'en') return track;
  }

  for (final track in eligible) {
    if (track.isDefault) return track;
  }

  return eligible.first;
}

/// Audio/subtitle track panel. Optimistic selection: the UI updates
/// immediately and calls [controller]; on a `playback.track.selection_failed`
/// event the previous selection is restored, the panel stays open, the
/// failed row keeps focus, and the error is exposed to accessibility
/// (`Semantics.liveRegion`).
///
/// Source: player track panel row layout/selection-state look —
/// `evidence/part-04-rivulet/infuse-ref/tvos/IMG_8304.jpg` (subtitle popover,
/// checkmark on selected) and `IMG_8305-8306.jpg` (audio popover, single
/// pill) — see `evidence/part-04-rivulet/ch03-p05/` compares.
class TrackPanel extends StatefulWidget {
  const TrackPanel({
    required this.controller,
    required this.state,
    required this.dismiss,
    this.type,
    this.compact = false,
    this.showHeadings = true,
    this.closeOnSelection = false,
    this.embedded = false,
    this.showSyncControls,
    this.viewModel,
    this.onAddSubtitleFiles,
    super.key,
  });

  /// Lets the viewer pick their own subtitle file or zip: returns the staged
  /// files (empty when cancelled) or throws a user-facing error. Null hides
  /// the "Add subtitle file…" row.
  final Future<List<({String name, Uri uri})>> Function()? onAddSubtitleFiles;

  final PlaybackController controller;
  final PlaybackState state;
  final VoidCallback dismiss;
  final TrackType? type;
  final bool compact;
  final bool showHeadings;
  final bool closeOnSelection;
  final bool embedded;
  final bool? showSyncControls;
  final PlayerViewModel? viewModel;

  @override
  State<TrackPanel> createState() => _TrackPanelState();
}

class _TrackPanelState extends State<TrackPanel> {
  late TrackSelection _selection = widget.state.selected;
  TrackSelection? _pendingRevert;
  String? _failure;
  String? _failedRowKey;
  double _localSubtitleDelay = 0.0;
  double _localAudioDelay = 0.0;
  bool _delayBusy = false;
  StreamSubscription<PlaybackEvent>? _events;
  final FocusNode _initialFocusNode = FocusNode(debugLabel: 'track-initial');

  @override
  void initState() {
    super.initState();
    _events = widget.controller.events.listen(_onEvent);
    if (!widget.embedded) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_initialFocusNode.context != null &&
            _initialFocusNode.canRequestFocus) {
          _initialFocusNode.requestFocus();
          Scrollable.ensureVisible(
            _initialFocusNode.context!,
            alignment: 0.5,
          );
        }
      });
    }
  }

  @override
  void dispose() {
    _events?.cancel();
    _initialFocusNode.dispose();
    super.dispose();
  }

  void _onEvent(PlaybackEvent event) {
    if (event case PlaybackFailed(:final failure)
        when failure.code == 'playback.track.selection_failed') {
      setState(() {
        if (_pendingRevert case final revert?) _selection = revert;
        _pendingRevert = null;
        _failure = playerFailureMessage(failure, AppStrings.of(context));
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final tracks = widget.state.tracks;
    final showAudio = widget.type != TrackType.subtitle;
    final showSubtitle = widget.type != TrackType.audio;
    // Resolve the one initial focus target (selected track, or item 0 when
    // TrackChoice.auto / unmatched) so TrackPanel never leaves focus empty.
    String? initialAudioId;
    bool initialSubtitleOff = false;
    String? initialSubtitleId;
    if (!widget.embedded) {
      if (showAudio && tracks.audio.isNotEmpty) {
        final matched = tracks.audio
            .where((t) => _selection.audio == TrackChoice.specific(t.id))
            .firstOrNull;
        initialAudioId = (matched ?? tracks.audio.first).id;
      } else if (showSubtitle) {
        if (_selection.subtitle.mode == TrackSelectionMode.off) {
          initialSubtitleOff = true;
        } else {
          final matched = tracks.subtitle
              .where((t) => _selection.subtitle == TrackChoice.specific(t.id))
              .firstOrNull;
          if (matched != null) {
            initialSubtitleId = matched.id;
          } else {
            initialSubtitleOff = true;
          }
        }
      }
    }
    return ListView(
      key: const ValueKey<String>('track-panel-list'),
      shrinkWrap: widget.closeOnSelection || widget.embedded,
      physics: widget.embedded ? const NeverScrollableScrollPhysics() : null,
      padding: widget.closeOnSelection ? EdgeInsets.zero : null,
      children: <Widget>[
        if (showAudio && widget.showHeadings)
          _SectionHeader(
            label: AppStrings.of(context).player_audio,
            tokens: tokens,
          ),
        if (showAudio)
          for (final track in tracks.audio)
            _TrackRow(
              key: ValueKey<String>('track-${track.id}'),
              track: track,
              compact: widget.compact,
              selected: _selection.audio == TrackChoice.specific(track.id),
              failed: _failedRowKey == track.id,
              autofocus: initialAudioId == track.id,
              focusNode: initialAudioId == track.id ? _initialFocusNode : null,
              onTap: () => _select(track.id, isAudio: true),
            ),
        if (showAudio && _showSyncControls)
          _buildSyncDelayRow(
            context: context,
            tokens: tokens,
            subtitle: false,
          ),
        if (widget.type == null) const SizedBox(height: RivuletSpacing.s12),
        if (showSubtitle && widget.showHeadings)
          _SectionHeader(
            label: AppStrings.of(context).player_subtitles,
            tokens: tokens,
          ),
        if (showSubtitle && widget.onAddSubtitleFiles != null)
          PanelRow(
            key: const ValueKey<String>('subtitle-add-file'),
            compact: widget.compact,
            selected: false,
            onTap: _adding ? null : _addFiles,
            tokens: tokens,
            child: Row(
              children: <Widget>[
                SizedBox(
                  width: 28,
                  child: Icon(
                    PhosphorIconsRegular.plus,
                    size: 22,
                    color: PanelRow.foregroundColor(tokens, selected: false),
                  ),
                ),
                Expanded(
                  child: AppText(
                    AppStrings.of(context).player_addSubtitleFile,
                    style: tokens.typeStyles.panelRow.copyWith(
                      color: PanelRow.foregroundColor(tokens, selected: false),
                      fontSize: widget.compact ? 16 : null,
                    ),
                  ),
                ),
              ],
            ),
          ),
        if (_failure case final message?)
          Padding(
            padding: const EdgeInsets.only(top: RivuletSpacing.s12),
            child: Semantics(
              liveRegion: true,
              child: AppText(
                key: const ValueKey<String>('track-selection-failure'),
                message,
                style: TextStyle(color: tokens.colors.danger),
              ),
            ),
          ),
        if (showSubtitle)
          _SubtitleOffRow(
            compact: widget.compact,
            selected: _selection.subtitle.mode == TrackSelectionMode.off,
            autofocus: initialSubtitleOff,
            focusNode: initialSubtitleOff ? _initialFocusNode : null,
            onTap: () => _selectSubtitleOff(),
            tokens: tokens,
          ),
        if (showSubtitle)
          for (final track in tracks.subtitle)
            _TrackRow(
              key: ValueKey<String>('track-${track.id}'),
              track: track,
              compact: widget.compact,
              selected: _selection.subtitle == TrackChoice.specific(track.id),
              failed: _failedRowKey == track.id,
              autofocus: initialSubtitleId == track.id,
              focusNode:
                  initialSubtitleId == track.id ? _initialFocusNode : null,
              onTap: () => _select(track.id, isAudio: false),
            ),
        if (showSubtitle && _showSyncControls)
          _buildSyncDelayRow(
            context: context,
            tokens: tokens,
            subtitle: true,
          ),
      ],
    );
  }

  bool get _showSyncControls =>
      widget.showSyncControls ??
      (widget.viewModel != null && !widget.compact && !widget.embedded);

  double _currentDelay({required bool subtitle}) {
    final vm = widget.viewModel;
    if (vm != null) {
      return subtitle ? vm.subtitleDelaySeconds : vm.audioDelaySeconds;
    }
    return subtitle ? _localSubtitleDelay : _localAudioDelay;
  }

  Future<void> _stepDelay({required bool subtitle, required double delta}) async {
    if (_delayBusy) return;
    setState(() {
      _delayBusy = true;
      _failure = null;
    });
    try {
      final vm = widget.viewModel;
      if (vm != null) {
        if (subtitle) {
          await vm.adjustSubtitleDelay(delta);
        } else {
          await vm.adjustAudioDelay(delta);
        }
      } else {
        final limit = subtitle
            ? PlayerViewModel.maxSubtitleDelaySeconds
            : PlayerViewModel.maxAudioDelaySeconds;
        final current = subtitle ? _localSubtitleDelay : _localAudioDelay;
        final next = (((current + delta).clamp(-limit, limit)) * 100).round() / 100;
        final duration = Duration(milliseconds: (next * 1000).round());
        if (subtitle) {
          await widget.controller.setSubtitleDelay(duration);
          _localSubtitleDelay = next;
        } else {
          await widget.controller.setAudioDelay(duration);
          _localAudioDelay = next;
        }
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _failure = error is PlaybackFailure
              ? playerFailureMessage(error, AppStrings.of(context))
              : error.toString(),
        );
      }
    } finally {
      if (mounted) setState(() => _delayBusy = false);
    }
  }

  Future<void> _resetDelay({required bool subtitle}) async {
    if (_delayBusy) return;
    setState(() {
      _delayBusy = true;
      _failure = null;
    });
    try {
      final vm = widget.viewModel;
      if (vm != null) {
        if (subtitle) {
          await vm.setSubtitleDelaySeconds(0.0);
        } else {
          await vm.setAudioDelaySeconds(0.0);
        }
      } else {
        if (subtitle) {
          await widget.controller.setSubtitleDelay(Duration.zero);
          _localSubtitleDelay = 0.0;
        } else {
          await widget.controller.setAudioDelay(Duration.zero);
          _localAudioDelay = 0.0;
        }
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _failure = error is PlaybackFailure
              ? playerFailureMessage(error, AppStrings.of(context))
              : error.toString(),
        );
      }
    } finally {
      if (mounted) setState(() => _delayBusy = false);
    }
  }

  Widget _buildSyncDelayRow({
    required BuildContext context,
    required RivuletTokens tokens,
    required bool subtitle,
  }) {
    final strings = AppStrings.of(context);
    final vm = widget.viewModel;
    final listenable = vm == null
        ? null
        : (subtitle ? vm.subtitleDelay : vm.audioDelay);
    final step = subtitle ? 0.5 : 0.1;
    final limit = subtitle
        ? PlayerViewModel.maxSubtitleDelaySeconds
        : PlayerViewModel.maxAudioDelaySeconds;
    final prefix = subtitle ? 'track-panel-subtitle-delay' : 'track-panel-audio-delay';
    final label = subtitle
        ? strings.player_subtitleSyncDelay
        : strings.player_audioSyncDelay;
    final stepLabel = subtitle ? '0.5s' : '0.1s';

    Widget buildRow(double value) {
      final sign = value > 0 ? '+' : '';
      final formatted = '$sign${value.toStringAsFixed(1)}';
      return Padding(
        key: ValueKey<String>(prefix),
        padding: const EdgeInsets.only(top: RivuletSpacing.s8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: AppText(
                    label,
                    style: tokens.typeStyles.label,
                  ),
                ),
                AppText(
                  strings.player_syncOffsetSeconds(formatted),
                  key: ValueKey<String>('$prefix-value'),
                  style: tokens.typeStyles.panelRowCaption,
                ),
              ],
            ),
            const SizedBox(height: RivuletSpacing.s4),
            Wrap(
              spacing: RivuletSpacing.s8,
              runSpacing: RivuletSpacing.s4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                FocusRing(
                  child: OutlinedButton(
                    key: ValueKey<String>('$prefix-minus'),
                    onPressed: _delayBusy || value <= -limit
                        ? null
                        : () => unawaited(_stepDelay(subtitle: subtitle, delta: -step)),
                    child: Text('-$stepLabel'),
                  ),
                ),
                FocusRing(
                  child: OutlinedButton(
                    key: ValueKey<String>('$prefix-plus'),
                    onPressed: _delayBusy || value >= limit
                        ? null
                        : () => unawaited(_stepDelay(subtitle: subtitle, delta: step)),
                    child: Text('+$stepLabel'),
                  ),
                ),
                FocusRing(
                  child: TextButton(
                    key: ValueKey<String>('$prefix-reset'),
                    onPressed: _delayBusy
                        ? null
                        : () => unawaited(_resetDelay(subtitle: subtitle)),
                    child: AppText(strings.player_reset),
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    }

    if (listenable != null) {
      return ValueListenableBuilder<double>(
        valueListenable: listenable,
        builder: (_, value, _) => buildRow(value),
      );
    }
    return buildRow(_currentDelay(subtitle: subtitle));
  }

  bool _adding = false;

  /// Adds every picked subtitle to the playback; the first one added becomes
  /// the active subtitle (later ones are only listed).
  Future<void> _addFiles() async {
    final strings = AppStrings.of(context);
    setState(() {
      _adding = true;
      _failure = null;
    });
    try {
      final files = await widget.onAddSubtitleFiles!();
      if (files.isEmpty || !mounted) return;
      final selection = await addAndSelectSubtitles(
        widget.controller,
        files,
        strings,
      );
      if (mounted) setState(() => _selection = selection);
    } catch (error) {
      if (mounted) {
        setState(
          () => _failure = error is PlaybackFailure
              ? playerFailureMessage(error, AppStrings.of(context))
              : error.toString(),
        );
      }
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  Future<void> _applySelection(TrackSelection selection) async {
    try {
      await widget.controller.selectTrack(selection);
      if (!mounted || _failure != null) return;
      _pendingRevert = null;
      if (widget.closeOnSelection) widget.dismiss();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        if (_pendingRevert case final revert?) _selection = revert;
        _pendingRevert = null;
        _failure = error is PlaybackFailure
            ? playerFailureMessage(error, AppStrings.of(context))
            : AppStrings.of(context)
                  .player_unableToSelectTrack(error.toString());
      });
    }
  }

  void _selectSubtitleOff() {
    _pendingRevert = _selection;
    setState(() {
      _selection = TrackSelection(
        video: _selection.video,
        audio: _selection.audio,
        subtitle: const TrackChoice.off(),
      );
      _failure = null;
      _failedRowKey = null;
    });
    unawaited(_applySelection(_selection));
  }

  void _select(String trackId, {required bool isAudio}) {
    _pendingRevert = _selection;
    final choice = TrackChoice.specific(trackId);
    setState(() {
      _selection = isAudio
          ? TrackSelection(
              video: _selection.video,
              audio: choice,
              subtitle: _selection.subtitle,
            )
          : TrackSelection(
              video: _selection.video,
              audio: _selection.audio,
              subtitle: choice,
            );
      _failure = null;
      _failedRowKey = trackId;
    });
    unawaited(_applySelection(_selection));
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.label, required this.tokens});

  final String label;
  final RivuletTokens tokens;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: RivuletSpacing.s8),
    child: AppText(label, style: tokens.typeStyles.label),
  );
}

class _SubtitleOffRow extends StatelessWidget {
  const _SubtitleOffRow({
    required this.selected,
    this.compact = false,
    required this.autofocus,
    this.focusNode,
    required this.onTap,
    required this.tokens,
  });

  final bool selected;
  final bool compact;
  final bool autofocus;
  final FocusNode? focusNode;
  final VoidCallback onTap;
  final RivuletTokens tokens;

  @override
  Widget build(BuildContext context) {
    final fg = PanelRow.foregroundColor(tokens, selected: selected);
    return PanelRow(
      compact: compact,
      key: const ValueKey<String>('subtitle-off'),
      autofocus: autofocus,
      focusNode: focusNode,
      selected: selected,
      onTap: onTap,
      tokens: tokens,
      child: Row(
        children: <Widget>[
          SizedBox(
            width: 28,
            child: selected
                ? Icon(
                    PhosphorIconsRegular.check,
                    color: MediaQuery.highContrastOf(context)
                        ? fg
                        : tokens.colors.accentHighlight,
                    size: 22,
                  )
                : null,
          ),
          Expanded(
            child: AppText(
              AppStrings.of(context).common_off,
              style: tokens.typeStyles.panelRow.copyWith(
                color: fg,
                fontSize: compact ? 16 : null,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TrackRow extends StatelessWidget {
  const _TrackRow({
    required this.track,
    required this.selected,
    this.compact = false,
    required this.failed,
    required this.autofocus,
    this.focusNode,
    required this.onTap,
    super.key,
  });

  final Track track;
  final bool selected;
  final bool compact;
  final bool failed;
  final bool autofocus;
  final FocusNode? focusNode;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = RivuletTokens.of(context);
    final fg = PanelRow.foregroundColor(tokens, selected: selected && !failed);
    final label = trackLabel(track);
    final details = label.detail;
    return PanelRow(
      compact: compact,
      autofocus: autofocus,
      focusNode: focusNode,
      selected: selected,
      failed: failed,
      onTap: onTap,
      tokens: tokens,
      child: Row(
        children: <Widget>[
          SizedBox(
            width: 28,
            child: selected
                ? Icon(
                    PhosphorIconsRegular.check,
                    color: failed || MediaQuery.highContrastOf(context)
                        ? fg
                        : tokens.colors.accentHighlight,
                    size: 22,
                  )
                : null,
          ),
          Expanded(
            // Compact rows (the player's menus) keep the detail on the title's
            // own line so a row is one line tall and more of them fit.
            child: compact
                ? Row(
                    children: <Widget>[
                      Flexible(
                        child: AppText.content(
                          label.title.isEmpty ? details : label.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: tokens.typeStyles.panelRow.copyWith(
                            color: fg,
                            fontSize: 16,
                          ),
                        ),
                      ),
                      if (label.title.isNotEmpty && details.isNotEmpty)
                        Flexible(
                          child: Padding(
                            padding: const EdgeInsetsDirectional.only(
                              start: RivuletSpacing.s8,
                            ),
                            child: AppText.content(
                              details,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: tokens.typeStyles.panelRowCaption.copyWith(
                                color: fg.withValues(alpha: 0.7),
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      AppText.content(
                        label.title.isEmpty ? details : label.title,
                        style: tokens.typeStyles.panelRow.copyWith(color: fg),
                      ),
                      if (label.title.isNotEmpty && details.isNotEmpty)
                        AppText.content(
                          details,
                          style: tokens.typeStyles.panelRowCaption.copyWith(
                            color: fg.withValues(alpha: 0.7),
                          ),
                        ),
                    ],
                  ),
          ),
          if (track.isDefault)
            Padding(
              padding: const EdgeInsets.only(left: RivuletSpacing.s8),
              child: _Badge(
                label: AppStrings.of(context).player_defaultBadge,
                tokens: tokens,
                foreground: fg,
              ),
            ),
        ],
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({
    required this.label,
    required this.tokens,
    required this.foreground,
  });

  final String label;
  final RivuletTokens tokens;
  final Color foreground;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      border: Border.all(color: foreground.withValues(alpha: 0.5)),
      borderRadius: BorderRadius.circular(RivuletRadius.xs),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: RivuletSpacing.s8, vertical: RivuletSpacing.s4),
      child: AppText(
        label,
        style: tokens.typeStyles.caption.copyWith(
          color: foreground.withValues(alpha: 0.8),
        ),
      ),
    ),
  );
}

/// Adds every file as an external subtitle; the first one added becomes the
/// active subtitle (later ones are only listed). Returns the new selection.
Future<TrackSelection> addAndSelectSubtitles(
  PlaybackController controller,
  List<({String name, Uri uri})> files,
  AppStrings strings,
) async {
  final known = {for (final t in controller.currentState.tracks.subtitle) t.id};
  for (final file in files) {
    await controller.addExternalSubtitle(file.uri, title: file.name);
  }
  final added = controller.currentState.tracks.subtitle
      .where((t) => !known.contains(t.id))
      .firstOrNull;
  if (added == null) throw StateError(strings.player_subtitleNotAdded);
  final current = controller.currentState.selected;
  final selection = TrackSelection(
    video: current.video,
    audio: current.audio,
    subtitle: TrackChoice.specific(added.id),
  );
  await controller.selectTrack(selection);
  return selection;
}
