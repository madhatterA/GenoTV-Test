import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:contracts/fakes.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:ui/ui.dart';

import 'support/fixture_artwork.dart';
import 'support/state_screen_registry.dart';
import 'support/surface_size.dart';

// Part 07 p15: phone pull-to-refresh, landscape safe area, sheet drag, hero
// height with a visible first row, small detail poster, search field extras.

const _phone = Size(390, 844);
const _inset = 47.0;

Future<void> _pump(
  WidgetTester tester,
  Widget home, {
  Size size = _phone,
  EdgeInsets padding = EdgeInsets.zero,
}) async {
  await setLogicalSize(tester, size);
  final artwork = await loadFixtureArtworkResolver(tester);
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppStrings.localizationsDelegates,
      supportedLocales: AppStrings.supportedLocales,
      theme: AppTheme.dark(tv: false),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(padding: padding),
        child: child!,
      ),
      home: AdaptiveBehavior(
        capabilities: const PlatformCapabilities.touch(),
        child: ArtworkResolverScope(
          resolver: artwork,
          child: Scaffold(backgroundColor: Colors.transparent, body: home),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 600));
}

Future<void> _pull(WidgetTester tester) async {
  final vertical = find.byWidgetPredicate(
    (w) => w is Scrollable && w.axis == Axis.vertical,
  );
  await tester.fling(vertical.first, const Offset(0, 400), 1000);
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
  await tester.pump(const Duration(seconds: 1));
}

HomeViewModel _homeModel() => HomeViewModel(
  rows: fixtureHomeRows(),
  loadState: HomeLoadState.content,
  firstDeferredSectionReady: true,
  secondDeferredSectionReady: true,
);

void main() {
  group('pull-to-refresh', () {
    testWidgets('Home calls onRetry', (tester) async {
      var reloads = 0;
      final model = _homeModel();
      addTearDown(model.dispose);
      await _pump(
        tester,
        HomeScreen(viewModel: model, onRetry: () => reloads++),
      );
      await _pull(tester);
      expect(reloads, 1);
    });

    for (final name in ['Movies', 'TV shows', 'Liked']) {
      testWidgets('$name grid reloads page 1', (tester) async {
        var firstPages = 0;
        await _pump(
          tester,
          PagedTitleGrid(
            title: name,
            initialQuery: TitleQuery(kind: TitleKind.movie),
            source: (query, page) async {
              if (page == 1) firstPages++;
              return TitlePage(items: browseGridItems(count: 12));
            },
          ),
        );
        expect(firstPages, 1);
        await _pull(tester);
        expect(firstPages, 2);
        expect(find.byType(PosterCard), findsWidgets);
      });
    }

    testWidgets('Genres calls onRefresh', (tester) async {
      var reloads = 0;
      await _pump(
        tester,
        GenresPage(
          genresByKind: {
            TitleKind.movie: [
              for (var i = 1; i <= 12; i++) TitleFilterOption(i, 'Genre $i'),
            ],
            TitleKind.tv: const [],
          },
          onSeeAll: (_, _) {},
          onRefresh: () async => reloads++,
        ),
      );
      await _pull(tester);
      expect(reloads, 1);
    });

    testWidgets('no indicator on desktop', (tester) async {
      final model = _homeModel();
      addTearDown(model.dispose);
      await setLogicalSize(tester, const Size(1280, 800));
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppStrings.localizationsDelegates,
          supportedLocales: AppStrings.supportedLocales,
          theme: AppTheme.dark(tv: false),
          home: AdaptiveBehavior(
            capabilities: const PlatformCapabilities(),
            child: HomeScreen(viewModel: model, onRetry: () {}),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.byType(RefreshIndicator), findsNothing);
    });
  });

  group('landscape safe area', () {
    const land = Size(844, 390);
    const pad = EdgeInsets.symmetric(horizontal: _inset);

    Future<void> noTextInInset(WidgetTester tester) async {
      expect(tester.takeException(), isNull);
      var checked = 0;
      for (final element in find.byType(RichText).evaluate()) {
        final box = element.renderObject! as RenderBox;
        if (!box.attached || !box.hasSize) continue;
        final text = (element.widget as RichText).text.toPlainText().trim();
        if (text.isEmpty) continue;
        final rect = box.localToGlobal(Offset.zero) & box.size;
        if (rect.top >= land.height || rect.bottom <= 0) continue;
        checked++;
        expect(
          rect.left,
          greaterThanOrEqualTo(_inset),
          reason: '"$text" starts inside the left inset',
        );
      }
      expect(checked, greaterThan(0));
    }

    for (final id in ['home', 'movie_detail', 'play_source', 'settings_root']) {
      testWidgets(id, (tester) async {
        final built = await p06MatrixFixtures[id]!();
        addTearDown(built.dispose);
        await _pump(tester, built.widget, size: land, padding: pad);
        await noTextInInset(tester);
      });
    }

    testWidgets('gutter token clears the inset', (tester) async {
      late double gutter;
      await _pump(
        tester,
        Builder(
          builder: (context) {
            gutter = RivuletSpacing.gutterOf(context);
            return const SizedBox();
          },
        ),
        size: land,
        padding: pad,
      );
      expect(gutter, _inset + 16);
    });
  });

  group('app sheet', () {
    Future<void> open(WidgetTester tester) async {
      await _pump(
        tester,
        Builder(
          builder: (context) => TextButton(
            onPressed: () =>
                showAppSheet<void>(context, (_) => const Text('x')),
            child: const Text('open'),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    testWidgets('handle is 36x4 and a long drag closes it', (tester) async {
      await open(tester);
      final handle = find.descendant(
        of: find.byKey(const ValueKey('app-sheet-handle')),
        matching: find.byType(Container),
      );
      expect(tester.getSize(handle), const Size(36, 4));
      await tester.drag(
        find.byKey(const ValueKey('app-sheet-handle')),
        const Offset(0, 260),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('app-sheet')), findsNothing);
    });

    testWidgets('a short drag springs back', (tester) async {
      await open(tester);
      await tester.drag(
        find.byKey(const ValueKey('app-sheet-handle')),
        const Offset(0, 80),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('app-sheet')), findsOneWidget);
    });
  });

  group('phone hero and detail', () {
    testWidgets('first poster row shows at least 100 px under the hero', (
      tester,
    ) async {
      final model = _homeModel();
      addTearDown(model.dispose);
      await _pump(tester, HomeScreen(viewModel: model));
      final tops = [
        for (final e in find.byType(PosterCard).evaluate())
          (e.renderObject! as RenderBox).localToGlobal(Offset.zero).dy,
        for (final e in find.byType(ContinueCard).evaluate())
          (e.renderObject! as RenderBox).localToGlobal(Offset.zero).dy,
      ]..sort();
      expect(tops, isNotEmpty);
      expect(_phone.height - tops.first, greaterThanOrEqualTo(100));
    });

    testWidgets('detail shows a 96 px poster left of the title', (
      tester,
    ) async {
      final built = await p06MatrixFixtures['movie_detail']!();
      addTearDown(built.dispose);
      await _pump(tester, built.widget);
      final poster = tester.getRect(
        find.byKey(const ValueKey<String>('detail-poster')),
      );
      final title = tester.getRect(
        find.byKey(const ValueKey<String>('detail-hero-title')),
      );
      expect(poster.width, 96);
      expect(poster.right, lessThanOrEqualTo(title.left));
    });
  });

  group('search field', () {
    testWidgets('clear button appears when non-empty and empties it', (
      tester,
    ) async {
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      await _pump(tester, AppTextField(controller: controller, hint: 'Search'));
      expect(find.byIcon(PhosphorIconsRegular.x), findsNothing);
      await tester.enterText(find.byType(TextField), 'abc');
      await tester.pump();
      expect(find.byIcon(PhosphorIconsRegular.x), findsOneWidget);
      await tester.tap(find.byIcon(PhosphorIconsRegular.x));
      await tester.pump();
      expect(controller.text, isEmpty);
    });

    testWidgets('spinner shows while a search runs', (tester) async {
      final loading = await publicScreenFixtures
          .firstWhere((f) => f.name == 'SearchScreen')
          .build(ScreenFixtureState.loading);
      addTearDown(loading.dispose);
      await _pump(tester, loading.widget);
      expect(find.byKey(const ValueKey('field-spinner')), findsOneWidget);
    });
  });
}
