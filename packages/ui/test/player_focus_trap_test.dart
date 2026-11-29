import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

void main() {
  mouseTests();
  testWidgets('a page under the player cannot take focus from the video', (
    tester,
  ) async {
    final poster = FocusNode(debugLabel: 'poster-behind');
    addTearDown(poster.dispose);
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        home: Scaffold(
          body: Focus(focusNode: poster, child: const Text('home')),
        ),
      ),
    );
    nav.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          body: PlayerGestureSurface(
            chromeVisible: false,
            onToggleChrome: () {},
            onRevealChrome: () {},
            onPlayPause: () {},
            onSeekBackward: () {},
            onSeekForward: () {},
            child: const SizedBox.expand(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'player-surface');

    poster.requestFocus();
    await tester.pump();
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'player-surface');
  });
}

void mouseTests() {
  testWidgets('moving the mouse over the video reveals the hidden controls', (
    tester,
  ) async {
    var reveals = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: PlayerGestureSurface(
          chromeVisible: false,
          onToggleChrome: () {},
          onRevealChrome: () => reveals++,
          onPlayPause: () {},
          onSeekBackward: () {},
          onSeekForward: () {},
          child: const SizedBox.expand(),
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: const Offset(10, 10));
    await mouse.moveTo(const Offset(200, 200));
    expect(reveals, greaterThan(0));
  });
}
