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
}
