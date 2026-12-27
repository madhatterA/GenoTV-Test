import '../theme/rivulet_tokens.dart';
import '../l10n_gen/app_strings.dart';

import 'dart:math' as math;

import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/material.dart';

/// A Plex chapter/intro/credits/commercial band on the rail.
///
/// Source: `PlexMarker` usage in
/// `research/Rivulet/Rivulet/Views/Player/UIKit/PlayerProgressBarView.swift:796-812`.
enum ProgressMarkerKind { intro, credits, commercial }

class ProgressMarker {
  const ProgressMarker({
    required this.kind,
    required this.start,
    required this.end,
  });

  final ProgressMarkerKind kind;
  final Duration start;
  final Duration end;

  /// `PlayerProgressBarView.color(for:)` — intro blue, credits purple,
  /// commercial yellow, all at 0.85 alpha.
  /// Source: `PlayerProgressBarView.swift:78-86`.
  Color color(Brightness _) => switch (kind) {
    ProgressMarkerKind.intro => const Color(0xD9007AFF), // systemBlue @ .85
    ProgressMarkerKind.credits => const Color(0xD9AF52DE), // systemPurple @ .85
    ProgressMarkerKind.commercial => const Color(
      0xD9FFCC00,
    ), // systemYellow @ .85
  };
}

/// A named chapter, used only to derive the scrub readout's uppercase
/// eyebrow ("CHAPTER n · NAME").
/// Source: `chapterEyebrowText(at:)`, `PlayerProgressBarView.swift:739-751`.
class ProgressChapter {
  const ProgressChapter({required this.start, this.end, this.name});

  final Duration start;
  final Duration? end;
  final String? name;
}

/// Rail metrics, all cited to
/// `research/Rivulet/Rivulet/Views/Player/UIKit/PlayerProgressBarView.swift`.
class _Metrics {
  static const double trackHeight = 10; // Metrics.trackHeight:62
  static const double scrubTrackHeight = 14; // Metrics.scrubTrackHeight:63
  static const double labelBandSpacing = 14; // Metrics.labelBandSpacing:64
  static const double thumbnailWidth = 288; // Metrics.thumbnailWidth:65
  static const double thumbnailHeight = 162; // Metrics.thumbnailHeight:66
  static const double thumbnailGap = 20; // Metrics.thumbnailGap:67
  static const double thumbnailReadoutGap =
      12; // Metrics.thumbnailReadoutGap:68
  static const double endsAtGap = 24; // Metrics.endsAtGap:69
  static const double wheelRingDiameter = 44; // Metrics.wheelRingDiameter:70
  static const double wheelRingBorderWidth =
      3; // Metrics.wheelRingBorderWidth:71
  static const double wheelDotDiameter = 6; // Metrics.wheelDotDiameter:72
  static const double wheelRingGap = 16; // Metrics.wheelRingGap:73

  static const double handleRest = 26; // update(...):402 (rest)
  static const double handleEmphasis = 32; // update(...):402 (scrubEmphasis)
  static const double handlePausedRest = 22; // update(...):402 (pausedAtRest)
  static const double handleRingInset = 6; // update(...):404,595,636

  static const double readoutTimecodeSize = 50; // readoutTimecodeLabel:233
  static const double currentTimeSize = 22; // currentTimeLabel:186
  static const double remainingTimeSize = 22; // remainingTimeLabel:189
  static const double endsAtSize = 17; // endsAtLabel:193

  static const Duration animation = Duration(
    milliseconds: 150,
  ); // update(...):373
}

/// The scrub rail: progress bar with a filmstrip preview above it.
///
/// Port of `PlayerProgressBarView`
/// (`research/Rivulet/Rivulet/Views/Player/UIKit/PlayerProgressBarView.swift`).
/// This widget owns geometry/painting/labels/scrub-overlay layout and the
/// horizontal drag gesture; it does not own BIF fetching or JPEG decoding
/// (see [BifThumbnailIndex] / `ThumbnailPreviewController` — a caller wires
/// [onScrubUpdate] to request a frame and passes the decoded result back in
/// [thumbnail]).
class ProgressRail extends StatefulWidget {
  const ProgressRail({
    required this.position,
    required this.duration,
    this.bufferedAhead = Duration.zero,
    this.downloadedRanges = const <({double start, double end})>[],
    this.markers = const <ProgressMarker>[],
    this.chapters = const <ProgressChapter>[],
    this.showChapterMarkers = false,
    this.isPaused = false,
    this.isSkeleton = false,
    this.focusEmphasis = false,
    this.isWheelScrubbing = false,
    this.isExternalScrubbing = false,
    this.previewPosition,
    this.thumbnail,
    this.onScrubStart,
    this.onScrubUpdate,
    this.onScrubEnd,
    this.now,
    this.playerChrome = false,
    this.elapsedUnderPlayhead = false,
    this.labelSize,
    this.hoverPreview = false,
    super.key,
  });

  final Duration position;
  final Duration duration;
  final Duration bufferedAhead;

  /// Normalized `[0, 1]` byte ranges downloaded by transport (`StreamHandle.available`),
  /// painted separately from mpv's [bufferedAhead] demuxer cache.
  final List<({double start, double end})> downloadedRanges;
  final List<ProgressMarker> markers;
  final List<ProgressChapter> chapters;

  /// When true, renders subtle chapter tick dividers along the rail and shows
  /// the active chapter title tooltip while scrubbing/hovering.
  final bool showChapterMarkers;

  /// Dims the fill/handle at rest (2a spec). Source: `setPausedDim`,
  /// `PlayerProgressBarView.swift:572-599`.
  final bool isPaused;

  /// Loading placeholder: locked geometry, `--:--` labels, shimmer track,
  /// no fill/handle/markers. Source: `setSkeleton`,
  /// `PlayerProgressBarView.swift:509-533`.
  final bool isSkeleton;

  /// True while a rail button's focus proxy holds focus without actively
  /// scrubbing — folds into the same grow-and-brighten emphasis as active
  /// scrubbing. Source: `setFocusEmphasis`,
  /// `PlayerProgressBarView.swift:601-644`.
  final bool focusEmphasis;

  /// True while a circular clickpad rotation drives the scrub — shows the
  /// orbiting wheel indicator beside the readout.
  /// Source: `layoutWheelIndicator`, `PlayerProgressBarView.swift:753-793`.
  final bool isWheelScrubbing;

  /// True while keyboard, D-pad, shuttle, or Siri touch swipe is actively
  /// scrubbing to [previewPosition] so the timecode readout + thumbnail card
  /// render and the live playhead stays visible as the ghost bar.
  final bool isExternalScrubbing;

  /// External preview target time during remote/keyboard/swipe scrubbing.
  final Duration? previewPosition;

  /// The last decoded BIF frame for the current scrub position, or `null`
  /// before the first one has arrived — retained by the caller across
  /// scrub ticks so this widget never has to gate on a load in flight.
  /// Source: `PlayerProgressBarView.swift:446-455`.
  final ImageProvider? thumbnail;

  final VoidCallback? onScrubStart;

  /// Fired continuously with the pointer-tracked scrub time, in real time
  /// (never coalesced/debounced by this widget) so a caller can drive a
  /// thumbnail request per tick.
  final ValueChanged<Duration>? onScrubUpdate;

  /// Fired once, with the final scrub time, when the drag ends — the
  /// caller is expected to seek here (this widget performs no seek itself).
  final ValueChanged<Duration>? onScrubEnd;

  /// Clock used to compute the "Ends at" wall-clock label — injectable so
  /// goldens/tests are deterministic instead of racing the real time of
  /// day. Defaults to [DateTime.now].
  final DateTime Function()? now;
  final bool playerChrome;
  final bool elapsedUnderPlayhead;
  final double? labelSize;

  /// Desktop pointer: hovering the rail shows the time + thumbnail card
  /// (drives [onScrubUpdate] for the frame request; no seek, no scrub state).
  final bool hoverPreview;

  @override
  State<ProgressRail> createState() => _ProgressRailState();
}

class _ProgressRailState extends State<ProgressRail> {
  Duration? _scrubTime;
  Duration? _hoverTime;
  double _dragPixels = 0;
  Offset? _tapDown;
  bool _dragged = false;

  bool get _isScrubbing => _scrubTime != null;

  void _startDrag(double localX, double width) {
    if (widget.duration <= Duration.zero || widget.isSkeleton) return;
    _dragPixels = localX;
    _dragged = true;
    final fraction = (localX / width).clamp(0.0, 1.0);
    setState(() {
      _scrubTime = widget.duration * fraction;
    });
    widget.onScrubStart?.call();
    widget.onScrubUpdate?.call(_scrubTime!);
  }

  void _updateDrag(double deltaX, double width) {
    if (!_isScrubbing) return;
    _dragPixels += deltaX;
    final fraction = (_dragPixels / width).clamp(0.0, 1.0);
    final time = widget.duration * fraction;
    setState(() => _scrubTime = time);
    widget.onScrubUpdate?.call(time);
  }

  void _tapSeek(double localX, double width) {
    _startDrag(localX, width);
    _dragged = false;
    _endDrag();
  }

  void _hover(double localX, double width) {
    if (!widget.hoverPreview ||
        _isScrubbing ||
        widget.duration <= Duration.zero ||
        widget.isSkeleton ||
        width <= 0) {
      return;
    }
    final time = widget.duration * (localX / width).clamp(0.0, 1.0);
    setState(() => _hoverTime = time);
    widget.onScrubUpdate?.call(time);
  }

  void _hoverExit() {
    if (_hoverTime != null) setState(() => _hoverTime = null);
  }

  void _endDrag() {
    final time = _scrubTime;
    if (time == null) return;
    setState(() => _scrubTime = null);
    widget.onScrubEnd?.call(time);
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final duration = widget.duration;
    final externalScrub =
        widget.isExternalScrubbing && widget.previewPosition != null;
    final activeScrub = _isScrubbing || externalScrub;
    final displayTime = _isScrubbing
        ? _scrubTime!
        : externalScrub
        ? widget.previewPosition!
        : (widget.previewPosition ?? widget.position);
    final overlayTime =
        _scrubTime ?? (externalScrub ? widget.previewPosition : null) ?? _hoverTime;
    final overlayProgress = overlayTime != null && duration > Duration.zero
        ? (overlayTime.inMicroseconds / duration.inMicroseconds).clamp(0.0, 1.0)
        : 0.0;
    final progress = duration > Duration.zero
        ? (displayTime.inMicroseconds / duration.inMicroseconds).clamp(0.0, 1.0)
        : 0.0;
    final currentProgress = duration > Duration.zero
        ? (widget.position.inMicroseconds / duration.inMicroseconds).clamp(
            0.0,
            1.0,
          )
        : 0.0;

    final scrubEmphasis = activeScrub || widget.focusEmphasis;
    final pausedAtRest =
        widget.isPaused && !activeScrub && !widget.focusEmphasis;
    final trackHeight = widget.playerChrome
        ? (scrubEmphasis ? 7.0 : 5.0)
        : scrubEmphasis
        ? _Metrics.scrubTrackHeight
        : _Metrics.trackHeight;

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        return Semantics(
          label: AppStrings.of(context).player_playbackPosition,
          child: Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              Column(
                key: const ValueKey<String>('progress-rail'),
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  MouseRegion(
                    onHover: (e) => _hover(e.localPosition.dx, width),
                    onExit: (_) => _hoverExit(),
                    child: Listener(
                      onPointerDown: (e) {
                        _tapDown = e.localPosition;
                        _dragged = false;
                      },
                      onPointerUp: (e) {
                        final down = _tapDown;
                        _tapDown = null;
                        // A press that never became a drag is a tap/click.
                        if (!_dragged &&
                            down != null &&
                            (e.localPosition - down).distance < kTouchSlop) {
                          _tapSeek(e.localPosition.dx, width);
                        }
                      },
                      child: GestureDetector(
                        key: const ValueKey<String>('progress-rail-track'),
                        behavior: HitTestBehavior.opaque,
                        onHorizontalDragStart: (d) =>
                            _startDrag(d.localPosition.dx, width),
                        onHorizontalDragUpdate: (d) =>
                            _updateDrag(d.delta.dx, width),
                        onHorizontalDragEnd: (_) => _endDrag(),
                        child: SizedBox(
                          height:
                              _Metrics.handleEmphasis +
                              _Metrics.handleRingInset * 2,
                          width: double.infinity,
                          child: RepaintBoundary(
                            child: CustomPaint(
                              size: Size(
                                width,
                                _Metrics.handleEmphasis +
                                    _Metrics.handleRingInset * 2,
                              ),
                              painter: _ProgressRailPainter(
                                progress: progress,
                                currentProgress: currentProgress,
                                trackHeight: trackHeight,
                                isScrubbing: activeScrub,
                                scrubEmphasis: scrubEmphasis,
                                pausedAtRest: pausedAtRest,
                                isSkeleton: widget.isSkeleton,
                                markers: widget.markers,
                                chapters: widget.showChapterMarkers
                                    ? widget.chapters
                                    : const <ProgressChapter>[],
                                downloadedRanges: widget.downloadedRanges,
                                duration: duration,
                                bufferedAhead: widget.bufferedAhead,
                                position: widget.position,
                                brightness: Theme.of(context).brightness,
                                playerChrome: widget.playerChrome,
                                accentColor: RivuletTokens.of(context)
                                    .colors
                                    .accent,
                                handleColor: RivuletTokens.of(context)
                                    .colors
                                    .textPrimary,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  SizedBox(
                    height: widget.playerChrome
                        ? RivuletSpacing.s4
                        : _Metrics.labelBandSpacing,
                  ),
                  RepaintBoundary(
                    child: _RailLabels(
                      displayTime: displayTime,
                      duration: duration,
                      isSkeleton: widget.isSkeleton,
                      isScrubbing: activeScrub,
                      now: widget.now ?? DateTime.now,
                      showEndsAt: !widget.playerChrome,
                      elapsedUnderPlayhead: widget.elapsedUnderPlayhead,
                      fraction: progress,
                      labelSize: widget.labelSize,
                    ),
                  ),
                ],
              ),
              if (!widget.isSkeleton)
                Positioned.fill(
                  child: IgnorePointer(
                    child: AnimatedOpacity(
                      key: const ValueKey<String>('scrub-overlay-fade'),
                      opacity: overlayTime != null ? 1 : 0,
                      // One-clock rule (`PlayerProgressBarView.swift:24-28`):
                      // the readout/thumbnail fade with the scrub state,
                      // never a separate animator; reduced motion snaps.
                      // ponytail: fades in on entry only (no exit fade —
                      // the overlay unmounts the instant scrubbing ends,
                      // since nothing needs to keep painting once hidden);
                      // add a mirrored exit fade if a future pass needs one.
                      duration: reduceMotion
                          ? Duration.zero
                          : _Metrics.animation,
                      child: overlayTime != null
                          ? Stack(
                              clipBehavior: Clip.none,
                              children: _buildScrubOverlay(
                                width: width,
                                progress: overlayProgress,
                                displayTime: overlayTime,
                                railBottomInset:
                                    _Metrics.labelBandSpacing +
                                    _labelsHeight() +
                                    (_Metrics.handleEmphasis +
                                        _Metrics.handleRingInset * 2),
                              ),
                            )
                          : const SizedBox.shrink(),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  double _labelsHeight() => _Metrics.currentTimeSize + 6;

  /// Positions the oversized readout, the trickplay thumbnail card, and (if
  /// active) the wheel indicator above the rail's own rest geometry —
  /// clamped horizontally to the rail's own bounds, per
  /// `layoutScrubOverlay(...)` (`PlayerProgressBarView.swift:678-732`).
  List<Widget> _buildScrubOverlay({
    required double width,
    required double progress,
    required Duration displayTime,
    required double railBottomInset,
  }) {
    final playheadX = width * progress;
    final timecode = formatProgressTime(displayTime);

    final readoutWidth = timecode.length * (_Metrics.readoutTimecodeSize * 0.62);
    final readoutHeight = _Metrics.readoutTimecodeSize;

    final halfReadout = readoutWidth / 2;
    final clampedCenter = playheadX
        .clamp(halfReadout, math.max(halfReadout, width - halfReadout))
        .toDouble();

    final halfThumb = _Metrics.thumbnailWidth / 2;
    final thumbCenterX = playheadX
        .clamp(halfThumb, math.max(halfThumb, width - halfThumb))
        .toDouble();

    // Stacking order: `PlayerProgressBarView.swift:709-726` puts the
    // timecode readout directly above the rail (gap 20) and the thumbnail
    // above THAT (gap 12) — thumbnail topmost. Every Infuse reference this
    // phase was told to match visually
    // (`evidence/part-04-rivulet/infuse-ref/macos/macos_2.png`) shows the
    // opposite stacking: timecode topmost, thumbnail directly above the
    // rail. Geometry (sizes/gaps) stays exactly as cited; only which
    // element occupies which slot is flipped, per the brief's instruction
    // that infuse-ref is the primary visual authority for player phases.
    // See the phase report's "what still differs" section.
    final thumbBottom = railBottomInset + _Metrics.thumbnailGap;
    // No picture, no box: the readout drops onto the rail's gap instead.
    final hasThumb = widget.thumbnail != null;
    final readoutBottom = hasThumb
        ? thumbBottom + _Metrics.thumbnailHeight + _Metrics.thumbnailReadoutGap
        : thumbBottom;

    final chapterTitle = widget.showChapterMarkers
        ? chapterTitleAt(widget.chapters, displayTime)
        : null;
    const chapterTooltipWidth = 220.0;
    const chapterTooltipHalf = chapterTooltipWidth / 2;
    final chapterTooltipLeft = (playheadX - chapterTooltipHalf)
        .clamp(0.0, math.max(0.0, width - chapterTooltipWidth))
        .toDouble();
    final chapterTooltipBottom =
        readoutBottom + readoutHeight + RivuletSpacing.s8;

    final widgets = <Widget>[
      if (hasThumb)
        Positioned(
          left: thumbCenterX - halfThumb,
          bottom: thumbBottom,
          child: _ThumbnailCard(image: widget.thumbnail),
        ),
      if (chapterTitle != null)
        Positioned(
          left: chapterTooltipLeft,
          bottom: chapterTooltipBottom,
          width: chapterTooltipWidth,
          child: Text(
            chapterTitle,
            key: const ValueKey<String>('rail-chapter-tooltip'),
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: Colors.white.withValues(alpha: 0.9),
            ),
          ),
        ),
      Positioned(
        left: clampedCenter - halfReadout,
        bottom: readoutBottom,
        width: readoutWidth,
        child: _ReadoutLabel(timecode: timecode),
      ),
    ];

    if (widget.isWheelScrubbing) {
      widgets.add(
        _buildWheelIndicator(
          progress: progress,
          calloutCenterX: clampedCenter,
          calloutBottom: readoutBottom,
          calloutHalfWidth: halfReadout,
          calloutHeight: readoutHeight,
          width: width,
        ),
      );
    }

    return widgets;
  }

  /// `layoutWheelIndicator`, `PlayerProgressBarView.swift:760-793`: the
  /// ring sits beside the readout (right, or left if that would clip), and
  /// the dot orbits it at `angle = progress * 4π` — two full laps.
  Widget _buildWheelIndicator({
    required double progress,
    required double calloutCenterX,
    required double calloutBottom,
    required double calloutHalfWidth,
    required double calloutHeight,
    required double width,
  }) {
    final ringRadius = _Metrics.wheelRingDiameter / 2;
    final preferredCenterX =
        calloutCenterX + calloutHalfWidth + _Metrics.wheelRingGap + ringRadius;
    final ringCenterX = preferredCenterX + ringRadius > width
        ? calloutCenterX - calloutHalfWidth - _Metrics.wheelRingGap - ringRadius
        : preferredCenterX;
    final ringCenterBottom = calloutBottom + calloutHeight / 2 - ringRadius;

    final angle = progress * 4 * math.pi;
    final dotRadius = _Metrics.wheelDotDiameter / 2;
    final dotOffsetX = math.sin(angle) * ringRadius;
    final dotOffsetBottom = math.cos(angle) * ringRadius;

    return Positioned(
      key: const ValueKey<String>('wheel-indicator'),
      left: ringCenterX - ringRadius,
      bottom: ringCenterBottom,
      child: SizedBox(
        width: _Metrics.wheelRingDiameter,
        height: _Metrics.wheelRingDiameter,
        child: Stack(
          clipBehavior: Clip.none,
          children: <Widget>[
            Container(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: Colors.white.withValues(alpha: 0.3),
                  width: _Metrics.wheelRingBorderWidth,
                ),
              ),
            ),
            Positioned(
              left: ringRadius + dotOffsetX - dotRadius,
              top: ringRadius - dotOffsetBottom - dotRadius,
              child: Container(
                width: _Metrics.wheelDotDiameter,
                height: _Metrics.wheelDotDiameter,
                decoration: const BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.white,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Resolves the active chapter title at [time], or `null` when [chapters] is
/// empty or no chapter starts at or before [time].
String? chapterTitleAt(List<ProgressChapter> chapters, Duration time) {
  if (chapters.isEmpty) return null;
  ProgressChapter? active;
  var activeIndex = -1;
  for (var i = 0; i < chapters.length; i++) {
    final chapter = chapters[i];
    if (chapter.start <= time &&
        (chapter.end == null || time < chapter.end!)) {
      if (active == null || chapter.start >= active.start) {
        active = chapter;
        activeIndex = i;
      }
    }
  }
  if (active == null) return null;
  final trimmed = active.name?.trim();
  if (trimmed != null && trimmed.isNotEmpty) return trimmed;
  return 'Chapter ${activeIndex + 1}';
}

/// `formatTime(_:)`, `PlayerProgressBarView.swift:814-824`: `h:mm:ss` when
/// hours exist, else `m:ss`.
String formatProgressTime(Duration value) {
  if (value.isNegative) return '0:00';
  final totalSeconds = value.inSeconds;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  if (hours > 0) {
    return '$hours:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}

class _RailLabels extends StatelessWidget {
  const _RailLabels({
    required this.displayTime,
    required this.duration,
    required this.isSkeleton,
    required this.isScrubbing,
    required this.now,
    required this.showEndsAt,
    required this.elapsedUnderPlayhead,
    required this.fraction,
    this.labelSize,
  });

  final Duration displayTime;
  final Duration duration;
  final bool isSkeleton;
  final bool isScrubbing;
  final DateTime Function() now;
  final bool showEndsAt;
  final bool elapsedUnderPlayhead;
  final double fraction;
  final double? labelSize;

  @override
  Widget build(BuildContext context) {
    final currentText = isSkeleton ? '--:--' : formatProgressTime(displayTime);
    final remainingText = isSkeleton
        ? '--:--'
        : '-${formatProgressTime(duration > displayTime ? duration - displayTime : Duration.zero)}';
    final skeletonColor = Colors.white.withValues(alpha: 0.22);
    final current = Text(
      currentText,
      key: const ValueKey<String>('rail-current-time'),
      style: TextStyle(
        fontSize: labelSize ?? _Metrics.currentTimeSize,
        fontWeight: FontWeight.w600,
        color: isSkeleton
            ? skeletonColor
            : Colors.white.withValues(alpha: 0.82),
        fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
      ),
    );
    final remaining = Text(
      remainingText,
      key: const ValueKey<String>('rail-remaining-time'),
      style: TextStyle(
        fontSize: labelSize ?? _Metrics.remainingTimeSize,
        fontWeight: FontWeight.w500,
        color: isSkeleton
            ? skeletonColor
            : Colors.white.withValues(alpha: 0.55),
        fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
      ),
    );
    if (elapsedUnderPlayhead) {
      return SizedBox(
        width: double.infinity,
        height: (labelSize ?? _Metrics.currentTimeSize) + 6,
        child: Stack(
          children: <Widget>[
            Align(alignment: Alignment.centerRight, child: remaining),
            Align(alignment: Alignment(-1 + 2 * fraction, 0), child: current),
          ],
        ),
      );
    }

    final endsAt = now().add(
      duration > displayTime ? duration - displayTime : Duration.zero,
    );
    final endsAtText =
        'Ends at ${endsAt.hour == 0 ? 12 : (endsAt.hour > 12 ? endsAt.hour - 12 : endsAt.hour)}:${endsAt.minute.toString().padLeft(2, '0')} ${endsAt.hour >= 12 ? 'PM' : 'AM'}';
    return Row(
      children: <Widget>[
        current,
        const Spacer(),
        if (showEndsAt &&
            duration > Duration.zero &&
            !isScrubbing &&
            !isSkeleton) ...<Widget>[
          Text(
            endsAtText,
            key: const ValueKey<String>('rail-ends-at'),
            style: TextStyle(
              fontSize: _Metrics.endsAtSize,
              fontWeight: FontWeight.w500,
              color: Colors.white.withValues(alpha: 0.5),
            ),
          ),
          const SizedBox(width: _Metrics.endsAtGap),
        ],
        remaining,
      ],
    );
  }
}

class _ReadoutLabel extends StatelessWidget {
  const _ReadoutLabel({required this.timecode});

  final String timecode;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: <Widget>[
      Text(
        timecode,
        key: const ValueKey<String>('rail-scrub-timecode'),
        textAlign: TextAlign.center,
        style: const TextStyle(
          fontSize: _Metrics.readoutTimecodeSize,
          fontWeight: FontWeight.w700,
          color: Colors.white,
          fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
        ),
      ),
    ],
  );
}

class _ThumbnailCard extends StatelessWidget {
  const _ThumbnailCard({required this.image});

  final ImageProvider? image;

  @override
  Widget build(BuildContext context) => Container(
    key: const ValueKey<String>('rail-thumbnail-card'),
    width: _Metrics.thumbnailWidth,
    height: _Metrics.thumbnailHeight,
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      color: Colors.white.withValues(alpha: 0.06),
      borderRadius: BorderRadius.circular(RivuletRadius.medium),
      border: Border.all(color: Colors.white.withValues(alpha: 0.15)),
      boxShadow: <BoxShadow>[
        BoxShadow(
          color: Colors.black.withValues(alpha: 0.5),
          blurRadius: 24,
          offset: const Offset(0, 10),
        ),
      ],
    ),
    child: image == null
        ? const SizedBox.expand()
        : Image(image: image!, fit: BoxFit.cover, gaplessPlayback: true),
  );
}

/// Draws the track background, buffered range, current-position ghost,
/// played fill, marker bands, and handle+ring. Port of the geometry math in
/// `update(...)`, `PlayerProgressBarView.swift:324-462`.
///
/// The buffered-range fill is an addition beyond the Rivulet source (which
/// has no separate demuxer-cache indicator on this bar): a subtle white
/// band ahead of the playhead, reusing the concept already carried on
/// `PlaybackState.bufferedAhead` by the player screen.
class _ProgressRailPainter extends CustomPainter {
  _ProgressRailPainter({
    required this.progress,
    required this.currentProgress,
    required this.trackHeight,
    required this.isScrubbing,
    required this.scrubEmphasis,
    required this.pausedAtRest,
    required this.isSkeleton,
    required this.markers,
    required this.chapters,
    required this.downloadedRanges,
    required this.duration,
    required this.bufferedAhead,
    required this.position,
    required this.brightness,
    required this.playerChrome,
    required this.accentColor,
    required this.handleColor,
  });

  final double progress;
  final double currentProgress;
  final double trackHeight;
  final bool isScrubbing;
  final bool scrubEmphasis;
  final bool pausedAtRest;
  final bool isSkeleton;
  final List<ProgressMarker> markers;
  final List<ProgressChapter> chapters;
  final List<({double start, double end})> downloadedRanges;
  final Duration duration;
  final Duration bufferedAhead;
  final Duration position;
  final Brightness brightness;
  final bool playerChrome;
  final Color accentColor;
  final Color handleColor;

  @override
  void paint(Canvas canvas, Size size) {
    final centerY = size.height / 2;
    final trackRect = Rect.fromCenter(
      center: Offset(size.width / 2, centerY),
      width: size.width,
      height: trackHeight,
    );
    final trackRadius = Radius.circular(trackHeight / 2);
    final trackRRect = RRect.fromRectAndRadius(trackRect, trackRadius);

    // Background: white @ .16 (.08 while skeleton).
    canvas.drawRRect(
      trackRRect,
      Paint()..color = Colors.white.withValues(alpha: isSkeleton ? 0.08 : 0.16),
    );

    if (isSkeleton) {
      // Skeleton shimmer: the Rivulet source animates this band across the
      // track on an infinite `CABasicAnimation` (1.8s). An
      // infinitely-repeating `AnimationController` here would never let a
      // golden's `pumpAndSettle` complete (a known flutter_tester deadlock
      // trap), so this paints one static instance of the same soft
      // highlight band instead of looping it.
      // ponytail: no animation, static highlight only; add a
      // controller-driven sweep (paired with `pump(duration)` in tests,
      // never `pumpAndSettle`) if a future pass needs real motion here.
      canvas.save();
      canvas.clipRRect(trackRRect);
      final shimmerRect = Rect.fromLTWH(
        trackRect.left + trackRect.width * 0.15,
        trackRect.top,
        trackRect.width * 0.25,
        trackRect.height,
      );
      canvas.drawRect(
        shimmerRect,
        Paint()
          ..shader = LinearGradient(
            colors: <Color>[
              Colors.white.withValues(alpha: 0),
              Colors.white.withValues(alpha: 0.22),
              Colors.white.withValues(alpha: 0),
            ],
          ).createShader(shimmerRect),
      );
      // Chapter tick dividers clipped to the track.
    if (duration > Duration.zero && chapters.isNotEmpty) {
      final tickPaint = Paint()..color = Colors.black.withValues(alpha: 0.55);
      for (final chapter in chapters) {
        if (chapter.start <= Duration.zero || chapter.start >= duration) {
          continue;
        }
        final fraction =
            (chapter.start.inMicroseconds / duration.inMicroseconds).clamp(
              0.0,
              1.0,
            );
        final x = trackRect.left + trackRect.width * fraction;
        canvas.drawRect(
          Rect.fromLTWH(x - 1.0, trackRect.top, 2.0, trackRect.height),
          tickPaint,
        );
      }
    }

    canvas.restore();
      return;
    }

    canvas.save();
    canvas.clipRRect(trackRRect);

    // Downloaded transport byte ranges (StreamHandle.available), painted as a
    // distinct subtle sky-tinted layer beneath mpv's demuxer cache & playhead.
    if (downloadedRanges.isNotEmpty) {
      final downloadedPaint = Paint()..color = const Color(0x5238BDF8);
      for (final segment in downloadedRanges) {
        final start = segment.start.clamp(0.0, 1.0);
        final end = segment.end.clamp(0.0, 1.0);
        if (end <= start) continue;
        final left = trackRect.left + trackRect.width * start;
        final right = trackRect.left + trackRect.width * end;
        canvas.drawRect(
          Rect.fromLTRB(left, trackRect.top, right, trackRect.bottom),
          downloadedPaint,
        );
      }
    }

    // Buffered range ahead of the current position (mpv demuxer cache only).
    if (duration > Duration.zero) {
      final bufferEnd =
          ((position + bufferedAhead).inMicroseconds / duration.inMicroseconds)
              .clamp(0.0, 1.0);
      canvas.drawRect(
        Rect.fromLTRB(
          trackRect.left,
          trackRect.top,
          trackRect.left + trackRect.width * bufferEnd,
          trackRect.bottom,
        ),
        Paint()..color = Colors.white.withValues(alpha: 0.3),
      );
    }

    // Current-position ghost @ .45 while scrubbing away from live position.
    if (isScrubbing) {
      canvas.drawRect(
        Rect.fromLTRB(
          trackRect.left,
          trackRect.top,
          trackRect.left + trackRect.width * currentProgress,
          trackRect.bottom,
        ),
        Paint()..color = Colors.white.withValues(alpha: 0.45),
      );
    }

    // Played fill, dimmed to .78 while paused at rest.
    //
    // `PlayerProgressBarView.swift:37-55` (`AccentGradientView`) specifies a
    // 4-stop rainbow gradient here, but every Infuse reference this phase
    // was told to match visually (`evidence/part-04-rivulet/infuse-ref/
    // macos/macos_2.png`, `tvos/IMG_8303.jpg`) shows a plain white fill, no
    // gradient — the brief makes infuse-ref the primary VISUAL authority
    // for player phases and Rivulet source authoritative only for
    // timings/behavior. Plain white is what's drawn; see the phase report's
    // "what still differs" section.
    final fillWidth = trackRect.width * progress;
    if (fillWidth > 0) {
      final fillRect = Rect.fromLTRB(
        trackRect.left,
        trackRect.top,
        trackRect.left + fillWidth,
        trackRect.bottom,
      );
      canvas.drawRect(
        fillRect,
        Paint()
          ..color = accentColor.withValues(alpha: pausedAtRest ? 0.78 : 1.0),
      );
    }

    // Marker bands, minimum visible width 4, clipped to the track.
    if (duration > Duration.zero) {
      for (final marker in markers) {
        final startFraction =
            (marker.start.inMicroseconds / duration.inMicroseconds).clamp(
              0.0,
              1.0,
            );
        final endFraction =
            (marker.end.inMicroseconds / duration.inMicroseconds).clamp(
              0.0,
              1.0,
            );
        if (endFraction <= startFraction) continue;
        final left = trackRect.left + trackRect.width * startFraction;
        final width = math.max(
          4.0,
          trackRect.width * (endFraction - startFraction),
        );
        canvas.drawRect(
          Rect.fromLTWH(left, trackRect.top, width, trackRect.height),
          Paint()..color = marker.color(brightness),
        );
      }
    }

    // Chapter tick dividers clipped to the track.
    if (duration > Duration.zero && chapters.isNotEmpty) {
      final tickPaint = Paint()..color = Colors.black.withValues(alpha: 0.55);
      for (final chapter in chapters) {
        if (chapter.start <= Duration.zero || chapter.start >= duration) {
          continue;
        }
        final fraction =
            (chapter.start.inMicroseconds / duration.inMicroseconds).clamp(
              0.0,
              1.0,
            );
        final x = trackRect.left + trackRect.width * fraction;
        canvas.drawRect(
          Rect.fromLTWH(x - 1.0, trackRect.top, 2.0, trackRect.height),
          tickPaint,
        );
      }
    }

    canvas.restore();

    // Handle: plain circle, siblings of the (clipped) track so its shadow
    // and ring aren't clipped by the track's own rounded rect.
    final handleDiameter = playerChrome
        ? (scrubEmphasis ? 22.0 : 16.0)
        : scrubEmphasis
        ? _Metrics.handleEmphasis
        : (pausedAtRest ? _Metrics.handlePausedRest : _Metrics.handleRest);
    final handleX = trackRect.left + trackRect.width * progress;
    final handleCenter = Offset(handleX, centerY);

    final ringAlpha = playerChrome
        ? (scrubEmphasis ? 0.35 : 0.0)
        : scrubEmphasis
        ? 0.35
        : (pausedAtRest ? 0.0 : 0.14);
    if (ringAlpha > 0) {
      canvas.drawCircle(
        handleCenter,
        handleDiameter / 2 + _Metrics.handleRingInset,
        Paint()..color = (scrubEmphasis ? accentColor : Colors.white)
            .withValues(alpha: ringAlpha),
      );
    }

    canvas.drawCircle(
      handleCenter,
      handleDiameter / 2,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.5)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8),
    );
    canvas.drawCircle(
      handleCenter,
      handleDiameter / 2,
      Paint()..color = handleColor,
    );
  }

  @override
  bool shouldRepaint(covariant _ProgressRailPainter oldDelegate) =>
      progress != oldDelegate.progress ||
      currentProgress != oldDelegate.currentProgress ||
      trackHeight != oldDelegate.trackHeight ||
      isScrubbing != oldDelegate.isScrubbing ||
      scrubEmphasis != oldDelegate.scrubEmphasis ||
      pausedAtRest != oldDelegate.pausedAtRest ||
      isSkeleton != oldDelegate.isSkeleton ||
      markers != oldDelegate.markers ||
      chapters != oldDelegate.chapters ||
      downloadedRanges != oldDelegate.downloadedRanges ||
      duration != oldDelegate.duration ||
      bufferedAhead != oldDelegate.bufferedAhead ||
      position != oldDelegate.position ||
      playerChrome != oldDelegate.playerChrome ||
      accentColor != oldDelegate.accentColor ||
      handleColor != oldDelegate.handleColor;
}
