import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

// Part 07 phase 02 proof: one size/shape system for every control.

const _factors = <String, ({Size size, bool tv, FormFactor ff})>{
  'phone': (size: Size(390, 844), tv: false, ff: FormFactor.phone),
  'desktop': (size: Size(1280, 800), tv: false, ff: FormFactor.desktop),
  'tv': (size: Size(960, 540), tv: true, ff: FormFactor.tv),
};

const _before = <String, Map<String, String>>{
  'phone': {
    'AppButton': '48 tall, glyph 20, pad 20',
    'AppIconButton / back / search': '44 tall, glyph 22',
    'Menu pill': '44 tall',
    'AppChip': '36 tall, radius 10, glyph 18',
    'AppTextField': '52 tall, glyph 20',
    'Hero Play pill': '250 x 66 (scaled by width/1280 up to 1.08)',
    'Hero Like circle': '44',
    'Phone player play/pause + skips': '58 each',
  },
  'desktop': {
    'AppButton': '44 tall, glyph 20, pad 20',
    'AppIconButton / back / search': '40 tall, glyph 20',
    'Menu pill': '44 tall',
    'AppChip': '36 tall, radius 10, glyph 18',
    'AppTextField': '52 tall, glyph 20',
    'Hero Play pill': '250 x 66 (scaled by width/1280 up to 1.08)',
    'Hero Like circle': '40',
    'Desktop player pill': 'play 56, others 40',
  },
  'tv': {
    'AppButton': '52 tall, glyph 20, pad 20',
    'AppIconButton / back / search': '48 tall, glyph 26',
    'Menu pill': '52 tall',
    'AppChip': '44 tall, radius 10, glyph 18',
    'AppTextField': '60 tall, glyph 20',
    'Hero Play pill': '250 x 66',
    'Hero Like circle': '48',
    'TV rail buttons': '74, glyph 25',
  },
};

Future<void> _pump(
  WidgetTester tester,
  String name,
  Widget child, {
  double textScale = 1,
}) async {
  final f = _factors[name]!;
  debugDefaultTargetPlatformOverride = name == 'desktop'
      ? TargetPlatform.macOS
      : TargetPlatform.android;
  tester.view.physicalSize = f.size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: const [AppStrings.delegate],
      theme: AppTheme.dark(tv: f.tv),
      home: MediaQuery(
        data: MediaQueryData(
          size: f.size,
          textScaler: TextScaler.linear(textScale),
        ),
        child: AdaptiveBehavior(
          capabilities: f.tv
              ? const PlatformCapabilities.directionalPad()
              : name == 'phone'
              ? const PlatformCapabilities.touch()
              : const PlatformCapabilities(),
          child: Scaffold(
            body: Align(alignment: Alignment.topLeft, child: child),
          ),
        ),
      ),
    ),
  );
}

double _radiusOf(WidgetTester tester, Finder within) {
  final deco = tester
      .widgetList<DecoratedBox>(
        find.descendant(of: within, matching: find.byType(DecoratedBox)),
      )
      .map((d) => d.decoration)
      .whereType<BoxDecoration>()
      .firstWhere((d) => d.borderRadius != null);
  return (deco.borderRadius! as BorderRadius).topLeft.x;
}

/// testWidgets that always restores the platform override before the
/// binding's invariant check.
void _test(String name, Future<void> Function(WidgetTester) body) =>
    testWidgets(name, (tester) async {
      try {
        await body(tester);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

void main() {
  final sheet = StringBuffer('# Part 07 p02 size sheet\n');
  tearDownAll(() {
    final f = File('../../evidence/new/part07-p02/size_sheet.md');
    f.createSync(recursive: true);
    f.writeAsStringSync(sheet.toString());
  });

  for (final name in _factors.keys) {
    final ff = _factors[name]!.ff;
    _test('tiers, rows and shapes on $name', (tester) async {
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      await _pump(
        tester,
        name,
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            AppButton.primary(
              key: const ValueKey('m'),
              label: 'Play',
              icon: Icons.play_arrow,
              onActivate: () {},
            ),
            AppButton.primary(
              key: const ValueKey('l'),
              label: 'Play',
              icon: Icons.play_arrow,
              size: RivuletControlSize.l,
              onActivate: () {},
            ),
            AppChip(key: const ValueKey('s'), label: 'Chip', onActivate: () {}),
            Row(
              children: <Widget>[
                AppButton.secondary(
                  key: const ValueKey('rowPlay'),
                  label: 'Trailer',
                  size: RivuletControlSize.l,
                  onActivate: () {},
                ),
                AppIconButton(
                  key: const ValueKey('rowLike'),
                  icon: Icons.favorite,
                  semanticLabel: 'Like',
                  size: RivuletControlSize.l,
                  onActivate: () {},
                ),
              ],
            ),
            Row(
              children: <Widget>[
                AppIconButton(
                  key: const ValueKey('im'),
                  icon: Icons.search,
                  semanticLabel: 'Search',
                  onActivate: () {},
                ),
                AppButton.secondary(
                  key: const ValueKey('bm'),
                  label: 'Back',
                  onActivate: () {},
                ),
              ],
            ),
            SizedBox(
              width: 300,
              child: AppTextField(
                key: const ValueKey('field'),
                controller: controller,
                icon: Icons.search,
              ),
            ),
          ],
        ),
      );
      // The drawn shape (touch input may enlarge the hit area, not the drawing).
      Size sz(String k) => tester.getSize(
        find
            .descendant(
              of: find.byKey(ValueKey(k)),
              matching: find.byType(DecoratedBox),
            )
            .first,
      );
      double h(String k) => sz(k).height;
      // 1. tiers
      expect(h('m'), RivuletControlSize.m.height(ff));
      expect(h('l'), RivuletControlSize.l.height(ff));
      expect(h('s'), RivuletControlSize.s.height(ff));
      expect(h('field'), RivuletControlSize.m.height(ff));
      expect(h('im'), RivuletControlSize.m.height(ff));
      expect(sz('rowLike').width, RivuletControlSize.l.height(ff));
      // 2. shared rows
      expect(h('rowPlay'), h('rowLike'));
      expect(h('im'), h('bm'));
      expect(sz('rowPlay').width, greaterThanOrEqualTo(2 * h('rowPlay')));
      // 3. shapes: Option 1 squircle controls, focus ring follows the radius
      for (final k in <String>['m', 'l', 's', 'rowPlay', 'bm']) {
        expect(
          _radiusOf(tester, find.byKey(ValueKey(k))),
          RivuletRadius.control,
        );
      }
      for (final k in <String>['m', 'l', 's', 'im', 'rowLike']) {
        final fa = tester.widget<FocusableAction>(
          find.descendant(
            of: find.byKey(ValueKey(k)),
            matching: find.byType(FocusableAction),
          ),
        );
        expect(
          fa.focusRadius,
          BorderRadius.circular(
            k == 'im' || k == 'rowLike'
                ? RivuletRadius.full
                : RivuletRadius.control,
          ),
        );
      }
      expect(FocusRingPainter.offset, 3);
      // 5. glyphs per tier
      expect(RivuletControlSize.m.glyph(ff), 20);
      final icons = tester.widgetList<Icon>(
        find.descendant(
          of: find.byKey(const ValueKey('l')),
          matching: find.byType(Icon),
        ),
      );
      expect(icons.single.size, RivuletControlSize.l.glyph(ff));

      sheet
        ..writeln('\n## $name\n')
        ..writeln('| Component | Before | After (h x w, glyph, radius) |')
        ..writeln('| --- | --- | --- |');
      String after(String k, RivuletControlSize t, double r) =>
          '${sz(k).height.toInt()} x ${sz(k).width.toInt()}, glyph ${t.glyph(ff).toInt()}, radius ${r == RivuletRadius.full ? 'full' : r}';
      final before = _before[name]!;
      sheet
        ..writeln(
          '| AppButton (M) | ${before['AppButton']} | ${after('m', RivuletControlSize.m, RivuletRadius.full)} |',
        )
        ..writeln(
          '| Hero action (L) | ${before['Hero Play pill']} | ${after('l', RivuletControlSize.l, RivuletRadius.full)} |',
        )
        ..writeln(
          '| Hero Like circle (L) | ${before['Hero Like circle']} | ${after('rowLike', RivuletControlSize.l, RivuletRadius.full)} |',
        )
        ..writeln(
          '| AppIconButton / back / search (M) | ${before['AppIconButton / back / search']} | ${after('im', RivuletControlSize.m, RivuletRadius.full)} |',
        )
        ..writeln(
          '| Menu pill (M) | ${before['Menu pill']} | ${RivuletControlSize.m.height(ff).toInt()} tall |',
        )
        ..writeln(
          '| AppChip (S) | ${before['AppChip']} | ${after('s', RivuletControlSize.s, RivuletRadius.full)} |',
        )
        ..writeln(
          '| AppTextField (M) | ${before['AppTextField']} | ${after('field', RivuletControlSize.m, RivuletRadius.full)} |',
        )
        ..writeln(
          '| Player play/pause (XL) | ${before.entries.last.value} | ${RivuletControlSize.xl.height(ff).toInt()}, glyph ${RivuletControlSize.xl.glyph(ff).toInt()} (rail unchanged on TV) |',
        )
        ..writeln(
          '| Posters / cards | medium 14 | medium ${RivuletRadius.medium.toInt()} |',
        )
        ..writeln(
          '| Panels / sheets / dialogs | mixed 12-32 | large ${RivuletRadius.large.toInt()} |',
        )
        ..writeln('| Badges | 6-10 | xs ${RivuletRadius.xs.toInt()} |');
    });

    _test('large text grows $name buttons instead of clipping', (tester) async {
      await _pump(
        tester,
        name,
        AppButton.primary(
          key: const ValueKey('m'),
          label: 'Play now',
          onActivate: () {},
        ),
        textScale: 1.5,
      );
      expect(
        tester.getSize(find.byKey(const ValueKey('m'))).height,
        greaterThanOrEqualTo(RivuletControlSize.m.height(_factors[name]!.ff)),
      );
      expect(tester.takeException(), isNull);
    });
  }

  _test('hero buttons keep their size at every window width', (tester) async {
    final sizes = <Size>[];
    for (final w in <double>[1280, 1920]) {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      tester.view.physicalSize = Size(w, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: AdaptiveBehavior(
            child: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: AppButton.primary(
                  key: const ValueKey('l'),
                  label: 'Play',
                  size: RivuletControlSize.l,
                  onActivate: () {},
                ),
              ),
            ),
          ),
        ),
      );
      sizes.add(tester.getSize(find.byKey(const ValueKey('l'))));
    }
    expect(sizes[0], sizes[1]);
  });
}
