import 'dart:async';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import 'github_release_checker.dart';
import 'platform_update_installer.dart';
import 'update_version.dart';

/// Concrete [AppUpdateController] implementing the full state machine,
/// concurrent-call guards, stale cache cleanup, session dismiss, skip-version
/// persistence, and safe idempotent disposal.
class DefaultAppUpdateController implements AppUpdateController {
  DefaultAppUpdateController({
    required this.currentVersion,
    required this.installer,
    required this.checker,
    required this.downloader,
    required this.updatesDirectory,
    required bool initialAutoCheckEnabled,
    String? initialSkippedVersion,
    this._onSaveAutoCheck,
    this._onSaveSkippedVersion,
    this._onRequestAppExit,
    AppLogger? logger,
  }) : _skippedVersion = initialSkippedVersion,
       _logger = logger?.scoped('update.controller'),
       _state = UpdateState(
         isSupported: false,
         autoCheckEnabled: initialAutoCheckEnabled,
         currentVersion: currentVersion,
       );

  final String currentVersion;
  final PlatformUpdateInstaller installer;
  final GitHubReleaseChecker checker;
  final UpdateDownloader downloader;
  final Directory updatesDirectory;
  final Future<void> Function(bool enabled)? _onSaveAutoCheck;
  final Future<void> Function(String? tag)? _onSaveSkippedVersion;
  final void Function()? _onRequestAppExit;
  final AppLogger? _logger;

  final StreamController<UpdateState> _controller =
      StreamController<UpdateState>.broadcast();

  UpdateState _state;
  UpdatePlatformTarget _target = UpdatePlatformTarget.unsupported;
  String? _skippedVersion;
  String? _dismissedSessionTag;
  UpdateDownloadToken? _downloadToken;

  bool _targetInitialized = false;
  bool _checkInFlight = false;
  bool _downloadInFlight = false;
  bool _installInFlight = false;
  bool _disposed = false;

  /// Resolves the platform target once and updates [UpdateState.isSupported].
  Future<UpdatePlatformTarget> initialize() async {
    if (_disposed) return UpdatePlatformTarget.unsupported;
    if (_targetInitialized) return _target;
    _target = await installer.detectTarget();
    _targetInitialized = true;
    _emit(_state.copyWith(isSupported: _target.isSupported));
    return _target;
  }

  /// Removes stale `.part` files and installers whose version is equal to or
  /// older than [currentVersion].
  Future<void> cleanupStaleUpdates() async {
    if (_disposed || !_target.isSupported) return;
    try {
      if (!updatesDirectory.existsSync()) return;
      final activePath = _state.downloadedFilePath;
      for (final entity in updatesDirectory.listSync()) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.last;
        if (name.endsWith('.part')) {
          entity.deleteSync();
          continue;
        }
        if (activePath != null && entity.path == activePath) continue;
        final assetVersion = extractVersionFromAssetName(name);
        if (assetVersion != null &&
            !isRemoteVersionNewer(
              localVersion: currentVersion,
              remoteTag: assetVersion,
            )) {
          _logger?.info('Removing stale cached update: $name');
          entity.deleteSync();
        }
      }
    } on Object catch (e, stack) {
      _logger?.warn('Failed to clean stale updates', error: e, stack: stack);
    }
  }

  @override
  UpdateState get state => _state;

  @override
  Stream<UpdateState> get stateStream => _controller.stream;

  void _emit(UpdateState next) {
    if (_disposed) return;
    _state = next;
    if (!_controller.isClosed) {
      _controller.add(next);
    }
  }

  @override
  Future<void> checkForUpdates({bool manual = false}) async {
    if (_disposed || _checkInFlight || _downloadInFlight || _installInFlight) {
      return;
    }
    final target = await initialize();
    if (!target.isSupported) {
      _emit(_state.copyWith(status: UpdateStatus.idle, isSupported: false));
      return;
    }

    _checkInFlight = true;
    _emit(
      _state.copyWith(
        status: UpdateStatus.checking,
        errorMessage: null,
        permissionRequired: false,
      ),
    );
    try {
      final result = await checker.check(
        currentVersion: currentVersion,
        target: target,
      );
      if (_disposed) return;
      switch (result) {
        case UpdateCheckUpToDate():
          _emit(
            _state.copyWith(
              status: UpdateStatus.upToDate,
              availableRelease: null,
              downloadedFilePath: null,
              downloadedBytes: 0,
              totalBytes: 0,
              progress: null,
              errorMessage: null,
              permissionRequired: false,
            ),
          );
        case UpdateCheckAvailable(:final release):
          if (!manual &&
              (_skippedVersion == release.tagName ||
                  _dismissedSessionTag == release.tagName)) {
            _emit(
              _state.copyWith(
                status: UpdateStatus.idle,
                availableRelease: release,
                errorMessage: null,
              ),
            );
            return;
          }
          // If the verified installer is already on disk, jump straight to readyToInstall.
          final cachedPath =
              '${updatesDirectory.path}${Platform.pathSeparator}${release.assetName}';
          final alreadyReady =
              _state.downloadedFilePath == cachedPath &&
              File(cachedPath).existsSync();
          _emit(
            _state.copyWith(
              status: alreadyReady
                  ? UpdateStatus.readyToInstall
                  : UpdateStatus.available,
              availableRelease: release,
              downloadedFilePath: alreadyReady ? cachedPath : null,
              downloadedBytes: alreadyReady ? release.assetSizeBytes : 0,
              totalBytes: release.assetSizeBytes,
              progress: alreadyReady ? 1.0 : null,
              errorMessage: null,
              permissionRequired: false,
            ),
          );
        case UpdateCheckError(:final message):
          _logger?.warn('Update check error (manual=$manual): $message');
          if (manual) {
            _emit(
              _state.copyWith(
                status: UpdateStatus.failed,
                errorMessage: message,
              ),
            );
          } else {
            _emit(
              _state.copyWith(
                status: UpdateStatus.idle,
                errorMessage: null,
              ),
            );
          }
      }
    } finally {
      _checkInFlight = false;
    }
  }

  @override
  Future<void> startDownload() async {
    if (_disposed || _downloadInFlight || _installInFlight) return;
    final release = _state.availableRelease;
    if (release == null || !_state.isSupported) return;

    _downloadInFlight = true;
    final token = UpdateDownloadToken();
    _downloadToken = token;
    _emit(
      _state.copyWith(
        status: UpdateStatus.downloading,
        downloadedBytes: 0,
        totalBytes: release.assetSizeBytes,
        progress: release.assetSizeBytes > 0 ? 0.0 : null,
        downloadedFilePath: null,
        errorMessage: null,
        permissionRequired: false,
      ),
    );

    try {
      final path = await downloader.download(
        release: release,
        updatesDir: updatesDirectory,
        currentVersion: currentVersion,
        token: token,
        onProgress: (downloaded, total, progress) {
          if (_disposed || token.isCancelled) return;
          _emit(
            _state.copyWith(
              status: UpdateStatus.downloading,
              downloadedBytes: downloaded,
              totalBytes: total,
              progress: progress,
            ),
          );
        },
        onVerifying: () {
          if (_disposed || token.isCancelled) return;
          _emit(_state.copyWith(status: UpdateStatus.verifying, progress: null));
        },
      );
      if (_disposed || token.isCancelled) return;
      _emit(
        _state.copyWith(
          status: UpdateStatus.readyToInstall,
          downloadedFilePath: path,
          progress: 1.0,
          errorMessage: null,
        ),
      );
    } on UpdateFailure catch (e) {
      if (_disposed) return;
      if (e.code == FailureCodes.appCancelled) {
        _emit(
          _state.copyWith(
            status: UpdateStatus.available,
            downloadedBytes: 0,
            progress: null,
            downloadedFilePath: null,
            errorMessage: null,
          ),
        );
      } else {
        _logger?.warn('Update download failed: ${e.message}');
        _emit(
          _state.copyWith(
            status: UpdateStatus.failed,
            downloadedBytes: 0,
            progress: null,
            downloadedFilePath: null,
            errorMessage: e.message,
          ),
        );
      }
    } on Object catch (e, stack) {
      if (_disposed) return;
      _logger?.error('Unexpected update download error', error: e, stack: stack);
      _emit(
        _state.copyWith(
          status: UpdateStatus.failed,
          downloadedBytes: 0,
          progress: null,
          downloadedFilePath: null,
          errorMessage: 'Download failed: $e',
        ),
      );
    } finally {
      if (identical(_downloadToken, token)) {
        _downloadToken = null;
      }
      _downloadInFlight = false;
    }
  }

  @override
  Future<void> cancelDownload() async {
    final token = _downloadToken;
    if (token != null) {
      token.cancel();
    } else if (_state.status == UpdateStatus.downloading ||
        _state.status == UpdateStatus.verifying) {
      _emit(
        _state.copyWith(
          status: UpdateStatus.available,
          downloadedBytes: 0,
          progress: null,
          downloadedFilePath: null,
          errorMessage: null,
        ),
      );
    }
  }

  @override
  Future<void> installAndReopen() async {
    if (_disposed || _installInFlight) return;
    final path = _state.downloadedFilePath;
    if (!_state.isSupported || path == null || path.isEmpty) return;

    _installInFlight = true;
    _emit(
      _state.copyWith(
        status: UpdateStatus.installing,
        errorMessage: null,
        permissionRequired: false,
      ),
    );
    try {
      final result = await installer.install(
        filePath: path,
        updatesDir: updatesDirectory.path,
      );
      if (_disposed) return;
      switch (result.kind) {
        case UpdateInstallResultKind.launched:
        case UpdateInstallResultKind.fallbackOpened:
          _emit(
            _state.copyWith(
              status: UpdateStatus.readyToInstall,
              permissionRequired: false,
              errorMessage: null,
            ),
          );
        case UpdateInstallResultKind.launchedNeedsExit:
          _onRequestAppExit?.call();
        case UpdateInstallResultKind.permissionRequired:
          _emit(
            _state.copyWith(
              status: UpdateStatus.readyToInstall,
              permissionRequired: true,
              errorMessage: result.message,
            ),
          );
        case UpdateInstallResultKind.unsupported:
          _emit(
            _state.copyWith(
              status: UpdateStatus.idle,
              isSupported: false,
            ),
          );
        case UpdateInstallResultKind.failed:
          _emit(
            _state.copyWith(
              status: UpdateStatus.failed,
              errorMessage: result.message ?? 'Could not launch installer.',
            ),
          );
      }
    } finally {
      _installInFlight = false;
    }
  }

  @override
  void dismissForSession() {
    if (_disposed) return;
    final release = _state.availableRelease;
    if (release != null) {
      _dismissedSessionTag = release.tagName;
    }
    if (_state.status == UpdateStatus.available ||
        _state.status == UpdateStatus.readyToInstall ||
        _state.status == UpdateStatus.failed) {
      // Keep downloadedFilePath intact so a ready update can be tapped again from the corner pill.
      if (_state.status != UpdateStatus.readyToInstall) {
        _emit(_state.copyWith(status: UpdateStatus.idle, errorMessage: null));
      }
    }
  }

  @override
  Future<void> skipCurrentVersion() async {
    if (_disposed) return;
    final release = _state.availableRelease;
    if (release == null) return;
    _skippedVersion = release.tagName;
    _dismissedSessionTag = release.tagName;
    await _onSaveSkippedVersion?.call(release.tagName);
    _emit(
      _state.copyWith(
        status: UpdateStatus.idle,
        errorMessage: null,
      ),
    );
  }

  @override
  Future<void> setAutoCheckEnabled(bool enabled) async {
    if (_disposed || _state.autoCheckEnabled == enabled) return;
    await _onSaveAutoCheck?.call(enabled);
    _emit(_state.copyWith(autoCheckEnabled: enabled));
  }

  @override
  Future<void> openInstallPermissionSettings() async {
    if (_disposed || !_state.isSupported) return;
    await installer.openUnknownSourcesSettings();
    final granted = await installer.canRequestPackageInstalls();
    if (!_disposed && granted) {
      _emit(_state.copyWith(permissionRequired: false, errorMessage: null));
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _downloadToken?.cancel();
    _downloadToken = null;
    await _controller.close();
  }
}
