import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import '../channel/platform_channel.dart';
import '../channel/platform_dispatch.dart';

/// Outcome of handing off a verified update file to the OS installer.
enum UpdateInstallResultKind {
  /// System installer UI launched (Android). App may stay open.
  launched,

  /// Detached installer/helper launched (macOS/Windows); caller should exit cleanly.
  launchedNeedsExit,

  /// Fallback opened the DMG in Finder (macOS dev/non-writable bundle).
  fallbackOpened,

  /// Android `REQUEST_INSTALL_PACKAGES` permission is required before installing.
  permissionRequired,

  /// Unsupported platform (iOS, tvOS, or unrecognized OS).
  unsupported,

  /// Failed to launch the installer.
  failed,
}

final class UpdateInstallResult {
  const UpdateInstallResult(this.kind, {this.message});

  final UpdateInstallResultKind kind;
  final String? message;
}

/// Platform-specific target detection, install permission checks, and install handoff.
abstract interface class PlatformUpdateInstaller {
  Future<UpdatePlatformTarget> detectTarget();

  Future<bool> canRequestPackageInstalls();

  Future<void> openUnknownSourcesSettings();

  Future<UpdateInstallResult> install({
    required String filePath,
    required String updatesDir,
  });
}

/// Extracts the enclosing `.app` bundle path from a macOS executable path such
/// as `/Applications/GenoTV.app/Contents/MacOS/GenoTV`.
String? resolveMacOsAppBundlePath(String executablePath) {
  final normalized = executablePath.replaceAll('\\', '/');
  final marker = '.app/Contents/MacOS/';
  final idx = normalized.indexOf(marker);
  if (idx == -1) return null;
  return normalized.substring(0, idx + 4);
}

/// Returns `true` when [appBundlePath] looks like a replaceable macOS `.app`
/// bundle outside a read-only `/Volumes/` mount and inside a writable parent.
bool isWritableMacOsAppBundle(String? appBundlePath) {
  if (appBundlePath == null || !appBundlePath.endsWith('.app')) return false;
  if (appBundlePath.startsWith('/Volumes/')) return false;
  final appDir = Directory(appBundlePath);
  if (!appDir.existsSync()) return false;
  final parent = appDir.parent;
  if (!parent.existsSync()) return false;
  try {
    final probe = File(
      '${parent.path}/.genotv_write_probe_$pid',
    );
    probe.writeAsStringSync('');
    probe.deleteSync();
    return true;
  } on FileSystemException {
    return false;
  }
}

String _shellQuote(String value) => "'${value.replaceAll("'", "'\\''")}'";

/// Generates the detached POSIX `/bin/sh` helper script used on macOS to wait
/// for PID exit, mount the DMG silently, swap the `.app` bundle safely with
/// backup/rollback, strip quarantine xattrs, detach, clean up, and relaunch.
String buildMacOsInstallScript({
  required int appPid,
  required String dmgPath,
  required String appBundlePath,
  required String mountPoint,
  required String logPath,
  required String scriptPath,
}) {
  final qDmg = _shellQuote(dmgPath);
  final qApp = _shellQuote(appBundlePath);
  final qBackup = _shellQuote('$appBundlePath.bak');
  final qMount = _shellQuote(mountPoint);
  final qLog = _shellQuote(logPath);
  final qScript = _shellQuote(scriptPath);
  final qBundleName = _shellQuote(appBundlePath.split('/').last);

  return '''#!/bin/sh
set -u
LOG=$qLog
DMG=$qDmg
APP=$qApp
BACKUP=$qBackup
MNT=$qMount
SCRIPT=$qScript
OLD_PID=$appPid
BUNDLE_NAME=$qBundleName

log() {
  echo "[\$(date -u +%Y-%m-%dT%H:%M:%SZ)] \$1" >> "\$LOG"
}

cleanup() {
  if [ -d "\$MNT" ]; then
    /usr/bin/hdiutil detach "\$MNT" -quiet >/dev/null 2>&1 || /usr/bin/hdiutil detach "\$MNT" -force -quiet >/dev/null 2>&1 || true
    rmdir "\$MNT" >/dev/null 2>&1 || true
  fi
  rm -f "\$DMG" "\$SCRIPT" >/dev/null 2>&1 || true
}

log "Starting macOS update helper (pid=\$OLD_PID, app=\$APP, dmg=\$DMG)"

WAIT_COUNT=0
while kill -0 "\$OLD_PID" >/dev/null 2>&1 && [ "\$WAIT_COUNT" -lt 60 ]; do
  sleep 0.5
  WAIT_COUNT=\$((WAIT_COUNT + 1))
done

mkdir -p "\$MNT"
if ! /usr/bin/hdiutil attach -nobrowse -readonly -mountpoint "\$MNT" "\$DMG" >>"\$LOG" 2>&1; then
  log "ERROR: Failed to mount DMG"
  cleanup
  /usr/bin/open "\$APP" >/dev/null 2>&1 || true
  exit 1
fi

SRC_APP="\$MNT/\$BUNDLE_NAME"
if [ ! -d "\$SRC_APP" ]; then
  SRC_APP=\$(find "\$MNT" -maxdepth 1 -name "*.app" -type d | head -n 1)
fi
if [ -z "\$SRC_APP" ] || [ ! -d "\$SRC_APP" ]; then
  log "ERROR: No .app bundle found inside mounted DMG"
  cleanup
  /usr/bin/open "\$APP" >/dev/null 2>&1 || true
  exit 1
fi

rm -rf "\$BACKUP"
if ! mv "\$APP" "\$BACKUP" >>"\$LOG" 2>&1; then
  log "ERROR: Failed to back up existing app bundle"
  cleanup
  /usr/bin/open "\$APP" >/dev/null 2>&1 || true
  exit 1
fi

if ! /usr/bin/ditto "\$SRC_APP" "\$APP" >>"\$LOG" 2>&1; then
  log "ERROR: Failed to copy new app bundle; rolling back"
  rm -rf "\$APP"
  mv "\$BACKUP" "\$APP" >>"\$LOG" 2>&1 || true
  cleanup
  /usr/bin/open "\$APP" >/dev/null 2>&1 || true
  exit 1
fi

/usr/bin/xattr -rd com.apple.quarantine "\$APP" >/dev/null 2>&1 || true
rm -rf "\$BACKUP"
log "Swap complete; cleaning up and relaunching \$APP"
cleanup
/usr/bin/open -n "\$APP" >/dev/null 2>&1 || /usr/bin/open "\$APP" >/dev/null 2>&1 || true
exit 0
''';
}

/// Generates the detached Windows `cmd.exe` script that waits for the current
/// process to exit (releasing locked DLLs), runs the Inno Setup installer
/// silently using `/SILENT /CLOSEAPPLICATIONS /RESTARTAPPLICATIONS /NORESTART`,
/// and relaunches [executablePath] when the installer succeeds (because the
/// release workflow's `[Run]` entry sets `skipifsilent`).
String buildWindowsInstallScript({
  required int appPid,
  required String installerPath,
  required String executablePath,
  required String logPath,
}) {
  String winQuote(String value) => value.replaceAll('"', '""');
  final qInstaller = winQuote(installerPath);
  final qExe = winQuote(executablePath);
  final qLog = winQuote(logPath);

  return '''@echo off
setlocal
set "LOG=$qLog"
set "INSTALLER=$qInstaller"
set "APP_EXE=$qExe"
set "OLD_PID=$appPid"

echo [%date% %time%] Starting Windows update helper (pid=%OLD_PID%)>>"%LOG%"

set /a COUNT=0
:wait_loop
tasklist /FI "PID eq %OLD_PID%" 2>NUL | find /I "%OLD_PID%" >NUL
if "%ERRORLEVEL%"=="0" (
  if %COUNT% LSS 60 (
    set /a COUNT+=1
    ping -n 2 127.0.0.1 >NUL
    goto wait_loop
  )
)

echo [%date% %time%] Launching installer: %INSTALLER%>>"%LOG%"
start "" /wait "%INSTALLER%" /SILENT /CLOSEAPPLICATIONS /RESTARTAPPLICATIONS /NORESTART
set "EXIT_CODE=%ERRORLEVEL%"
echo [%date% %time%] Installer exited with code %EXIT_CODE%>>"%LOG%"

if "%EXIT_CODE%"=="0" (
  if exist "%APP_EXE%" (
    echo [%date% %time%] Relaunching %APP_EXE%>>"%LOG%"
    start "" "%APP_EXE%"
  )
  del /F /Q "%INSTALLER%" >NUL 2>&1
)

del /F /Q "%~f0" >NUL 2>&1
exit /b %EXIT_CODE%
''';
}

/// Default [PlatformUpdateInstaller] backed by `PlatformDispatch`, native
/// Android `MethodChannel` calls, and detached helper scripts on macOS/Windows.
class DefaultPlatformUpdateInstaller implements PlatformUpdateInstaller {
  DefaultPlatformUpdateInstaller({
    this._dispatch = const PlatformDispatch(),
    PlatformChannel? channel,
    AppLogger? logger,
  }) : _channel = channel ?? PlatformDispatch.channel(),
       _logger = logger?.scoped('update.installer');

  final PlatformDispatch _dispatch;
  final PlatformChannel _channel;
  final AppLogger? _logger;

  @override
  Future<UpdatePlatformTarget> detectTarget() async {
    return switch (_dispatch.resolved) {
      PlatformKind.macos => UpdatePlatformTarget.macos,
      PlatformKind.windows => UpdatePlatformTarget.windows,
      PlatformKind.android => _detectAndroidTarget(),
      PlatformKind.ios ||
      PlatformKind.tvos ||
      PlatformKind.unsupported => UpdatePlatformTarget.unsupported,
    };
  }

  Future<UpdatePlatformTarget> _detectAndroidTarget() async {
    try {
      final raw = await _channel.invoke(PlatformMethods.updateGetDeviceTarget);
      return switch (raw) {
        'androidTv64' => UpdatePlatformTarget.androidTv64,
        'androidTv32' => UpdatePlatformTarget.androidTv32,
        'androidPhone' => UpdatePlatformTarget.androidPhone,
        _ => UpdatePlatformTarget.androidPhone,
      };
    } on Object catch (e, stack) {
      _logger?.warn(
        'Failed to query Android update target; defaulting to androidPhone',
        error: e,
        stack: stack,
      );
      return UpdatePlatformTarget.androidPhone;
    }
  }

  @override
  Future<bool> canRequestPackageInstalls() async {
    if (_dispatch.resolved != PlatformKind.android) return true;
    try {
      final result = await _channel.invoke(
        PlatformMethods.updateCanRequestPackageInstalls,
      );
      return result == true;
    } on Object catch (e, stack) {
      _logger?.warn(
        'Failed to check canRequestPackageInstalls',
        error: e,
        stack: stack,
      );
      return false;
    }
  }

  @override
  Future<void> openUnknownSourcesSettings() async {
    if (_dispatch.resolved != PlatformKind.android) return;
    try {
      await _channel.invoke(PlatformMethods.updateOpenUnknownSourcesSettings);
    } on Object catch (e, stack) {
      _logger?.warn(
        'Failed to open unknown sources settings',
        error: e,
        stack: stack,
      );
    }
  }

  @override
  Future<UpdateInstallResult> install({
    required String filePath,
    required String updatesDir,
  }) async {
    return switch (_dispatch.resolved) {
      PlatformKind.macos => _installMacOs(filePath: filePath, updatesDir: updatesDir),
      PlatformKind.windows => _installWindows(filePath: filePath, updatesDir: updatesDir),
      PlatformKind.android => _installAndroid(filePath: filePath),
      PlatformKind.ios ||
      PlatformKind.tvos ||
      PlatformKind.unsupported => const UpdateInstallResult(
        UpdateInstallResultKind.unsupported,
      ),
    };
  }

  Future<UpdateInstallResult> _installAndroid({required String filePath}) async {
    final allowed = await canRequestPackageInstalls();
    if (!allowed) {
      return const UpdateInstallResult(
        UpdateInstallResultKind.permissionRequired,
        message: 'Allow GenoTV to install unknown apps to continue.',
      );
    }
    try {
      final response = asMap(
        await _channel.invoke(PlatformMethods.updateInstallApk, {'path': filePath}),
      );
      if (response['permissionRequired'] == true) {
        return const UpdateInstallResult(
          UpdateInstallResultKind.permissionRequired,
          message: 'Allow GenoTV to install unknown apps to continue.',
        );
      }
      if (response['launched'] == true || response['supported'] == true) {
        return const UpdateInstallResult(UpdateInstallResultKind.launched);
      }
      return UpdateInstallResult(
        UpdateInstallResultKind.failed,
        message: stringValue(response['reason']) ?? 'Failed to launch Android installer.',
      );
    } on Object catch (e, stack) {
      _logger?.error('Android APK install failed', error: e, stack: stack);
      return UpdateInstallResult(
        UpdateInstallResultKind.failed,
        message: 'Failed to launch Android installer: $e',
      );
    }
  }

  Future<UpdateInstallResult> _installMacOs({
    required String filePath,
    required String updatesDir,
  }) async {
    final appBundle = resolveMacOsAppBundlePath(Platform.resolvedExecutable);
    if (!isWritableMacOsAppBundle(appBundle)) {
      try {
        _logger?.info('Opening DMG in Finder (non-writable bundle: $appBundle)');
        await Process.start('/usr/bin/open', [filePath], mode: ProcessStartMode.detached);
        return const UpdateInstallResult(UpdateInstallResultKind.fallbackOpened);
      } on Object catch (e, stack) {
        _logger?.error('Failed to open DMG in Finder', error: e, stack: stack);
        return UpdateInstallResult(
          UpdateInstallResultKind.failed,
          message: 'Could not open update disk image: $e',
        );
      }
    }

    try {
      final dir = Directory(updatesDir);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final scriptPath = '$updatesDir/apply_update.sh';
      final logPath = '$updatesDir/install.log';
      final mountPoint = '$updatesDir/mount_$pid';
      final script = buildMacOsInstallScript(
        appPid: pid,
        dmgPath: filePath,
        appBundlePath: appBundle!,
        mountPoint: mountPoint,
        logPath: logPath,
        scriptPath: scriptPath,
      );
      final scriptFile = File(scriptPath);
      await scriptFile.writeAsString(script);
      await Process.run('/bin/chmod', ['+x', scriptPath]);
      await Process.start(
        '/bin/sh',
        [scriptPath],
        mode: ProcessStartMode.detached,
      );
      return const UpdateInstallResult(UpdateInstallResultKind.launchedNeedsExit);
    } on Object catch (e, stack) {
      _logger?.error('Failed to launch macOS update helper', error: e, stack: stack);
      return UpdateInstallResult(
        UpdateInstallResultKind.failed,
        message: 'Could not start update installer: $e',
      );
    }
  }

  Future<UpdateInstallResult> _installWindows({
    required String filePath,
    required String updatesDir,
  }) async {
    try {
      final dir = Directory(updatesDir);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final scriptPath = '$updatesDir\\apply_update.cmd';
      final logPath = '$updatesDir\\install.log';
      final script = buildWindowsInstallScript(
        appPid: pid,
        installerPath: filePath,
        executablePath: Platform.resolvedExecutable,
        logPath: logPath,
      );
      await File(scriptPath).writeAsString(script);
      await Process.start(
        'cmd.exe',
        ['/c', scriptPath],
        mode: ProcessStartMode.detached,
      );
      return const UpdateInstallResult(UpdateInstallResultKind.launchedNeedsExit);
    } on Object catch (e, stack) {
      _logger?.error('Failed to launch Windows update helper', error: e, stack: stack);
      return UpdateInstallResult(
        UpdateInstallResultKind.failed,
        message: 'Could not start Windows installer: $e',
      );
    }
  }
}
