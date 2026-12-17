import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

// Part 07 p10: persistent desktop sidebar on windows >= 1100 px.

const _ids = ['home', 'movies', 'shows', 'search', 'settings'];

AppDestination _dest(String id) => AppDestination(
  id: id,
  label: id,
  icon: Icons.home_filled,
  builder: (ctx) => Scaffold(
    body: Padding(
      padding: const EdgeInsets.only(top: 100, left: 40),
      child: Align(
        alignment: Alignment.topLeft,
        child: ElevatedButton(
          key: ValueKey<String>('page-$id'),
          onPressed: () {},
          child: Text('page-$id'),
        ),
      ),
    ),
  ),
);

Future<void> _pump(WidgetTester tester, Size size, {bool tv = false}) async {
  await setLogicalSize(tester, size);
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: const [AppStrings.delegate],
      theme: AppTheme.dark(tv: tv),
      home: AdaptiveBehavior(
        capabilities: tv
            ? const PlatformCapabilities.directionalPad()
            : const PlatformCapabilities(),
        child: RepaintBoundary(
          key: const ValueKey('shot'),
          child: AppShell(
            activeId: 'home',
            destinations: [for (final id in _ids) _dest(id)],
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

final _sidebar = find.byKey(const ValueKey<String>('desktop-sidebar'));
final _pill = find.byKey(const ValueKey<String>('menu-pill'));
final _page = find.byKey(const ValueKey<String>('page-home'));

void main() {
  testWidgets('1280: sidebar with every row in order, Settings last, no pill', (
    tester,
  ) async {
    await _pump(tester, const Size(1280, 800));
    expect(_sidebar, findsOneWidget);
    expect(_pill, findsNothing);
    expect(find.byKey(const ValueKey<String>('top-search')), findsNothing);
    final ys = [
      for (final id in _ids)
        tester.getTopLeft(find.byKey(ValueKey<String>('menu-item-$id'))).dy,
    ];
    expect(ys, orderedEquals([...ys]..sort()));
    expect(tester.getSize(_sidebar).width, RivuletSpacing.sidebarWidth);
    expect(tester.getTopLeft(_page).dx, greaterThan(220));
    await expectLater(
      find.byKey(const ValueKey('shot')),
      matchesGoldenFile('goldens/sidebar_desktop_1280.png'),
    );
  });

  testWidgets('1000: pill, no sidebar', (tester) async {
    await _pump(tester, const Size(1000, 800));
    expect(_sidebar, findsNothing);
    expect(_pill, findsOneWidget);
    await expectLater(
      find.byKey(const ValueKey('shot')),
      matchesGoldenFile('goldens/sidebar_desktop_1000.png'),
    );
  });

  testWidgets('phone and TV never show it', (tester) async {
    await _pump(tester, const Size(400, 800));
    expect(_sidebar, findsNothing);
    await _pump(tester, const Size(1920, 1080), tv: true);
    expect(_sidebar, findsNothing);
  });

  testWidgets('current row is highlighted', (tester) async {
    await _pump(tester, const Size(1280, 800));
    final selected = RivuletTokens.of(tester.element(_sidebar))
        .colors
        .tintFillSelected;
    bool fill(String id) => tester
        .widgetList<DecoratedBox>(
          find.descendant(
            of: find.byKey(ValueKey<String>('menu-item-$id')),
            matching: find.byType(DecoratedBox),
          ),
        )
        .any((d) => (d.decoration as BoxDecoration).color == selected);
    expect(fill('home'), isTrue);
    expect(fill('movies'), isFalse);
  });

  testWidgets('Left enters the sidebar, Right returns to the page focus', (
    tester,
  ) async {
    await _pump(tester, const Size(1280, 800));
    Focus.of(tester.element(find.text('page-home'))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    final focus = FocusManager.instance.primaryFocus!.context!;
    expect(focus.findAncestorStateOfType<DesktopSidebarState>(), isNotNull);
    expect(
      focus.findAncestorWidgetOfExactType<FocusableAction>()?.key,
      const ValueKey<String>('menu-item-home'),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(Focus.of(tester.element(find.text('page-home'))).hasFocus, isTrue);
  });

  testWidgets('resizing across 1100 keeps the section', (tester) async {
    await _pump(tester, const Size(1280, 800));
    await tester.tap(find.byKey(const ValueKey<String>('menu-item-movies')));
    await tester.pumpAndSettle();
    await setLogicalSize(tester, const Size(1000, 800));
    await tester.pumpAndSettle();
    expect(_sidebar, findsNothing);
    expect(
      tester.state<AppShellState>(find.byType(AppShell)).activeId,
      'movies',
    );
    await setLogicalSize(tester, const Size(1280, 800));
    await tester.pumpAndSettle();
    expect(_sidebar, findsOneWidget);
    expect(
      tester.state<AppShellState>(find.byType(AppShell)).activeId,
      'movies',
    );
  });

  testWidgets(
    'N13: wide sidebar Left/Right and tab switches restore exact nested leaf focus',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 800));
      Widget shelfPage(String id) => Scaffold(
        body: Padding(
          padding: const EdgeInsets.only(top: 60, left: 40),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var r = 0; r < 4; r++)
                FocusScope(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var c = 0; c < 3; c++)
                        Padding(
                          padding: const EdgeInsets.all(4),
                          child: ElevatedButton(
                            key: ValueKey<String>('$id-r$r-c$c'),
                            onPressed: () {},
                            child: Text('$id-r$r-c$c'),
                          ),
                        ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: AdaptiveBehavior(
            capabilities: const PlatformCapabilities(),
            child: AppShell(
              activeId: 'home',
              destinations: [
                for (final id in ['home', 'movies', 'settings'])
                  AppDestination(
                    id: id,
                    label: id,
                    icon: Icons.home_filled,
                    builder: (_) => shelfPage(id),
                  ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Focus shelf 3 item 2 on Home (inside nested FocusScope).
      final targetNode = Focus.of(
        tester.element(find.text('home-r3-c2')),
      );
      targetNode.requestFocus();
      await tester.pump();
      expect(targetNode.hasPrimaryFocus, isTrue);

      // Step left across columns to enter DesktopSidebar.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      // Now at home-r3-c0; let's re-focus home-r3-c2 and enter sidebar via M/focusActive,
      // and verify home-r3-c0 Left enters sidebar and Right restores home-r3-c0.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorStateOfType<DesktopSidebarState>(),
        isNotNull,
      );

      // Right restores exact leaf (home-r3-c0, NOT home-r0-c0).
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(
        Focus.of(tester.element(find.text('home-r3-c0'))).hasPrimaryFocus,
        isTrue,
      );

      // Focus home-r3-c2, open sidebar via M (focuses DesktopSidebar active row),
      // press Right -> restores exact home-r3-c2!
      targetNode.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorStateOfType<DesktopSidebarState>(),
        isNotNull,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(targetNode.hasPrimaryFocus, isTrue);

      // Switch to Movies via sidebar Enter, focus movies-r2-c1, switch back to Home ->
      // restores exact home-r3-c2!
      await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(
        tester.state<AppShellState>(find.byType(AppShell)).activeId,
        'movies',
      );
      final moviesLeaf = Focus.of(tester.element(find.text('movies-r2-c1')));
      moviesLeaf.requestFocus();
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(
        tester.state<AppShellState>(find.byType(AppShell)).activeId,
        'home',
      );
      expect(targetNode.hasPrimaryFocus, isTrue);
    },
  );

  testWidgets(
    'N14: DesktopSidebar Enter and Space move focus into destination content',
    (tester) async {
      await _pump(tester, const Size(1280, 800));
      Focus.of(tester.element(find.text('page-home'))).requestFocus();
      await tester.pump();

      // Enter sidebar via Left, move down to Movies, press Enter.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(
        tester.state<AppShellState>(find.byType(AppShell)).activeId,
        'movies',
      );
      expect(
        Focus.of(tester.element(find.text('page-movies'))).hasPrimaryFocus,
        isTrue,
      );

      // Return to sidebar, move down to Shows, press Space.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(
        tester.state<AppShellState>(find.byType(AppShell)).activeId,
        'shows',
      );
      expect(
        Focus.of(tester.element(find.text('page-shows'))).hasPrimaryFocus,
        isTrue,
      );
    },
  );

  testWidgets(
    'N14: narrow desktop column-0 Left opens menu on root tab only',
    (tester) async {
      await setLogicalSize(tester, const Size(1000, 800));
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: AdaptiveBehavior(
            capabilities: const PlatformCapabilities(),
            child: AppShell(
              activeId: 'home',
              destinations: [
                AppDestination(
                  id: 'home',
                  label: 'Home',
                  icon: Icons.home_filled,
                  builder: (ctx) => Scaffold(
                    body: Padding(
                      padding: const EdgeInsets.only(top: 100, left: 40),
                      child: ElevatedButton(
                        key: const ValueKey<String>('root-col0'),
                        onPressed: () => Navigator.of(ctx).push<void>(
                          AppPageRoute<void>(
                            builder: (_) => Scaffold(
                              body: Padding(
                                padding: const EdgeInsets.only(
                                  top: 100,
                                  left: 40,
                                ),
                                child: ElevatedButton(
                                  key: const ValueKey<String>('pushed-col0'),
                                  onPressed: () {},
                                  child: const Text('pushed-col0'),
                                ),
                              ),
                            ),
                          ),
                        ),
                        child: const Text('root-col0'),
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
      final shell = tester.state<AppShellState>(find.byType(AppShell));

      // Root tab: Left at col 0 opens the narrow menu drawer.
      Focus.of(tester.element(find.text('root-col0'))).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(shell.menuOpen, isTrue);

      // Close menu and push a child route.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(shell.menuOpen, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('pushed-col0'), findsOneWidget);
      Focus.of(tester.element(find.text('pushed-col0'))).requestFocus();
      await tester.pump();

      // Pushed page: Left at col 0 must NOT open the narrow menu drawer.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(shell.menuOpen, isFalse);
    },
  );
}
