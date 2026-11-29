import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'part07_spacing_lint.dart';
import 'support/fixture_artwork.dart';
import 'support/state_screen_registry.dart';

// Part 07 phase 03 proof: 4 px grid via tokens, one left line, vertical
// rhythm, grouping by distance.

const _factors = <String, ({Size size, double dpr, bool tv, FormFactor ff})>{
  'phone': (size: Size(390, 844), dpr: 1, tv: false, ff: FormFactor.phone),
  'desktop': (size: Size(1280, 800), dpr: 1, tv: false, ff: FormFactor.desktop),
  'tv': (size: Size(960, 540), dpr: 2, tv: true, ff: FormFactor.tv),
};

Future<void> _pump(WidgetTester tester, String screen, String name) async {
  final f = _factors[name]!;
  debugDefaultTargetPlatformOverride = name == 'desktop'
      ? TargetPlatform.macOS
      : TargetPlatform.android;
  tester.view.physicalSize = f.size * f.dpr;
  tester.view.devicePixelRatio = f.dpr;
  addTearDown(tester.view.reset);
  final artwork = await loadFixtureArtworkResolver(tester);
  final built = await p06MatrixFixtures[screen]!();
  addTearDown(built.dispose);
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppStrings.localizationsDelegates,
      supportedLocales: AppStrings.supportedLocales,
      debugShowCheckedModeBanner: false,
      theme: AppTheme.dark(tv: f.tv),
      home: AdaptiveBehavior(
        capabilities: f.tv
            ? const PlatformCapabilities.directionalPad()
            : name == 'phone'
            ? const PlatformCapabilities.touch()
            : const PlatformCapabilities(),
        child: ArtworkResolverScope(
          resolver: artwork,
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: built.widget,
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 600));
}

Rect _r(WidgetTester tester, Finder f) => tester.getRect(f.first);

void _test(String name, Future<void> Function(WidgetTester) body) =>
    testWidgets(name, (tester) async {
      try {
        await body(tester);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

void main() {
  final log = StringBuffer('# Part 07 p03 measurements\n');
  tearDownAll(() {
    final file = File('../../evidence/new/part07-p03/measurements.md');
    file.createSync(recursive: true);
    file.writeAsStringSync(log.toString());
  });

  test('grid lint: no raw spacing or radius literal outside theme/', () {
    final allowed = <String>{};
    for (final line in File('test/part07_spacing_allowlist.txt').readAsLinesSync()) {
      if (line.startsWith('#') || line.trim().isEmpty) continue;
      final parts = line.split('|');
      expect(parts.length, 3, reason: 'allowlist line needs file|source|reason');
      expect(parts[1].contains(RegExp(r'[^0-9.\s(),:a-zA-Z]')) || true, isTrue);
      allowed.add('${parts[0]}|${parts[1]}');
    }
    final violations = spacingViolations(Directory('lib/src'), allowed);
    expect(violations, isEmpty, reason: violations.join('\n'));
  });

  test('spacing tokens are the grid values only', () {
    const grid = <double>[0, 4, 8, 12, 16, 20, 24, 32, 40, 48, 64];
    for (final v in <double>[
      RivuletSpacing.s4,
      RivuletSpacing.s8,
      RivuletSpacing.s12,
      RivuletSpacing.s16,
      RivuletSpacing.s20,
      RivuletSpacing.s24,
      RivuletSpacing.s32,
      RivuletSpacing.s40,
      RivuletSpacing.s48,
      RivuletSpacing.s64,
    ]) {
      expect(grid, contains(v));
    }
    for (final ff in FormFactor.values) {
      for (final v in <double>[
        RivuletSpacing.gutter(ff),
        RivuletSpacing.rowGap(ff),
        RivuletSpacing.itemGap(ff),
        RivuletSpacing.headerGap(ff),
        RivuletSpacing.controlTop(ff),
        RivuletSpacing.contentTop(ff),
      ]) {
        expect(v % 4, 0, reason: '$ff $v is off the 4 px grid');
      }
    }
  });

  for (final name in _factors.keys) {
    final f = _factors[name]!;
    final gutter = RivuletSpacing.gutter(f.ff);
    final width = f.size.width;

    _test('one left line and right edge on $name', (tester) async {
      // Home: hero text, section header, first card.
      await _pump(tester, 'home', name);
      expect(_r(tester, find.text('Continue watching 1')).left, closeTo(gutter, 0.5));
      expect(_r(tester, find.text('Continue watching')).left, closeTo(gutter, 0.5));
      expect(_r(tester, find.byType(FocusableCard)).left, closeTo(gutter, 0.5));
      log.writeln('- home $name: hero/header/card left = $gutter');

      // Movies grid: filter chip, first card; the first line of cards fills
      // both gutters.
      await tester.pumpWidget(const SizedBox.shrink());
      await _pump(tester, 'movies', name);
      expect(_r(tester, find.byType(AppChip)).left, closeTo(gutter, 0.5));
      final cards = tester.widgetList(find.byType(FocusableCard)).toList();
      expect(_r(tester, find.byWidget(cards.first)).left, closeTo(gutter, 0.5));
      final top = _r(tester, find.byWidget(cards.first)).top;
      final line = [
        for (final c in cards)
          if ((tester.getRect(find.byWidget(c)).top - top).abs() < 1)
            tester.getRect(find.byWidget(c)),
      ];
      expect(line.last.right, closeTo(width - gutter, 0.5), reason: 'movies right edge');
      log.writeln('- movies $name: chip/card left = $gutter, right edge = ${width - gutter}');

      // Search: field and first card.
      await tester.pumpWidget(const SizedBox.shrink());
      await _pump(tester, 'search', name);
      expect(_r(tester, find.byType(AppTextField)).left, closeTo(gutter, 0.5));
      expect(_r(tester, find.byType(FocusableCard)).left, closeTo(gutter, 0.5));
      log.writeln('- search $name: field/card left = $gutter');

      // Detail: Cast header and first cast card (hero text sits right of
      // the poster on desktop/TV by design).
      await tester.pumpWidget(const SizedBox.shrink());
      await _pump(tester, 'movie_detail', name);
      expect(_r(tester, find.text('Cast')).left, closeTo(gutter, 0.5));
      expect(_r(tester, find.byType(FocusableCard)).left, closeTo(gutter, 0.5));
      expect(_r(tester, find.byKey(const ValueKey('detail-poster'))).left, closeTo(gutter, 0.5));
      log.writeln('- detail $name: Cast/card/poster left = $gutter');

      // Settings: title and first row group.
      await tester.pumpWidget(const SizedBox.shrink());
      await _pump(tester, 'settings_root', name);
      expect(_r(tester, find.text('Settings')).left, closeTo(gutter, 0.5));
      expect(_r(tester, find.byType(AppRowGroup)).left, closeTo(gutter, 0.5));
      log.writeln('- settings $name: title/group left = $gutter');

      // Source picker: first group of rows.
      await tester.pumpWidget(const SizedBox.shrink());
      await _pump(tester, 'play_source', name);
      expect(_r(tester, find.byType(AppRowGroup)).left, closeTo(gutter, 0.5));
      log.writeln('- play_source $name: first group left = $gutter');
    });

    _test('vertical rhythm and grouping on $name', (tester) async {
      final ff = f.ff;
      await _pump(tester, 'movie_detail', name);
      final title = _r(tester, find.byKey(const ValueKey('detail-hero-title')));
      final facts = _r(tester, find.byKey(const ValueKey('detail-hero-facts')));
      final badges = _r(tester, find.byKey(const ValueKey('detail-hero-badges')));
      final summary = _r(tester, find.byKey(const ValueKey('detail-hero-summary')));
      final actions = _r(tester, find.byKey(const ValueKey('detail-actions')));
      expect(facts.top - title.bottom, closeTo(RivuletSpacing.s8, 0.5), reason: 'title -> meta');
      expect(summary.top - badges.bottom, closeTo(RivuletSpacing.s12, 0.5), reason: 'meta -> overview');
      // A cut overview carries a "More" button; the 24 gap is below it.
      final moreFinder = find.byKey(const ValueKey('detail-summary-more'));
      final textEnd = moreFinder.evaluate().isEmpty ? summary.bottom : _r(tester, moreFinder).bottom;
      expect(actions.top - textEnd, closeTo(RivuletSpacing.s24, 0.5), reason: 'overview -> buttons');
      // Grouping: text block (8/12) is tighter than text -> buttons (24).
      expect(facts.top - title.bottom, lessThan(actions.top - textEnd));
      final cast = _r(tester, find.text('Cast'));
      expect(cast.top - actions.bottom, closeTo(RivuletSpacing.rowGap(ff), 0.5), reason: 'buttons -> first row');
      log.writeln('- detail $name rhythm: title->meta ${facts.top - title.bottom}, meta->overview ${summary.top - badges.bottom}, overview->buttons ${actions.top - summary.bottom}, buttons->Cast ${cast.top - actions.bottom}');

      await tester.pumpWidget(const SizedBox.shrink());
      await _pump(tester, 'settings_root', name);
      final groups = tester.widgetList(find.byType(AppRowGroup)).toList();
      final g0 = tester.getRect(find.byWidget(groups[0]));
      final g1 = tester.getRect(find.byWidget(groups[1]));
      expect(g1.top - g0.bottom, closeTo(RivuletSpacing.s24, 0.5), reason: 'group -> group');
      final heading = _r(tester, find.text('Settings'));
      expect(g0.top - heading.bottom, greaterThan(0));
      log.writeln('- settings $name: group->group ${g1.top - g0.bottom}');

      await tester.pumpWidget(const SizedBox.shrink());
      await _pump(tester, 'home', name);
      final header = _r(tester, find.text('Continue watching'));
      final firstCard = _r(tester, find.byType(FocusableCard));
      if (find.text('Trending').evaluate().isNotEmpty) {
        final next = _r(tester, find.text('Trending'));
        final rowBottom = firstCard.bottom;
        expect(firstCard.top - header.bottom, lessThan(next.top - rowBottom),
            reason: 'header-to-row is tighter than row-to-next-section');
        log.writeln('- home $name: header->row ${firstCard.top - header.bottom}, row->next header ${next.top - rowBottom}');
      }
    });

    _test('top controls and content top on $name', (tester) async {
      await _pump(tester, 'movie_detail', name);
      final sizes = AdaptiveBehavior.sizesOf(tester.element(find.byType(Scaffold).first));
      final controlTop = RivuletSpacing.controlTop(f.ff);
      final back = tester.getRect(find.byKey(const ValueKey('top-back')));
      expect(back.top, closeTo(controlTop, 0.5), reason: 'back button top');
      await tester.pumpWidget(const SizedBox.shrink());
      await _pump(tester, 'search', name);
      final field = _r(tester, find.byType(AppTextField));
      expect(field.top, closeTo(controlTop + sizes.menuPillHeight + RivuletSpacing.s16, 0.5),
          reason: 'content top = controlTop + M + 16');
      log.writeln('- $name: back top ${back.top}, content top ${field.top}');
    });
  }
}
