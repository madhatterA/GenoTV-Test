import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

Widget _app(Widget home, {Locale? locale}) => MaterialApp(
  locale: locale,
  supportedLocales: const [Locale('en'), Locale('fa')],
  localizationsDelegates: AppStrings.localizationsDelegates,
  theme: AppTheme.dark(tv: false),
  home: home,
);

void main() {
  final moves = <(int, int)>[];
  Widget screen() => TitleApiScreen(
    load: () => const [
      UiTitleApiEntry(id: 'tmdb', name: 'TMDB', domain: 'https://a.example'),
      UiTitleApiEntry(id: 'proxy', name: 'Proxy', domain: 'https://b.example'),
    ],
    onReorder: (from, to) async => moves.add((from, to)),
    onReset: () async {},
    onDomain: (_, _) async => null,
  );

  setUp(moves.clear);

  testWidgets('every row has a drag handle that starts the drag at once', (tester) async {
    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app(screen()));
    await tester.pumpAndSettle();
    final first = find.byKey(const ValueKey('title-api-handle-tmdb'));
    expect(first, findsOneWidget);
    expect(find.byKey(const ValueKey('title-api-handle-proxy')), findsOneWidget);
    // No long-press wait: dragging the handle straight down past the second row reorders.
    final gesture = await tester.startGesture(tester.getCenter(first));
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.moveBy(const Offset(0, 40));
    await tester.pump();
    await gesture.moveBy(const Offset(0, 200));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(moves, [(0, 1)]);
  });

  testWidgets('long-press on the row still drags', (tester) async {
    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app(screen()));
    await tester.pumpAndSettle();
    final name = find.text('TMDB');
    final gesture = await tester.startGesture(tester.getCenter(name));
    await tester.pump(const Duration(milliseconds: 700));
    await gesture.moveBy(const Offset(0, 40));
    await tester.pump();
    await gesture.moveBy(const Offset(0, 200));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(moves, [(0, 1)]);
  });

  testWidgets('the handle is at the trailing edge: right in English, left in Persian', (tester) async {
    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final fa in [false, true]) {
      await tester.pumpWidget(_app(screen(), locale: fa ? const Locale('fa') : null));
      await tester.pumpAndSettle();
      final handle = tester.getCenter(find.byKey(const ValueKey('title-api-handle-tmdb')));
      final name = tester.getCenter(find.text('TMDB'));
      if (fa) {
        expect(handle.dx, lessThan(name.dx), reason: 'Persian: trailing is the left');
      } else {
        expect(handle.dx, greaterThan(name.dx));
      }
    }
  });
}
