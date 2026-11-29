import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:ui/src/components/pull_refresh.dart';

import 'support/surface_size.dart';

List<AppDestination> _destinations() => <AppDestination>[
  for (final id in ['home', 'search', 'settings'])
    AppDestination(
      id: id,
      label: id,
      icon: Icons.circle,
      builder: (_) => Scaffold(key: ValueKey<String>('page-$id')),
    ),
];

Widget _app() => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  theme: AppTheme.dark(tv: false),
  home: AppShell(
    sidebarMinWindow: double.infinity,
    destinations: _destinations(),
    activeId: 'home',
  ),
);

void main() {
  const panel = ValueKey<String>('menu-panel');

  testWidgets('a left-edge swipe to the right opens the menu', (tester) async {
    await setLogicalSize(tester, const Size(400, 800));
    await tester.pumpWidget(_app());
    await tester.pump();
    expect(find.byKey(panel), findsNothing);
    await tester.dragFrom(const Offset(4, 400), const Offset(120, 0));
    await tester.pumpAndSettle();
    expect(find.byKey(panel), findsOneWidget);
  });

  testWidgets('a swipe that starts away from the edge does not open it', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(400, 800));
    await tester.pumpWidget(_app());
    await tester.pump();
    await tester.dragFrom(const Offset(150, 400), const Offset(120, 0));
    await tester.pumpAndSettle();
    expect(find.byKey(panel), findsNothing);
  });

  testWidgets('Back from a page opened in the menu returns to the menu', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(400, 800));
    await tester.pumpWidget(_app());
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey<String>('menu-pill')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('menu-item-search')));
    await tester.pumpAndSettle();
    expect(find.byKey(panel), findsNothing);
    expect(find.byKey(const ValueKey<String>('page-search')), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byKey(panel), findsOneWidget);
  });

  testWidgets(
    'Android rows under pull-to-refresh stop at their ends and keep fling momentum',
    (tester) async {
      await setLogicalSize(tester, const Size(400, 800));
      final row = ScrollController();
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(
            tv: false,
          ).copyWith(platform: TargetPlatform.android),
          home: AppShell(
            sidebarMinWindow: double.infinity,
            activeId: 'home',
            destinations: [
              AppDestination(
                id: 'home',
                label: 'home',
                icon: Icons.circle,
                builder: (context) => Scaffold(
                  body: PullRefresh(
                    onRefresh: () async {},
                    child: ListView(
                      children: [
                        SizedBox(
                          height: 200,
                          child: ListView.builder(
                            key: const ValueKey<String>('row'),
                            controller: row,
                            scrollDirection: Axis.horizontal,
                            itemCount: 30,
                            itemExtent: 100,
                            itemBuilder: (_, i) => Text('$i'),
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
      );
      await tester.pump();
      final rowFinder = find.byKey(const ValueKey<String>('row'));

      // Dragging toward the start never opens empty space before the first card.
      await tester.drag(rowFinder, const Offset(150, 0));
      await tester.pump();
      expect(row.offset, 0);
      await tester.pumpAndSettle();

      // A fling keeps moving after the finger lifts.
      await tester.fling(rowFinder, const Offset(-100, 0), 2000);
      final atRelease = row.offset;
      await tester.pumpAndSettle();
      expect(row.offset, greaterThan(atRelease));

      // Past the last card it stops hard: no empty space, no overshoot.
      await tester.fling(rowFinder, const Offset(-3000, 0), 8000);
      await tester.pumpAndSettle();
      expect(row.offset, row.position.maxScrollExtent);
      await tester.drag(rowFinder, const Offset(-150, 0));
      await tester.pump();
      expect(row.offset, row.position.maxScrollExtent);
    },
  );
}
