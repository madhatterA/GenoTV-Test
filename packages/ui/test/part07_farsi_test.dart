import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:ui/src/components/app_row.dart';
import 'package:ui/src/components/directional_icon.dart';
import 'package:ui/src/l10n/app_text.dart';
import 'package:ui/ui.dart';

Future<void> _pump(WidgetTester tester, String lang, Widget child) async {
  tester.view.physicalSize = const Size(800, 600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      locale: Locale(lang),
      localizationsDelegates: AppStrings.localizationsDelegates,
      supportedLocales: AppStrings.supportedLocales,
      builder: (_, c) =>
          Directionality(textDirection: TextDirection.ltr, child: c!),
      theme: AppTheme.dark(tv: false),
      home: AdaptiveBehavior(child: Scaffold(body: child)),
    ),
  );
  await tester.pump();
}

Widget _row() => AppRowGroup(
  children: [
    AppRow(label: 'برچسب', value: 'مقدار', onActivate: () {}),
  ],
);

void main() {
  testWidgets('fa: label text is right-aligned, paragraph unchanged', (
    tester,
  ) async {
    await _pump(tester, 'fa', _row());
    final label = tester.widget<Text>(find.text('برچسب'));
    expect(label.textAlign, TextAlign.right);
    // The label fills its column so right-aligned means the box's right edge.
    final box = tester.getRect(find.text('برچسب'));
    final row = tester.getRect(find.byType(AppRow));
    expect(box.width, greaterThan(row.width / 4));
  });

  testWidgets('en: label alignment unchanged', (tester) async {
    await _pump(tester, 'en', _row());
    expect(tester.widget<Text>(find.text('برچسب')).textAlign, isNull);
  });

  testWidgets('fa mirrors direction icons, en does not', (tester) async {
    await _pump(
      tester,
      'fa',
      const DirectionalIcon(PhosphorIconsRegular.caretRight),
    );
    expect(find.byType(Transform), findsWidgets);
    expect(
      tester
          .widgetList<Transform>(find.byType(Transform))
          .any((t) => t.transform.storage[0] == -1),
      isTrue,
    );
    await _pump(
      tester,
      'en',
      const DirectionalIcon(PhosphorIconsRegular.caretRight),
    );
    expect(
      tester
          .widgetList<Transform>(find.descendant(
            of: find.byType(DirectionalIcon),
            matching: find.byType(Transform),
          ))
          .isEmpty,
      isTrue,
    );
  });

  testWidgets('fa shell layout stays left-to-right', (tester) async {
    await _pump(tester, 'fa', _row());
    expect(
      Directionality.of(tester.element(find.byType(AppRow))),
      TextDirection.ltr,
    );
  });
}
