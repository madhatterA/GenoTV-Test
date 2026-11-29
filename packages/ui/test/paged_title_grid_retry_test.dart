import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

void main() {
  final enabled = ValueNotifier(true);
  var calls = 0;
  Future<TitlePage> source(TitleQuery q, int p) async {
    if (++calls == 1) throw StateError('timeout');
    return TitlePage(
      items: [MediaItem(id: '1', title: 'Title 1', kind: MediaKind.movie)],
    );
  }

  setUp(() {
    calls = 0;
    enabled.value = true;
  });

  Future<void> pump(WidgetTester tester) => tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: const [AppStrings.delegate],
      theme: AppTheme.dark(tv: false),
      home: ValueListenableBuilder<bool>(
        valueListenable: enabled,
        builder: (_, on, _) => TickerMode(
          enabled: on,
          child: PagedTitleGrid(
            title: 'Movies',
            source: source,
            initialQuery: TitleQuery(kind: TitleKind.movie),
          ),
        ),
      ),
    ),
  );

  testWidgets('a failed first page reloads when the page comes back', (
    tester,
  ) async {
    await pump(tester);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('media-grid')), findsNothing);
    expect(calls, 1);
    enabled.value = false;
    await tester.pump();
    enabled.value = true;
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('media-grid')), findsOneWidget);
    expect(calls, 2);
  });

  testWidgets('a failed page does not retry by itself while shown', (
    tester,
  ) async {
    await pump(tester);
    await tester.pumpAndSettle(const Duration(seconds: 5));
    expect(calls, 1);
    expect(find.byKey(const ValueKey('title-page-retry')), findsOneWidget);
  });
}
