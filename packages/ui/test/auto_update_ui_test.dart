import 'dart:async';

import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

class _FakeUpdateController implements AppUpdateController {
  _FakeUpdateController(this._state);

  final _stream = StreamController<UpdateState>.broadcast(sync: true);
  UpdateState _state;

  int checkCalls = 0;
  int downloadCalls = 0;
  int installCalls = 0;
  int dismissCalls = 0;
  int skipCalls = 0;
  int permissionCalls = 0;
  bool? lastAutoCheck;

  void emit(UpdateState next) {
    _state = next;
    _stream.add(next);
  }

  @override
  UpdateState get state => _state;

  @override
  Stream<UpdateState> get stateStream => _stream.stream;

  @override
  Future<void> checkForUpdates({bool manual = false}) async {
    checkCalls++;
  }

  @override
  Future<void> startDownload() async {
    downloadCalls++;
  }

  @override
  Future<void> cancelDownload() async {}

  @override
  Future<void> installAndReopen() async {
    installCalls++;
  }

  @override
  void dismissForSession() {
    dismissCalls++;
  }

  @override
  Future<void> skipCurrentVersion() async {
    skipCalls++;
  }

  @override
  Future<void> setAutoCheckEnabled(bool enabled) async {
    lastAutoCheck = enabled;
    emit(_state.copyWith(autoCheckEnabled: enabled));
  }

  @override
  Future<void> openInstallPermissionSettings() async {
    permissionCalls++;
  }

  @override
  Future<void> dispose() async {
    await _stream.close();
  }
}

const _sampleRelease = UpdateRelease(
  tagName: 'v0.5.0',
  version: '0.5.0',
  buildNumber: 30,
  releaseName: 'GenoTV v0.5.0',
  releaseNotes: 'Faster playback startup and smoother TV focus.',
  htmlUrl: 'https://github.com/madhatterA/GenoTV/releases/tag/v0.5.0',
  assetName: 'GenoTV-v0.5.0-macos.dmg',
  downloadUrl: 'https://example/GenoTV-v0.5.0-macos.dmg',
  assetSizeBytes: 50 * 1024 * 1024,
  expectedSha256: 'abc',
);

Widget _wrap(Widget child, {bool tv = false}) => MaterialApp(
  theme: AppTheme.dark(tv: tv),
  localizationsDelegates: AppStrings.localizationsDelegates,
  supportedLocales: AppStrings.supportedLocales,
  home: AdaptiveBehavior(
    capabilities: tv
        ? const PlatformCapabilities.directionalPad()
        : const PlatformCapabilities(),
    child: Scaffold(body: child),
  ),
);

void main() {
  testWidgets('UpdateAvailableDialog renders version, notes, and callbacks', (tester) async {
    var updated = false;
    var later = false;
    var skipped = false;
    await tester.pumpWidget(
      _wrap(
        UpdateAvailableDialog(
          state: const UpdateState(
            isSupported: true,
            currentVersion: '0.4.5+22',
            status: UpdateStatus.available,
            availableRelease: _sampleRelease,
          ),
          onUpdate: () => updated = true,
          onLater: () => later = true,
          onSkip: () => skipped = true,
        ),
        tv: true,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Update Available'), findsOneWidget);
    expect(find.textContaining('50.0 MB'), findsOneWidget);
    expect(find.textContaining('Faster playback startup'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('update-now-button')));
    await tester.tap(find.byKey(const ValueKey<String>('update-later-button')));
    await tester.tap(find.byKey(const ValueKey<String>('update-skip-button')));
    expect(updated, isTrue);
    expect(later, isTrue);
    expect(skipped, isTrue);
  });

  testWidgets('UpdateDownloadOverlay shows percentage and never steals focus', (tester) async {
    final ctrl = _FakeUpdateController(
      const UpdateState(
        isSupported: true,
        currentVersion: '0.4.5+22',
        status: UpdateStatus.downloading,
        availableRelease: _sampleRelease,
        progress: 0.42,
      ),
    );
    addTearDown(ctrl.dispose);

    var readyTapped = false;
    final focusNode = FocusNode();
    addTearDown(focusNode.dispose);

    await tester.pumpWidget(
      _wrap(
        Stack(
          children: [
            Focus(focusNode: focusNode, autofocus: true, child: const SizedBox.expand()),
            UpdateDownloadOverlay(
              controller: ctrl,
              onTapReady: () => readyTapped = true,
            ),
          ],
        ),
        tv: true,
      ),
    );
    await tester.pump();

    expect(find.text('Updating…'), findsOneWidget);
    expect(find.text('42%'), findsOneWidget);
    expect(focusNode.hasFocus, isTrue);

    final excludeFocus = tester.widget<ExcludeFocus>(
      find.ancestor(
        of: find.byKey(const ValueKey<String>('update-overlay-pill')),
        matching: find.byType(ExcludeFocus),
      ).first,
    );
    expect(excludeFocus.excluding, isTrue);

    ctrl.emit(ctrl.state.copyWith(status: UpdateStatus.verifying, progress: null));
    await tester.pump();
    expect(find.text('Verifying…'), findsOneWidget);

    ctrl.emit(ctrl.state.copyWith(status: UpdateStatus.readyToInstall, progress: 1.0));
    await tester.pump();
    expect(find.text('Update Ready'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('update-overlay-pill')));
    expect(readyTapped, isTrue);

    ctrl.emit(ctrl.state.copyWith(isSupported: false));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('update-overlay-pill')), findsNothing);
  });

  testWidgets('UpdateReadyToInstallDialog supports normal and permission states', (tester) async {
    var installed = false;
    var openedSettings = false;
    await tester.pumpWidget(
      _wrap(
        UpdateReadyToInstallDialog(
          state: const UpdateState(
            isSupported: true,
            currentVersion: '0.4.5+22',
            status: UpdateStatus.readyToInstall,
            availableRelease: _sampleRelease,
          ),
          onInstall: () => installed = true,
          onLater: () {},
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey<String>('update-install-now-button')));
    expect(installed, isTrue);

    await tester.pumpWidget(
      _wrap(
        UpdateReadyToInstallDialog(
          state: const UpdateState(
            isSupported: true,
            currentVersion: '0.4.5+22',
            status: UpdateStatus.readyToInstall,
            availableRelease: _sampleRelease,
            permissionRequired: true,
          ),
          onInstall: () {},
          onLater: () {},
          onOpenPermissionSettings: () => openedSettings = true,
        ),
      ),
    );
    expect(find.text('Install Permission Required'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('update-permission-button')));
    expect(openedSettings, isTrue);
  });

  testWidgets('SettingsScreen hides auto-update controls when unsupported and shows when supported', (tester) async {
    final store = MemorySettingsStore();
    await store.load();
    final settings = AppSettings(store);

    final unsupportedCtrl = _FakeUpdateController(
      const UpdateState(isSupported: false, currentVersion: '0.4.5+22'),
    );
    addTearDown(unsupportedCtrl.dispose);

    final report = CapabilityReport(
      hardwareDecode: false,
      decoders: const [],
      hdrOutput: false,
      hdrFormats: const [],
      displayModeSwitching: false,
      audioPassthrough: false,
      passthroughFormats: const [],
      diagnostics: const {},
    );
    await tester.pumpWidget(
      _wrap(
        SettingsScreen(
          settings: settings,
          capabilities: report,
          available: const {},
          updateController: unsupportedCtrl,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('update-settings-group')), findsNothing);

    final supportedCtrl = _FakeUpdateController(
      const UpdateState(isSupported: true, currentVersion: '0.4.5+22'),
    );
    addTearDown(supportedCtrl.dispose);

    await tester.pumpWidget(
      _wrap(
        SettingsScreen(
          settings: settings,
          capabilities: report,
          available: const {},
          updateController: supportedCtrl,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('update-settings-group')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('update-auto-check')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('update-check-now')), findsOneWidget);
  });
}
