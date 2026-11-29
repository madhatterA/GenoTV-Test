import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

const _hit = MediaItem(id: 'm1', title: 'Alpha', kind: MediaKind.movie);

Widget _app(Widget child, {bool visible = true}) => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  theme: AppTheme.dark(tv: false),
  home: Scaffold(
    body: TickerMode(enabled: visible, child: child),
  ),
);

void main() {
  late int calls;
  late SearchScreen screen;

  setUp(() {
    calls = 0;
    screen = SearchScreen(
      search: (_) async {
        calls++;
        if (calls == 1) throw StateError('timeout');
        return [_hit];
      },
    );
  });

  Future<void> failFirstSearch(WidgetTester tester) async {
    await tester.pumpWidget(_app(screen));
    await tester.enterText(find.byKey(const ValueKey('search-field')), 'alpha');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(calls, 1);
    expect(find.byKey(const ValueKey('search-error')), findsOneWidget);
  }

  testWidgets('hide then show after an error re-runs the search', (
    tester,
  ) async {
    await failFirstSearch(tester);
    await tester.pumpWidget(_app(screen, visible: false));
    await tester.pumpWidget(_app(screen));
    await tester.pump();
    expect(calls, 2);
    await tester.pump(const Duration(seconds: 2));
    expect(find.byKey(const ValueKey('search-error')), findsNothing);
  });

  testWidgets('staying visible does not re-call by itself', (tester) async {
    await failFirstSearch(tester);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(_app(screen));
    await tester.pump();
    expect(calls, 1);
    expect(find.byKey(const ValueKey('search-error')), findsOneWidget);
  });

  testWidgets('submit with the same text after an error re-runs', (
    tester,
  ) async {
    await failFirstSearch(tester);
    await tester.showKeyboard(find.byKey(const ValueKey('search-field')));
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(calls, 2);
    await tester.pump(const Duration(seconds: 2));
  });
}
