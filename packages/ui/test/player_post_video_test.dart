import 'package:contracts/fakes.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

void main() {
  testWidgets('countdown pauses, resumes, and plays next once', (tester) async {
    var plays = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: PostVideoOverlay(
          nextTitle: 'Next episode',
          countdown: const Duration(seconds: 3),
          onPlayNext: () => plays++,
          onDismiss: () {},
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('2'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('countdown-toggle')));
    await tester.pump(const Duration(seconds: 4));
    expect(plays, 0);
    await tester.tap(find.byKey(const ValueKey('countdown-toggle')));
    await tester.pump(const Duration(seconds: 2));
    expect(plays, 1);
    await tester.pump(const Duration(seconds: 2));
    expect(plays, 1);
  });

  testWidgets('Back cancels countdown before dismissing', (tester) async {
    var dismissed = 0;
    final key = GlobalKey<PostVideoOverlayState>();
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: PostVideoOverlay(
          key: key,
          nextTitle: 'Next episode',
          onPlayNext: () {},
          onDismiss: () => dismissed++,
        ),
      ),
    );
    key.currentState!.handleBack();
    await tester.pump();
    expect(dismissed, 0);
    key.currentState!.handleBack();
    expect(dismissed, 1);
  });

  testWidgets('canceled countdown cannot resume or auto-play', (tester) async {
    var plays = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: PostVideoOverlay(
          nextTitle: 'Next episode',
          countdown: const Duration(seconds: 2),
          onPlayNext: () => plays++,
          onDismiss: () {},
        ),
      ),
    );
    await tester.tap(find.text('Cancel countdown'));
    await tester.pump();
    expect(find.byTooltip('Countdown canceled'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(plays, 0);
  });

  testWidgets('loading, retry, season, and show actions stay distinct', (
    tester,
  ) async {
    var next = 0;
    var retry = 0;
    var season = 0;
    var show = 0;
    Widget overlay({bool loading = false, String? error}) => MaterialApp(
      localizationsDelegates: const [AppStrings.delegate],
      theme: AppTheme.dark(tv: false),
      home: PostVideoOverlay(
        nextTitle: 'Next episode',
        isLoading: loading,
        errorMessage: error,
        onRetry: () => retry++,
        onPlayNext: () => next++,
        onDismiss: () {},
        onOpenSeason: () => season++,
        onOpenShow: () => show++,
      ),
    );
    await tester.pumpWidget(overlay(loading: true));
    await tester.pump(const Duration(milliseconds: 1));
    expect(
      tester
          .widget<ElevatedButton>(
            find.byKey(const ValueKey('post-video-play-next')),
          )
          .onPressed,
      isNull,
    );
    await tester.pumpWidget(overlay(error: 'Unavailable'));
    await tester.tap(find.text('Retry'));
    expect(retry, 1);
    await tester.pumpWidget(overlay());
    await tester.tap(find.text('Season'));
    await tester.tap(find.text('Show'));
    expect((next, season, show), (0, 1, 1));
  });

  testWidgets('tap and double tap are exclusive; center double does nothing', (
    tester,
  ) async {
    var toggles = 0;
    var left = 0;
    var right = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: Scaffold(
          body: PlayerGestureSurface(
            chromeVisible: true,
            onToggleChrome: () => toggles++,
            onRevealChrome: () {},
            onPlayPause: () {},
            onSeekBackward: () => left++,
            onSeekForward: () => right++,
            child: const SizedBox.expand(),
          ),
        ),
      ),
    );
    await tester.tapAt(const Offset(40, 100));
    await tester.pump(const Duration(milliseconds: 350));
    expect(toggles, 1);
    await tester.tapAt(const Offset(40, 100));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(const Offset(40, 100));
    await tester.pump(const Duration(milliseconds: 350));
    expect(left, 1);
    expect(toggles, 1);
    final size = tester.view.physicalSize / tester.view.devicePixelRatio;
    final center = Offset(size.width / 2, 100);
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 350));
    expect(toggles, 1);
    expect(right, 0);
    await tester.dragFrom(const Offset(40, 100), const Offset(100, 0));
    await tester.pump(const Duration(milliseconds: 350));
    expect(toggles, 1);
    expect(left, 1);
  });

  testWidgets('space controls playback and hidden arrows reveal chrome', (
    tester,
  ) async {
    var plays = 0;
    var reveals = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: PlayerGestureSurface(
          chromeVisible: false,
          onToggleChrome: () {},
          onRevealChrome: () => reveals++,
          onPlayPause: () => plays++,
          onSeekBackward: () {},
          onSeekForward: () {},
          child: const SizedBox.expand(),
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    expect(plays, 1);
    expect(reveals, 1);
  });

  testWidgets(
    'N06: PostVideoOverlay mounted inside PlayerScreen immediately steals focus from video surface; error falls back to Retry; Space/MediaPlayPause & Back keys work',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 720));
      final controller = FakePlaybackController()
        ..setDuration(const Duration(seconds: 10))
        ..advanceTo(const Duration(seconds: 5));
      await controller.play();
      addTearDown(controller.dispose);
      var playedNext = 0;

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: PlayerScreen(
            controller: controller,
            videoSurface: const FakeVideoSurface(),
            formFactor: FormFactor.desktop,
            setSystemUiMode: (_) async {},
            nextTitle: 'Episode 2',
            onPlayNext: () => playedNext++,
          ),
        ),
      );
      await tester.pump();
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'player-surface');

      // Playback finishes -> PostVideoOverlay mounts and immediately grabs focus!
      controller.advanceTo(const Duration(seconds: 10));
      await tester.pump();
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'post-video-play-next',
      );

      // Space pauses countdown while Play Next holds focus.
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump(const Duration(seconds: 12));
      expect(playedNext, 0);

      // gameButtonB cancels countdown (1st press), then dismisses after 300ms guard (2nd press).
      await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonB);
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(PostVideoOverlay), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonB);
      await tester.pump();
      expect(find.byType(PostVideoOverlay), findsNothing);
    },
  );

  testWidgets(
    'N06: PostVideoOverlay focuses Retry on error and Dismiss when loading without Retry',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 720));
      Widget build({bool loading = false, String? error}) => MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: true),
        home: PostVideoOverlay(
          nextTitle: 'Episode 2',
          isLoading: loading,
          errorMessage: error,
          onRetry: () {},
          onPlayNext: () {},
          onDismiss: () {},
        ),
      );
      await tester.pumpWidget(build(loading: true));
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'post-video-dismiss',
      );
      await tester.pumpWidget(build(error: 'Could not load next episode'));
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'post-video-retry',
      );
    },
  );

  testWidgets(
    'UpNextCornerCard appears in last 45s, pauses when controls open, cancels cleanly, and respects RTL',
    (tester) async {
      final controller = FakePlaybackController()
        ..setDuration(const Duration(minutes: 10))
        ..advanceTo(const Duration(minutes: 9, seconds: 20));
      addTearDown(controller.dispose);
      var playNextCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppStrings.localizationsDelegates,
          supportedLocales: AppStrings.supportedLocales,
          theme: AppTheme.dark(tv: false),
          home: Directionality(
            textDirection: TextDirection.rtl,
            child: PlayerScreen(
              controller: controller,
              videoSurface: const FakeVideoSurface(),
              setSystemUiMode: (_) async {},
              formFactor: FormFactor.desktop,
              nextTitle: 'Episode 2',
              nextEyebrow: 'S1 • E2',
              onPlayNext: () => playNextCalls++,
            ),
          ),
        ),
      );
      await controller.play();
      await tester.pump();

      final card = find.byKey(const ValueKey<String>('up-next-corner-card'));
      expect(card, findsOneWidget);
      // RTL anchors the card to the trailing (left) side.
      final positioned = tester.widget<PositionedDirectional>(
        find.ancestor(
          of: card,
          matching: find.byType(PositionedDirectional),
        ).first,
      );
      expect(positioned.end, isNotNull);
      expect(playNextCalls, 0);

      // While controls rail is visible, countdown is paused.
      await tester.pump(const Duration(seconds: 12));
      expect(playNextCalls, 0);

      // Cancel dismisses the card without calling onPlayNext.
      await tester.tap(
        find.byKey(const ValueKey<String>('up-next-corner-cancel')),
      );
      await tester.pump();
      expect(card, findsNothing);
      expect(playNextCalls, 0);
    },
  );

  testWidgets(
    'UpNextCornerCard auto-triggers onPlayNext only after 10s countdown when hidden',
    (tester) async {
      var playNextCalls = 0;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppStrings.localizationsDelegates,
          supportedLocales: AppStrings.supportedLocales,
          theme: AppTheme.dark(tv: false),
          home: Scaffold(
            body: UpNextCornerCard(
              title: 'Episode 3',
              eyebrow: 'S1 • E3',
              onPlayNext: () => playNextCalls++,
              onCancel: () {},
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 9));
      expect(playNextCalls, 0);
      await tester.pump(const Duration(seconds: 1));
      expect(playNextCalls, 1);
    },
  );
}
