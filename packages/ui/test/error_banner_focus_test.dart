import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

Widget _tvHost(Widget child) => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  theme: AppTheme.dark(tv: true),
  home: AdaptiveBehavior(
    capabilities: const PlatformCapabilities.directionalPad(),
    child: Scaffold(body: Center(child: child)),
  ),
);

void main() {
  testWidgets(
    'P05: TV loading -> PartialStateBanner(onDismiss) auto-focuses Dismiss and Select dismisses',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 720));
      var dismissed = 0;
      var showError = false;
      late StateSetter update;

      await tester.pumpWidget(
        _tvHost(
          StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return showError
                  ? PartialStateBanner(
                      message: 'Not enough memory to buffer this stream.',
                      onDismiss: () => dismissed++,
                    )
                  : const StateSkeleton(layout: SkeletonLayout.player);
            },
          ),
        ),
      );
      await tester.pump();

      update(() => showError = true);
      await tester.pump();
      await tester.pump();

      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'error-banner-dismiss',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(dismissed, 1);
    },
  );

  testWidgets(
    'P05: PartialStateBanner with Retry and Dismiss focuses Retry and D-pad Right reaches Dismiss',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 720));
      var retried = 0;
      var dismissed = 0;

      await tester.pumpWidget(
        _tvHost(
          PartialStateBanner(
            message: 'Playback failed.',
            onRetry: () => retried++,
            onDismiss: () => dismissed++,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'error-banner-retry',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'error-banner-dismiss',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(dismissed, 1);
      expect(retried, 0);
    },
  );

  testWidgets(
    'P05: ConnectionOutageBanner dynamically becoming visible focuses Retry and D-pad Right reaches Dismiss',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 720));
      final controller = ConnectionOutageController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        _tvHost(
          ConnectionOutageBanner(
            controller: controller,
            onRetry: () async {},
          ),
        ),
      );
      await tester.pump();

      controller.updateConnection(healthy: false);
      await tester.pump();
      await tester.pump();

      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'connection-outage-retry',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'connection-outage-dismiss',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pump();
      expect(controller.visible, isFalse);
    },
  );
}
