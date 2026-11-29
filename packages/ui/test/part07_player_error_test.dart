import 'package:contracts/contracts.dart';
import 'package:contracts/fakes.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/fixture_artwork.dart';
import 'support/surface_size.dart';

Widget _host(Widget child) => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  theme: AppTheme.dark(tv: false),
  home: Scaffold(body: child),
);

class _Surface extends FakeVideoSurface {}

const _retry = ValueKey<String>('player-error-retry');
const _another = ValueKey<String>('player-error-another');
const _close = ValueKey<String>('player-error-dismiss');

void main() {
  group('error card', () {
    Future<FakePlaybackController> pumpError(
      WidgetTester tester, {
      VoidCallback? onChangeSource,
      VoidCallback? onExit,
    }) async {
      await setLogicalSize(tester, const Size(1280, 800));
      final controller = FakePlaybackController();
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: PlayerScreen(
            controller: controller,
            videoSurface: _Surface(),
            setSystemUiMode: (_) async {},
            onChangeSource: onChangeSource,
            onExit: onExit,
          ),
        ),
      );
      controller.failWith(
        PlaybackFailure.openFailed(cause: StateError('fixture')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      return controller;
    }

    testWidgets('buttons are Retry, Try another source, Close; Retry focused', (
      tester,
    ) async {
      var other = 0, exits = 0;
      final controller = await pumpError(
        tester,
        onChangeSource: () => other++,
        onExit: () => exits++,
      );
      final retryX = tester.getTopLeft(find.byKey(_retry)).dx;
      final otherX = tester.getTopLeft(find.byKey(_another)).dx;
      final closeX = tester.getTopLeft(find.byKey(_close)).dx;
      expect(retryX, lessThan(otherX));
      expect(otherX, lessThan(closeX));
      expect(
        FocusManager.instance.primaryFocus!.context!
            .findAncestorWidgetOfExactType<AppButton>()
            ?.key,
        _retry,
      );
      expect(find.text('Try another source'), findsOneWidget);
      expect(find.text('Close'), findsOneWidget);
      await tester.tap(find.byKey(_another));
      expect(other, 1);
      await tester.tap(find.byKey(_close));
      expect(exits, 1);
      await controller.dispose();
    });

    testWidgets('message is body style under a short title', (tester) async {
      final controller = await pumpError(tester);
      expect(find.text("Couldn't play this"), findsOneWidget);
      final context = tester.element(
        find.byKey(const ValueKey<String>('player-error-message')),
      );
      final tokens = RivuletTokens.of(context);
      final style = tester
          .widget<AppText>(
            find.byKey(const ValueKey<String>('player-error-message')),
          )
          .style;
      expect(style?.fontSize, tokens.typeStyles.body.fontSize);
      expect(find.byKey(_another), findsNothing);
      await controller.dispose();
    });
  });

  group('Up next overlay', () {
    testWidgets('Play now focused, Cancel one press down, Back cancels', (
      tester,
    ) async {
      await setLogicalSize(tester, const Size(1920, 1080));
      var dismissed = 0;
      final key = GlobalKey<PostVideoOverlayState>();
      await tester.pumpWidget(
        _host(
          PostVideoOverlay(
            key: key,
            nextTitle: 'Next',
            onPlayNext: () {},
            onDismiss: () => dismissed++,
          ),
        ),
      );
      await tester.pump();
      final playNext = find.byKey(
        const ValueKey<String>('post-video-play-next'),
      );
      expect(
        FocusManager.instance.primaryFocus!.context!
            .findAncestorWidgetOfExactType<ElevatedButton>()
            ?.key,
        const ValueKey<String>('post-video-play-next'),
      );
      expect(playNext, findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      final focused = FocusManager.instance.primaryFocus!.context!;
      expect(
        focused.findAncestorWidgetOfExactType<TextButton>() != null,
        isTrue,
      );
      expect(
        find.descendant(
          of: find.byWidget(
            focused.findAncestorWidgetOfExactType<TextButton>()!,
          ),
          matching: find.text('Cancel countdown'),
        ),
        findsOneWidget,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(dismissed, 0, reason: 'first Back only cancels the countdown');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      expect(dismissed, 1);
    });
  });

  group('desktop pill', () {
    Future<void> pump(WidgetTester tester, VoidCallback? next) async {
      await setLogicalSize(tester, const Size(1280, 800));
      final controller = FakePlaybackController();
      await tester.pumpWidget(
        _host(
          Align(
            alignment: Alignment.bottomCenter,
            child: PlayerDesktopPill(
              controller: controller,
              state: controller.currentState,
              onNextEpisode: next,
            ),
          ),
        ),
      );
    }

    testWidgets('Next episode shows only with a next episode', (tester) async {
      var played = 0;
      await pump(tester, () => played++);
      final button = find.byKey(
        const ValueKey<String>('desktop-action-nextEpisode'),
      );
      expect(button, findsOneWidget);
      await tester.tap(button);
      expect(played, 1);
      await pump(tester, null);
      expect(button, findsNothing);
    });
  });
}
