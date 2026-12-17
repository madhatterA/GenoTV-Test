import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:genotv_test/journey/element_driver.dart';
import 'package:genotv_test/journey/journey_core.dart';

void main() {
  testWidgets('a phone reveals an offscreen target before double tapping',
      (tester) async {
    final events = <PointerEvent>[];
    const target = Target.key('poster');
    await tester.pumpWidget(MaterialApp(
      home: SingleChildScrollView(
        child: Column(children: const [
          SizedBox(height: 900),
          SizedBox(key: ValueKey('poster'), height: 80, width: 100),
        ]),
      ),
    ));
    final driver = TouchDriver(
      pointerSink: events.add,
      tick: () => tester.pump(),
    );
    expect(driver.rectOf(target)!.center.dy, greaterThan(driver.viewport.height));

    await tester.runAsync(() => driver.activateTwice(target));

    final taps = events.whereType<PointerDownEvent>().toList();
    expect(taps, hasLength(2));
    expect(taps.first.position, taps.last.position);
    expect((Offset.zero & driver.viewport).contains(taps.first.position), isTrue);
  });

  testWidgets(
    'phone Home recovery resets only the vertical list without swiping',
    (tester) async {
      final vertical = ScrollController();
      final horizontal = ScrollController();
      final events = <PointerEvent>[];
      await tester.pumpWidget(
        MaterialApp(
          home: ListView(
            key: const ValueKey('home-scroll'),
            controller: vertical,
            children: [
              SizedBox(
                height: 80,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  controller: horizontal,
                  children: const [SizedBox(width: 1800)],
                ),
              ),
              const SizedBox(height: 1800),
            ],
          ),
        ),
      );
      horizontal.jumpTo(100);
      vertical.jumpTo(150);
      await tester.pump();
      final driver = TouchDriver(pointerSink: events.add);
      expect(driver.homeAtEdge(Dir.up), isFalse);

      driver.resetHomeScroll();
      await tester.pump();

      expect(driver.homeAtEdge(Dir.up), isTrue);
      expect(horizontal.offset, 100);
      expect(events, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      vertical.dispose();
      horizontal.dispose();
    },
  );

  // Phone run 2026-11-09: tapping Home while the menu was still opening failed
  // with "Looking up a deactivated widget's ancestor is unsafe".
  testWidgets('activate taps a target that was rebuilt while scrolling into view', (tester) async {
    var rebuilt = false;
    late StateSetter setState;
    await tester.pumpWidget(MaterialApp(
      home: StatefulBuilder(builder: (context, set) {
        setState = set;
        const button = SizedBox(key: ValueKey('menu-item-home'), width: 80, height: 40);
        // A different parent widget type replaces the target's element.
        return rebuilt ? const Center(child: button) : const Align(child: button);
      }),
    ));

    final events = <PointerEvent>[];
    final driver = TouchDriver(
      pointerSink: events.add,
      tick: () async {
        if (!rebuilt) setState(() => rebuilt = true);
        await tester.pump();
      },
    );

    await tester.runAsync(() => driver.activate(const Target.key('menu-item-home')));

    expect(rebuilt, isTrue);
    expect(events.whereType<PointerDownEvent>(), hasLength(1));
  });

  // tvOS r02 F2: Left from the stream pane landed on a provider row's "Log in" button; the driver counted that as
  // being on the row and Enter opened Settings > Providers instead of selecting the row.
  testWidgets('TvDriver activates the row, not the control nested in it', (tester) async {
    final activated = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: Column(children: [
        for (final id in ['a', 'b']) AppRow(key: ValueKey('row-$id'), id: id, log: activated.add),
      ]),
    ));
    tester.state<_RowState>(find.byType(AppRow).first).login.requestFocus();
    await tester.pump();
    final driver = TvDriver(tick: () => tester.pump());
    await tester.runAsync(() => driver.activate(const Target.key('row-b')));
    expect(activated, ['row-b']);
  });

  testWidgets('P20: pickMenuItem scrolls clipped sidebar ListView item into view before activating', (tester) async {
    for (final mode in ['touch', 'desktop']) {
      String? selected;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              if (selected == 'selftest') {
                return const SizedBox(
                  key: ValueKey<String>('selftest-page'),
                  child: Text('Test'),
                );
              }
              return Align(
                alignment: Alignment.centerLeft,
                child: SizedBox(
                  key: ValueKey<String>(
                    mode == 'touch' ? 'menu-panel' : 'desktop-sidebar',
                  ),
                  width: 280,
                  height: 360,
                  child: Column(
                    children: [
                      const SizedBox(
                        height: 80,
                        child: Center(child: Text('GenoTV')),
                      ),
                      Expanded(
                        child: ListView(
                          children: [
                            for (final id in [
                              'home',
                              'movies',
                              'tv',
                              'genres',
                              'liked',
                              'search',
                              'play-link',
                              'downloads',
                              'collections',
                              'watchlist',
                              'history',
                              'selftest',
                            ])
                              GestureDetector(
                                key: ValueKey<String>('menu-item-$id'),
                                onTap: () => setState(() => selected = id),
                                child: SizedBox(height: 56, child: Text(id)),
                              ),
                          ],
                        ),
                      ),
                      GestureDetector(
                        key: const ValueKey<String>('menu-item-settings'),
                        onTap: () => setState(() => selected = 'settings'),
                        child: const SizedBox(height: 80, child: Text('Settings')),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      );

      final driver = mode == 'touch'
          ? TouchDriver(tick: () => tester.pump())
          : ElementDriver(tick: () => tester.pump());
      final ctx = JourneyContext(driver: driver, frames: FrameRecorder());

      // selftest starts clipped below the ListView fold (not yet built).
      expect(driver.exists(const Target.key('menu-item-selftest')), isFalse);

      await tester.runAsync(() => ctx.pickMenuItem('selftest'));
      expect(selected, 'selftest', reason: 'mode=$mode should activate selftest, not footer');
    }
  });
}

class AppRow extends StatefulWidget {
  const AppRow({super.key, required this.id, required this.log});
  final String id;
  final void Function(String) log;
  @override
  State<AppRow> createState() => _RowState();
}

class _RowState extends State<AppRow> {
  final login = FocusNode();
  @override
  void dispose() {
    login.dispose();
    super.dispose();
  }

  KeyEventResult _enter(KeyEvent e, String what) {
    if (e is! KeyDownEvent || e.logicalKey != LogicalKeyboardKey.enter) return KeyEventResult.ignored;
    widget.log('$what-${widget.id}');
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => Focus(
        onKeyEvent: (_, e) => _enter(e, 'row'),
        child: Row(children: [
          const SizedBox(width: 300, height: 60),
          Focus(focusNode: login, onKeyEvent: (_, e) => _enter(e, 'login'), child: const SizedBox(width: 80, height: 60)),
        ]),
      );
}
