import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

AppDestination _dest(String id) => AppDestination(
  id: id,
  label: id,
  icon: Icons.home_filled,
  builder: (ctx) => Scaffold(
    body: Center(
      child: ElevatedButton(
        key: ValueKey<String>('push-$id'),
        onPressed: () => Navigator.of(
          ctx,
        ).push<void>(MaterialPageRoute<void>(builder: (_) => const Scaffold())),
        child: const Text('push'),
      ),
    ),
  ),
);

void main() {
  // Menu on the Apple TV: the engine leaves it to the system (app exits to
  // Apple TV home) only when the framework says it handles no back press.
  testWidgets('Home root lets the system handle Back, a pushed page does not', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(1920, 1080));
    final handles = <bool>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'SystemNavigator.setFrameworkHandlesBack') {
          handles.add(call.arguments as bool);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: true),
        home: AppShell(
          activeId: 'home',
          exitOnRootBack: true,
          destinations: [_dest('home'), _dest('settings')],
        ),
      ),
    );
    await tester.pumpAndSettle();
    bool frameworkHandles() => handles.last;
    expect(
      frameworkHandles(),
      isFalse,
      reason: 'home root: system handles Menu',
    );

    tester
        .widget<ElevatedButton>(find.byKey(const ValueKey<String>('push-home')))
        .onPressed!();
    await tester.pumpAndSettle();
    expect(frameworkHandles(), isTrue, reason: 'pushed page: app pops it');

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(frameworkHandles(), isFalse);
  });

  testWidgets(
    'Siri Remote start() turns swipe focus off and forwards touches',
    (tester) async {
      final calls = <MethodCall>[];
      const button = MethodChannel('flutter/tv_remote', JSONMethodCodec());
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(button, (
        call,
      ) async {
        calls.add(call);
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          button,
          null,
        ),
      );
      final remote = SiriRemote();
      addTearDown(remote.dispose);
      await remote.start();
      expect(calls.single.method, 'configure');
      expect(
        (calls.single.arguments as Map)['continuousSwipeMoveThreshold'],
        SiriRemote.swipeNeverMoves,
      );

      final seen = <SiriTouch>[];
      remote.touches.listen(seen.add);
      const codec = JSONMessageCodec();
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'flutter/tv_remote_touches',
        codec.encodeMessage(<String, dynamic>{
          'type': 'move',
          'x': 0.5,
          'y': -0.25,
        }),
        (_) {},
      );
      await tester.pump();
      expect(seen.single.phase, 'move');
      expect(seen.single.x, 0.5);
    },
  );

  group('N15 TV hold-to-repeat, root-only Left-to-menu, and vertical retrace', () {
    testWidgets(
      'KeyRepeatEvent stays trapped in open menu drawer and crosses scopes vertically',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 720));
        final shellKey = GlobalKey<AppShellState>();
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: const [AppStrings.delegate],
            theme: AppTheme.dark(tv: true),
            home: AdaptiveBehavior(
              capabilities: const PlatformCapabilities.directionalPad(),
              child: AppShell(
                key: shellKey,
                activeId: 'home',
                destinations: [
                  AppDestination(
                    id: 'home',
                    label: 'Home',
                    icon: Icons.home_filled,
                    builder: (_) => Scaffold(
                      body: Padding(
                        padding: const EdgeInsets.only(top: 120, left: 60),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            for (var i = 0; i < 3; i++)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 24),
                                child: FocusScope(
                                  child: ElevatedButton(
                                    key: ValueKey<String>('scope-row-$i'),
                                    autofocus: i == 0,
                                    onPressed: () {},
                                    child: Text('scope-row-$i'),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  _dest('movies'),
                  _dest('settings'),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          Focus.of(tester.element(find.text('scope-row-0'))).hasPrimaryFocus,
          isTrue,
        );

        // Hold Down: KeyDown moves 0 -> 1, KeyRepeat moves 1 -> 2 across scopes.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        expect(
          Focus.of(tester.element(find.text('scope-row-1'))).hasPrimaryFocus,
          isTrue,
        );
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        expect(
          Focus.of(tester.element(find.text('scope-row-2'))).hasPrimaryFocus,
          isTrue,
        );
        await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();

        // Open menu drawer with Left, then hold Left (repeat events) -> stays inside panel!
        await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pumpAndSettle();
        expect(shellKey.currentState!.menuOpen, isTrue);
        final inPanelBefore = FocusManager.instance.primaryFocus;
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        expect(shellKey.currentState!.menuOpen, isTrue);
        expect(FocusManager.instance.primaryFocus, inPanelBefore);
      },
    );

    testWidgets(
      'TV Left crosses sibling same-band scopes first and never opens menu on pushed pages',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 720));
        final shellKey = GlobalKey<AppShellState>();
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: const [AppStrings.delegate],
            theme: AppTheme.dark(tv: true),
            home: AdaptiveBehavior(
              capabilities: const PlatformCapabilities.directionalPad(),
              child: AppShell(
                key: shellKey,
                activeId: 'home',
                destinations: [
                  AppDestination(
                    id: 'home',
                    label: 'Home',
                    icon: Icons.home_filled,
                    builder: (ctx) => Scaffold(
                      body: Padding(
                        padding: const EdgeInsets.only(top: 120, left: 60),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            FocusScope(
                              child: ElevatedButton(
                                key: const ValueKey<String>('left-scope-btn'),
                                onPressed: () => Navigator.of(ctx).push<void>(
                                  AppPageRoute<void>(
                                    builder: (_) => Scaffold(
                                      body: Padding(
                                        padding: const EdgeInsets.only(
                                          top: 120,
                                          left: 60,
                                        ),
                                        child: ElevatedButton(
                                          key: const ValueKey<String>(
                                            'detail-btn',
                                          ),
                                          autofocus: true,
                                          onPressed: () {},
                                          child: const Text('detail-btn'),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                child: const Text('left-scope-btn'),
                              ),
                            ),
                            const SizedBox(width: 40),
                            FocusScope(
                              child: ElevatedButton(
                                key: const ValueKey<String>('right-scope-btn'),
                                autofocus: true,
                                onPressed: () {},
                                child: const Text('right-scope-btn'),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  _dest('movies'),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Focus right-scope-btn; Left must cross to left-scope-btn first, NOT open menu!
        Focus.of(tester.element(find.text('right-scope-btn'))).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pumpAndSettle();
        expect(shellKey.currentState!.menuOpen, isFalse);
        expect(
          Focus.of(
            tester.element(find.text('left-scope-btn')),
          ).hasPrimaryFocus,
          isTrue,
        );

        // Push a detail page: Left on detail-btn must NOT open the shell menu,
        // and edge catcher must be excluded from focus.
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await tester.pumpAndSettle();
        expect(find.text('detail-btn'), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pumpAndSettle();
        expect(shellKey.currentState!.menuOpen, isFalse);
        final edgeCatcher = tester
            .widgetList<Focus>(find.byType(Focus))
            .firstWhere((f) => f.focusNode?.debugLabel == 'shell-edge-catcher');
        expect(edgeCatcher.focusNode!.canRequestFocus, isFalse);
      },
    );

    testWidgets(
      'TV vertical retrace returns to exact Hero Play after Down then Up',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 720));
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: const [AppStrings.delegate],
            theme: AppTheme.dark(tv: true),
            home: AdaptiveBehavior(
              capabilities: const PlatformCapabilities.directionalPad(),
              child: AppShell(
                activeId: 'home',
                destinations: [
                  AppDestination(
                    id: 'home',
                    label: 'Home',
                    icon: Icons.home_filled,
                    builder: (_) => Scaffold(
                      body: Padding(
                        padding: const EdgeInsets.only(top: 120, left: 60),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            FocusScope(
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  SizedBox(
                                    width: 100,
                                    child: ElevatedButton(
                                      key: const ValueKey<String>('hero-play'),
                                      autofocus: true,
                                      onPressed: () {},
                                      child: const Text('hero-play'),
                                    ),
                                  ),
                                  const SizedBox(width: 20),
                                  SizedBox(
                                    width: 180,
                                    child: ElevatedButton(
                                      key: const ValueKey<String>(
                                        'hero-details',
                                      ),
                                      onPressed: () {},
                                      child: const Text('hero-details'),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 40),
                            // Single button centred closer to hero-details than hero-play.
                            Padding(
                              padding: const EdgeInsets.only(left: 140),
                              child: FocusScope(
                                child: SizedBox(
                                  width: 160,
                                  child: ElevatedButton(
                                    key: const ValueKey<String>('shelf-card-0'),
                                    onPressed: () {},
                                    child: const Text('shelf-card-0'),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final playNode = Focus.of(tester.element(find.text('hero-play')));
        final cardNode = Focus.of(tester.element(find.text('shelf-card-0')));
        expect(playNode.hasPrimaryFocus, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        expect(cardNode.hasPrimaryFocus, isTrue);

        // Even though shelf-card-0 sits directly below hero-details,
        // Up must retrace back to exact hero-play!
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pump();
        expect(playNode.hasPrimaryFocus, isTrue);
      },
    );
  });
}
