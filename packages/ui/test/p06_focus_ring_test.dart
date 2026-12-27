import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/src/browse/choice_dialog.dart';
import 'package:ui/ui.dart';

const _cardKey = ValueKey<String>('ring-card');

Widget _host({
  required FocusNode button,
  required FocusNode card,
  bool tv = false,
}) => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  theme: AppTheme.dark(tv: tv),
  home: MediaQuery(
    data: MediaQueryData(
      size: tv ? const Size(960, 540) : const Size(1280, 800),
    ),
    child: AdaptiveBehavior(
      capabilities: tv
          ? const PlatformCapabilities.directionalPad()
          : const PlatformCapabilities(),
      child: Scaffold(
        body: Column(
          children: <Widget>[
            AppButton.primary(
              label: 'Play',
              focusNode: button,
              onActivate: () {},
            ),
            FocusableCard(
              surfaceId: 'ring',
              itemId: 'ring-card',
              memory: FocusMemory(),
              focusNode: card,
              width: 100,
              height: 150,
              child: const SizedBox.expand(),
            ),
          ],
        ),
      ),
    ),
  ),
);

Finder get _ring => find.byWidgetPredicate(
  (w) => w is CustomPaint && w.foregroundPainter is FocusRingPainter,
);

double _scaleOf(WidgetTester tester, Finder inside) => tester
    .widget<ScaleTransition>(
      find.descendant(of: inside, matching: find.byType(ScaleTransition)).first,
    )
    .scale
    .value;

void main() {
  late FocusNode button;
  late FocusNode card;

  setUp(() {
    button = FocusNode();
    card = FocusNode();
  });
  tearDown(() {
    button.dispose();
    card.dispose();
  });

  testWidgets('desktop + pointer: focused button paints no ring', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    await tester.pumpWidget(_host(button: button, card: card));
    button.requestFocus();
    await tester.pumpAndSettle();
    expect(button.hasFocus, isTrue);
    expect(_ring, findsNothing);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('desktop + keyboard: ring 2 px accent 3 px out, card 1.04', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    await tester.pumpWidget(_host(button: button, card: card));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    button.requestFocus();
    await tester.pumpAndSettle();
    expect(_ring, findsOneWidget);
    final painter =
        tester.widget<CustomPaint>(_ring).foregroundPainter!
            as FocusRingPainter;
    expect(painter.color, RivuletColors.dark().focusRing);
    expect(FocusRingPainter.thickness, 2);
    expect(FocusRingPainter.offset, 3);
    expect(_scaleOf(tester, find.byType(AppButton)), 1.0);

    card.requestFocus();
    await tester.pumpAndSettle();
    expect(_scaleOf(tester, find.byKey(_cardKey)), closeTo(1.04, 0.0001));
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('tv: ring, card 1.06, button 1.0, no shadow on the card', (
    tester,
  ) async {
    await tester.pumpWidget(_host(button: button, card: card, tv: true));
    button.requestFocus();
    await tester.pumpAndSettle();
    expect(_ring, findsOneWidget);
    expect(_scaleOf(tester, find.byType(AppButton)), 1.0);

    card.requestFocus();
    await tester.pumpAndSettle();
    expect(_ring, findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('focus-ring-boundary-ring-card')),
      findsOneWidget,
    );
    expect(
      find.ancestor(
        of: _ring,
        matching: find.byKey(
          const ValueKey<String>('focus-ring-boundary-ring-card'),
        ),
      ),
      findsOneWidget,
    );
    expect(_scaleOf(tester, find.byKey(_cardKey)), closeTo(1.06, 0.0001));
    final shadows = tester
        .widgetList<DecoratedBox>(
          find.descendant(
            of: find.byKey(_cardKey),
            matching: find.byType(DecoratedBox),
          ),
        )
        .map((d) => d.decoration)
        .whereType<BoxDecoration>()
        .expand((d) => d.boxShadow ?? const <BoxShadow>[]);
    expect(shadows, isEmpty);
  });

  testWidgets('no frame callback stays registered while idle', (tester) async {
    await tester.pumpWidget(_host(button: button, card: card, tv: true));
    card.requestFocus();
    await tester.pumpAndSettle();
    expect(SchedulerBinding.instance.transientCallbackCount, 0);
  });

  testWidgets(
    'N09: desktop showAppDialog preserves InputMode.keyboard ring, traps all 4 arrows, autofocuses row 0 on unmatched current, supports Backspace, and restores opener focus',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        final openerNode = FocusNode(debugLabel: 'opener');
        final sidebarNode = FocusNode(debugLabel: 'sidebar');
        addTearDown(() {
          openerNode.dispose();
          sidebarNode.dispose();
        });

        int? picked;
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: const [AppStrings.delegate],
            theme: AppTheme.dark(tv: false),
            home: MediaQuery(
              data: const MediaQueryData(size: Size(1280, 800)),
              child: AdaptiveBehavior(
                capabilities: const PlatformCapabilities(),
                child: Scaffold(
                  body: Row(
                    children: [
                      AppButton.secondary(
                        label: 'Sidebar',
                        focusNode: sidebarNode,
                        onActivate: () {},
                      ),
                      Builder(
                        builder: (ctx) => AppButton.primary(
                          label: 'Open Dialog',
                          focusNode: openerNode,
                          onActivate: () async {
                            picked = await showChoiceDialog<int>(
                              ctx,
                              title: 'Pick one',
                              options: const [
                                (value: 1, label: 'Alpha'),
                                (value: 2, label: 'Beta'),
                              ],
                              current: 99, // unmatched -> fallback to row 0
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );

        // Enter Desktop keyboard mode and open dialog via keyboard.
        openerNode.requestFocus();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        expect(_ring, findsOneWidget);

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();

        // Dialog opens with InputMode.keyboard preserved -> focus ring stays visible!
        expect(find.text('Alpha'), findsOneWidget);
        expect(_ring, findsOneWidget);
        // Unmatched current autofocused row 0 (Alpha).
        expect(
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorWidgetOfExactType<AppRow>()
              ?.label,
          'Alpha',
        );

        // All 4 directional arrows stay trapped inside the dialog (never jump to sidebarNode).
        for (final key in const [
          LogicalKeyboardKey.arrowLeft,
          LogicalKeyboardKey.arrowRight,
          LogicalKeyboardKey.arrowUp,
          LogicalKeyboardKey.arrowDown,
          LogicalKeyboardKey.arrowLeft,
        ]) {
          await tester.sendKeyEvent(key);
          await tester.pump();
          expect(sidebarNode.hasFocus, isFalse);
          expect(openerNode.hasFocus, isFalse);
        }

        // Backspace dismisses dialog when not editing text and restores opener focus.
        await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
        await tester.pumpAndSettle();
        expect(find.text('Alpha'), findsNothing);
        expect(picked, isNull);
        expect(openerNode.hasFocus, isTrue);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets('N09: Backspace inside dialog EditableText does not dismiss', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      final controller = TextEditingController(text: 'abc');
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: AdaptiveBehavior(
            capabilities: const PlatformCapabilities(),
            child: Scaffold(
              body: Builder(
                builder: (ctx) => AppButton.primary(
                  label: 'Open',
                  onActivate: () => showAppDialog<void>(
                    context: ctx,
                    builder: (_) => TextField(
                      autofocus: true,
                      controller: controller,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pumpAndSettle();
      // Dialog remains open while typing in EditableText.
      expect(find.byType(TextField), findsOneWidget);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets(
    'N12: numpadEnter/select enter keyboard mode, activate FocusableAction/activateOnSelect, sync focusNode, and clear _pressed on blur',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        final nodeA = FocusNode(debugLabel: 'nodeA');
        final nodeB = FocusNode(debugLabel: 'nodeB');
        final other = FocusNode(debugLabel: 'other');
        addTearDown(() {
          nodeA.dispose();
          nodeB.dispose();
          other.dispose();
        });

        var count = 0;
        var activeNode = nodeA;
        late StateSetter rebuild;
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: const [AppStrings.delegate],
            theme: AppTheme.dark(tv: false),
            home: AdaptiveBehavior(
              capabilities: const PlatformCapabilities(),
              child: StatefulBuilder(
                builder: (ctx, setState) {
                  rebuild = setState;
                  return Scaffold(
                    body: Column(
                      children: [
                        FocusableAction(
                          focusNode: activeNode,
                          onActivate: () => count++,
                          child: const Text('Act'),
                        ),
                        FocusableAction(
                          focusNode: other,
                          onActivate: () {},
                          child: const Text('Other'),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
        );

        nodeA.requestFocus();
        await tester.pump();
        // numpadEnter switches to InputMode.keyboard and activates on key up.
        await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
        await tester.pumpAndSettle();
        expect(count, 1);
        expect(_ring, findsOneWidget);

        // Hold Enter down, blur to other node before key up -> _pressed clears,
        // and later key up does not spuriously activate.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        other.requestFocus();
        await tester.pumpAndSettle();
        await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(count, 1);

        // Swapping widget.focusNode in didUpdateWidget attaches the new node.
        rebuild(() => activeNode = nodeB);
        await tester.pump();
        nodeB.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(
          LogicalKeyboardKey.select,
          platform: 'android',
        );
        await tester.pumpAndSettle();
        expect(count, 2);

        // activateOnSelect helper accepts numpadEnter and select.
        var helperCalls = 0;
        final handler = activateOnSelect(() => helperCalls++);
        final dummyNode = FocusNode();
        addTearDown(dummyNode.dispose);
        expect(
          handler(
            dummyNode,
            const KeyUpEvent(
              physicalKey: PhysicalKeyboardKey.numpadEnter,
              logicalKey: LogicalKeyboardKey.numpadEnter,
              timeStamp: Duration.zero,
            ),
          ),
          KeyEventResult.handled,
        );
        expect(helperCalls, 1);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
}
