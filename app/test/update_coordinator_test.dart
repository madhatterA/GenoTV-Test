import 'dart:async';

import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/update_coordinator.dart';

class _CoordinatorTestController implements AppUpdateController {
  _CoordinatorTestController(this._state);

  final _stream = StreamController<UpdateState>.broadcast();
  UpdateState _state;
  int autoCheckCalls = 0;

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
    if (!manual) autoCheckCalls++;
  }

  @override
  Future<void> startDownload() async {}

  @override
  Future<void> cancelDownload() async {}

  @override
  Future<void> installAndReopen() async {}

  @override
  void dismissForSession() {}

  @override
  Future<void> skipCurrentVersion() async {}

  @override
  Future<void> setAutoCheckEnabled(bool enabled) async {}

  @override
  Future<void> openInstallPermissionSettings() async {}

  @override
  Future<void> dispose() async => _stream.close();
}

const _release = UpdateRelease(
  tagName: 'v0.6.0',
  version: '0.6.0',
  releaseName: 'GenoTV v0.6.0',
  releaseNotes: 'Fixes',
  htmlUrl: 'https://example',
  assetName: 'GenoTV-v0.6.0-macos.dmg',
  downloadUrl: 'https://example/app.dmg',
  assetSizeBytes: 1024,
);

Widget _host(Widget child) => MaterialApp(
  theme: AppTheme.dark(tv: false),
  localizationsDelegates: AppStrings.localizationsDelegates,
  supportedLocales: AppStrings.supportedLocales,
  home: AdaptiveBehavior(
    capabilities: const PlatformCapabilities(),
    child: child,
  ),
);

void main() {
  testWidgets('defers UpdateAvailableDialog while playback is active', (tester) async {
    final playbackActive = ValueNotifier<bool>(true);
    addTearDown(playbackActive.dispose);
    final ctrl = _CoordinatorTestController(
      const UpdateState(isSupported: true, currentVersion: '0.4.5+22'),
    );
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      _host(
        UpdateCoordinator(
          controller: ctrl,
          playbackActive: playbackActive,
          startupDelay: const Duration(milliseconds: 20),
          child: const Scaffold(body: Text('home')),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(ctrl.autoCheckCalls, 1);

    ctrl.emit(
      ctrl.state.copyWith(
        status: UpdateStatus.available,
        availableRelease: _release,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Update Available'), findsNothing);

    playbackActive.value = false;
    await tester.pumpAndSettle();
    expect(find.text('Update Available'), findsOneWidget);
  });

  testWidgets('never runs startup check when unsupported (iOS/tvOS)', (tester) async {
    final playbackActive = ValueNotifier<bool>(false);
    addTearDown(playbackActive.dispose);
    final ctrl = _CoordinatorTestController(
      const UpdateState(isSupported: false, currentVersion: '0.4.5+22'),
    );
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      _host(
        UpdateCoordinator(
          controller: ctrl,
          playbackActive: playbackActive,
          startupDelay: const Duration(milliseconds: 10),
          child: const Scaffold(body: Text('home')),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(ctrl.autoCheckCalls, 0);
  });
}
