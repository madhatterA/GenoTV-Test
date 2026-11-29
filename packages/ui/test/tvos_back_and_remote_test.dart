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
}
