/// Target platform asset variant used by the in-app auto-updater.
enum UpdatePlatformTarget {
  /// macOS DMG (`GenoTV-<tag>-macos.dmg`).
  macos,

  /// Windows Inno Setup installer (`GenoTV-<tag>-windows-setup.exe`).
  windows,

  /// Android Phone / Tablet APK (`GenoTV-<tag>-android-phone.apk`).
  androidPhone,

  /// Android TV 64-bit ARM APK (`GenoTV-<tag>-android-tv-64.apk`).
  androidTv64,

  /// Android TV 32-bit ARM APK (`GenoTV-<tag>-android-tv-32.apk`).
  androidTv32,

  /// Unsupported platform (iOS, tvOS, or unrecognized OS).
  unsupported;

  /// Whether auto-update is enabled for this platform target.
  bool get isSupported => this != UpdatePlatformTarget.unsupported;
}

/// Lifecycle states of the in-app auto-update workflow.
enum UpdateStatus {
  /// Idle — no check running and no active prompt/download.
  idle,

  /// Querying GitHub Releases for the latest stable release.
  checking,

  /// Installed version is already equal to or newer than the latest release.
  upToDate,

  /// A newer stable release is available for the current platform.
  available,

  /// Streaming the platform installer asset to the local update cache.
  downloading,

  /// Verifying the downloaded installer against its expected SHA-256 digest.
  verifying,

  /// Download verified and ready to launch the platform installer.
  readyToInstall,

  /// Installer handoff is in progress.
  installing,

  /// A manual check, download, integrity verification, or install failed.
  failed,
}

/// Metadata for a single eligible GitHub Release asset for the current device.
final class UpdateRelease {
  const UpdateRelease({
    required this.tagName,
    required this.version,
    this.buildNumber,
    required this.releaseName,
    required this.releaseNotes,
    required this.htmlUrl,
    required this.assetName,
    required this.downloadUrl,
    required this.assetSizeBytes,
    this.expectedSha256,
  });

  final String tagName;
  final String version;
  final int? buildNumber;
  final String releaseName;
  final String releaseNotes;
  final String htmlUrl;
  final String assetName;
  final String downloadUrl;
  final int assetSizeBytes;

  /// Lowercase 64-character hex SHA-256 digest when provided by the release.
  final String? expectedSha256;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is UpdateRelease &&
          runtimeType == other.runtimeType &&
          tagName == other.tagName &&
          version == other.version &&
          buildNumber == other.buildNumber &&
          releaseName == other.releaseName &&
          releaseNotes == other.releaseNotes &&
          htmlUrl == other.htmlUrl &&
          assetName == other.assetName &&
          downloadUrl == other.downloadUrl &&
          assetSizeBytes == other.assetSizeBytes &&
          expectedSha256 == other.expectedSha256;

  @override
  int get hashCode => Object.hash(
    tagName,
    version,
    buildNumber,
    releaseName,
    releaseNotes,
    htmlUrl,
    assetName,
    downloadUrl,
    assetSizeBytes,
    expectedSha256,
  );

  @override
  String toString() =>
      'UpdateRelease(tagName: $tagName, version: $version, '
      'buildNumber: $buildNumber, assetName: $assetName, '
      'assetSizeBytes: $assetSizeBytes)';
}

/// Immutable snapshot of the auto-update state machine.
final class UpdateState {
  const UpdateState({
    this.status = UpdateStatus.idle,
    required this.isSupported,
    this.autoCheckEnabled = true,
    required this.currentVersion,
    this.availableRelease,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.progress,
    this.downloadedFilePath,
    this.errorMessage,
    this.permissionRequired = false,
  });

  final UpdateStatus status;
  final bool isSupported;
  final bool autoCheckEnabled;
  final String currentVersion;
  final UpdateRelease? availableRelease;
  final int downloadedBytes;
  final int totalBytes;

  /// Fraction in `0.0..1.0` when total size is known, or `null` otherwise.
  final double? progress;
  final String? downloadedFilePath;
  final String? errorMessage;

  /// True on Android when `REQUEST_INSTALL_PACKAGES` permission is not granted.
  final bool permissionRequired;

  bool get isBusy =>
      status == UpdateStatus.checking ||
      status == UpdateStatus.downloading ||
      status == UpdateStatus.verifying ||
      status == UpdateStatus.installing;

  bool get hasUpdate =>
      availableRelease != null &&
      (status == UpdateStatus.available ||
          status == UpdateStatus.downloading ||
          status == UpdateStatus.verifying ||
          status == UpdateStatus.readyToInstall ||
          status == UpdateStatus.installing ||
          status == UpdateStatus.failed);

  static const Object _sentinel = Object();

  UpdateState copyWith({
    UpdateStatus? status,
    bool? isSupported,
    bool? autoCheckEnabled,
    String? currentVersion,
    Object? availableRelease = _sentinel,
    int? downloadedBytes,
    int? totalBytes,
    Object? progress = _sentinel,
    Object? downloadedFilePath = _sentinel,
    Object? errorMessage = _sentinel,
    bool? permissionRequired,
  }) => UpdateState(
    status: status ?? this.status,
    isSupported: isSupported ?? this.isSupported,
    autoCheckEnabled: autoCheckEnabled ?? this.autoCheckEnabled,
    currentVersion: currentVersion ?? this.currentVersion,
    availableRelease: identical(availableRelease, _sentinel)
        ? this.availableRelease
        : availableRelease as UpdateRelease?,
    downloadedBytes: downloadedBytes ?? this.downloadedBytes,
    totalBytes: totalBytes ?? this.totalBytes,
    progress: identical(progress, _sentinel)
        ? this.progress
        : progress as double?,
    downloadedFilePath: identical(downloadedFilePath, _sentinel)
        ? this.downloadedFilePath
        : downloadedFilePath as String?,
    errorMessage: identical(errorMessage, _sentinel)
        ? this.errorMessage
        : errorMessage as String?,
    permissionRequired: permissionRequired ?? this.permissionRequired,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is UpdateState &&
          runtimeType == other.runtimeType &&
          status == other.status &&
          isSupported == other.isSupported &&
          autoCheckEnabled == other.autoCheckEnabled &&
          currentVersion == other.currentVersion &&
          availableRelease == other.availableRelease &&
          downloadedBytes == other.downloadedBytes &&
          totalBytes == other.totalBytes &&
          progress == other.progress &&
          downloadedFilePath == other.downloadedFilePath &&
          errorMessage == other.errorMessage &&
          permissionRequired == other.permissionRequired;

  @override
  int get hashCode => Object.hash(
    status,
    isSupported,
    autoCheckEnabled,
    currentVersion,
    availableRelease,
    downloadedBytes,
    totalBytes,
    progress,
    downloadedFilePath,
    errorMessage,
    permissionRequired,
  );

  @override
  String toString() =>
      'UpdateState(status: ${status.name}, supported: $isSupported, '
      'autoCheck: $autoCheckEnabled, current: $currentVersion, '
      'release: ${availableRelease?.tagName}, progress: $progress, '
      'permissionRequired: $permissionRequired, error: $errorMessage)';
}

/// Cross-package contract for the in-app auto-update workflow.
abstract interface class AppUpdateController {
  UpdateState get state;

  Stream<UpdateState> get stateStream;

  Future<void> checkForUpdates({bool manual = false});

  Future<void> startDownload();

  Future<void> cancelDownload();

  Future<void> installAndReopen();

  void dismissForSession();

  Future<void> skipCurrentVersion();

  Future<void> setAutoCheckEnabled(bool enabled);

  Future<void> openInstallPermissionSettings();

  Future<void> dispose();
}
