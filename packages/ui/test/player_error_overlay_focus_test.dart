import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:contracts/fakes.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

void main() {
  testWidgets(
    'P06: PlayerErrorOverlay buttons are focusable at frame 0, blocked < 300ms, active >= 300ms',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 720));
      final chrome = PlayerChromeController()..showError();
      addTearDown(chrome.dispose);
      var retried = 0;
      var another = 0;
      var closed = 0;

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: true),
          home: AdaptiveBehavior(
            capabilities: const PlatformCapabilities.directionalPad(),
            child: Scaffold(
              body: PlayerErrorOverlay(
                failure: PlaybackFailure.openFailed(cause: StateError('404')),
                chrome: chrome,
                onRetry: () => retried++,
                onTryAnotherSource: () => another++,
                onClose: () => closed++,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // Frame 0 (within 300ms guard): all three buttons have non-null callbacks
      // so D-pad can reach them immediately, and Retry holds focus.
      expect(
        tester
            .widget<AppButton>(find.byKey(const ValueKey('player-error-retry')))
            .onActivate,
        isNotNull,
      );
      expect(
        tester
            .widget<AppButton>(
              find.byKey(const ValueKey('player-error-another')),
            )
            .onActivate,
        isNotNull,
      );
      expect(
        tester
            .widget<AppButton>(
              find.byKey(const ValueKey('player-error-dismiss')),
            )
            .onActivate,
        isNotNull,
      );
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'player-error-retry',
      );

      // D-pad Right reaches Try Another Source and Close during the 300ms guard.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'player-error-another',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(another, 0, reason: 'Select ignored during 300ms guard');

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'player-error-dismiss',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(closed, 0, reason: 'Close ignored during 300ms guard');

      // After 300ms guard elapses, Select activates Close and Try Another Source.
      await tester.pump(const Duration(milliseconds: 300));
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(closed, 1);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'player-error-another',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(another, 1);
      expect(retried, 0);
    },
  );

  testWidgets(
    'P06/N08: PlayerErrorOverlay traps arrows inside PlayerScreen so player-back cannot steal focus',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 720));
      final controller = FakePlaybackController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: PlayerScreen(
            controller: controller,
            videoSurface: const FakeVideoSurface(),
            setSystemUiMode: (_) async {},
            onChangeSource: () {},
          ),
        ),
      );
      controller.failWith(PlaybackFailure.openFailed(cause: StateError('404')));
      await tester.pump();
      await tester.pump();

      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'player-error-retry',
      );
      for (final key in [
        LogicalKeyboardKey.arrowUp,
        LogicalKeyboardKey.arrowLeft,
        LogicalKeyboardKey.arrowUp,
        LogicalKeyboardKey.arrowDown,
      ]) {
        await tester.sendKeyEvent(key);
        await tester.pump();
        expect(
          FocusManager.instance.primaryFocus?.debugLabel,
          isNot('player-back'),
          reason: '$key must not escape PlayerErrorOverlay to player-back',
        );
      }
    },
  );
}
