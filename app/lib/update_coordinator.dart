import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:ui/ui.dart';

/// Coordinates non-blocking startup update checks, stale-cache cleanup, and
/// playback-safe presentation of [UpdateAvailableDialog] and
/// [UpdateReadyToInstallDialog] without ever interrupting video playback.
class UpdateCoordinator extends StatefulWidget {
  const UpdateCoordinator({
    required this.controller,
    required this.playbackActive,
    required this.child,
    this.startupDelay = const Duration(seconds: 3),
    this.onStartupCleanup,
    super.key,
  });

  final AppUpdateController controller;
  final ValueListenable<bool> playbackActive;
  final Widget child;
  final Duration startupDelay;
  final Future<void> Function()? onStartupCleanup;

  @override
  State<UpdateCoordinator> createState() => _UpdateCoordinatorState();
}

class _UpdateCoordinatorState extends State<UpdateCoordinator> {
  StreamSubscription<UpdateState>? _subscription;
  Timer? _startupTimer;
  String? _promptedAvailableTag;
  String? _promptedReadyTag;
  bool _pendingAvailablePrompt = false;
  bool _pendingReadyPrompt = false;
  bool _dialogOpen = false;

  @override
  void initState() {
    super.initState();
    widget.playbackActive.addListener(_onPlaybackChanged);
    _subscription = widget.controller.stateStream.listen(_onState);
    if (widget.controller.state.isSupported) {
      unawaited(widget.onStartupCleanup?.call());
      if (widget.controller.state.autoCheckEnabled) {
        _startupTimer = Timer(widget.startupDelay, () {
          if (!mounted) return;
          if (!widget.controller.state.isSupported ||
              !widget.controller.state.autoCheckEnabled) {
            return;
          }
          unawaited(widget.controller.checkForUpdates(manual: false));
        });
      }
    }
    _onState(widget.controller.state);
  }

  void _onPlaybackChanged() {
    if (!widget.playbackActive.value) {
      _flushPendingPrompts();
    }
  }

  void _onState(UpdateState state) {
    if (!state.isSupported) return;
    final tag = state.availableRelease?.tagName;
    if (tag == null) return;

    if (state.status == UpdateStatus.available && _promptedAvailableTag != tag) {
      _pendingAvailablePrompt = true;
      _flushPendingPrompts();
    } else if (state.status == UpdateStatus.readyToInstall &&
        _promptedReadyTag != tag) {
      _pendingReadyPrompt = true;
      _flushPendingPrompts();
    }
  }

  void _flushPendingPrompts() {
    if (!mounted || _dialogOpen || widget.playbackActive.value) return;
    final state = widget.controller.state;
    if (!state.isSupported) return;
    final tag = state.availableRelease?.tagName;
    if (tag == null) return;

    if (_pendingReadyPrompt && state.status == UpdateStatus.readyToInstall) {
      _pendingReadyPrompt = false;
      _promptedReadyTag = tag;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _dialogOpen || widget.playbackActive.value) return;
        _openReadyDialog(widget.controller.state);
      });
      WidgetsBinding.instance.ensureVisualUpdate();
      return;
    }

    if (_pendingAvailablePrompt && state.status == UpdateStatus.available) {
      _pendingAvailablePrompt = false;
      _promptedAvailableTag = tag;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _dialogOpen || widget.playbackActive.value) return;
        _openAvailableDialog(widget.controller.state);
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    }
  }

  Future<void> _openAvailableDialog(UpdateState state) async {
    _dialogOpen = true;
    try {
      await showUpdateAvailableDialog(
        context,
        state: state,
        onUpdate: () => unawaited(widget.controller.startDownload()),
        onLater: widget.controller.dismissForSession,
        onSkip: () => unawaited(widget.controller.skipCurrentVersion()),
      );
    } finally {
      _dialogOpen = false;
      _flushPendingPrompts();
    }
  }

  Future<void> _openReadyDialog(UpdateState state) async {
    _dialogOpen = true;
    try {
      await showUpdateReadyToInstallDialog(
        context,
        state: state,
        onInstall: () => unawaited(widget.controller.installAndReopen()),
        onLater: widget.controller.dismissForSession,
        onOpenPermissionSettings: () =>
            unawaited(widget.controller.openInstallPermissionSettings()),
      );
    } finally {
      _dialogOpen = false;
      _flushPendingPrompts();
    }
  }

  @override
  void dispose() {
    _startupTimer?.cancel();
    unawaited(_subscription?.cancel());
    widget.playbackActive.removeListener(_onPlaybackChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
