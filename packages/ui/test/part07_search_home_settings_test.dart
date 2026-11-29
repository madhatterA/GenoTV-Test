import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'package:ui/src/l10n_gen/app_strings.dart' show lookupAppStrings;
import 'package:ui/src/settings/settings_catalog.dart' show settingDescription;

import 'support/settings_shell_host.dart';
import 'support/surface_size.dart';

MediaItem _item(String id, MediaKind kind) =>
    MediaItem(id: id, title: 'T $id', kind: kind);

Widget _app(Widget home, {bool tv = false, Locale? locale}) => MaterialApp(
  localizationsDelegates: AppStrings.localizationsDelegates,
  supportedLocales: AppStrings.supportedLocales,
  locale: locale,
  theme: AppTheme.dark(tv: tv),
  home: AdaptiveBehavior(
    capabilities: tv
        ? const PlatformCapabilities.directionalPad()
        : const PlatformCapabilities(),
    child: home,
  ),
);

Future<TitlePage> _page(TitleQuery query, int page) async => TitlePage(
  items: [
    _item(
      '${query.kind.name}-1',
      query.kind == TitleKind.movie ? MediaKind.movie : MediaKind.episode,
    ),
  ],
);

String? _focusedKey() {
  final widget = FocusManager.instance.primaryFocus?.context?.widget;
  final key = FocusManager.instance.primaryFocus?.context
      ?.findAncestorWidgetOfExactType<AppRow>()
      ?.key;
  return key is ValueKey<String> ? key.value : widget?.key?.toString();
}

void main() {
  group('search', () {
    testWidgets('one query shows Movies and TV shows; chips filter', (
      tester,
    ) async {
      await setLogicalSize(tester, const Size(1280, 800));
      var firstPages = 0;
      await tester.pumpWidget(
        _app(
          SearchScreen(
            source: (query, page) {
              if (page == 1) firstPages++;
              return _page(query, page);
            },
          ),
        ),
      );
      await tester.enterText(find.byKey(const ValueKey('search-field')), 'abc');
      await tester.pump(const Duration(milliseconds: 360));
      await tester.pump();
      expect(firstPages, 2);
      expect(find.text('Movies'), findsWidgets);
      expect(find.text('TV shows'), findsOneWidget);
      expect(find.byType(PagedTitleGrid), findsNothing);
      await tester.tap(find.byKey(const ValueKey('title-kind-tv')));
      await tester.pumpAndSettle();
      expect(find.byType(PagedTitleGrid), findsOneWidget);
      expect(firstPages, 2, reason: 'a chip filters, it does not search');
      await tester.tap(find.byKey(const ValueKey('title-kind-tv')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('search-group-movie')), findsOneWidget);
    });

    testWidgets('TV: empty search shows recents, first recent focused', (
      tester,
    ) async {
      await setLogicalSize(tester, const Size(1920, 1080));
      final controller = LibrarySearchController(
        search: (_) async => [_item('a', MediaKind.movie)],
      )..updateQuery('alpha');
      await tester.pumpWidget(
        _app(
          SearchScreen(search: (_) async => const [], controller: controller),
          tv: true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));
      controller.updateQuery('');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('search-recents')), findsOneWidget);
      // Reopen: the controller already has recents, so focus starts on one.
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        _app(
          SearchScreen(search: (_) async => const [], controller: controller),
          tv: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(_focusedKey(), 'recent-alpha');
      controller.dispose();
    });
  });

  group('home', () {
    testWidgets('empty Home: reason, focused Open Settings, Retry', (
      tester,
    ) async {
      await setLogicalSize(tester, const Size(1280, 800));
      final selected = <String>[];
      var retried = 0;
      await tester.pumpWidget(
        _app(
          AppShellScope(
            backDispatcher: BackDispatcher(),
            select: selected.add,
            child: Scaffold(
              body: HomeScreen(
                viewModel: HomeViewModel(
                  rows: const [],
                  loadState: HomeLoadState.empty,
                ),
                onRetry: () => retried++,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Nothing to show yet. Check your sources in Settings or try again.',
        ),
        findsOneWidget,
      );
      expect(find.text('Retry'), findsOneWidget);
      final focus = FocusManager.instance.primaryFocus!.context!;
      expect(
        find.descendant(
          of: find.byWidget(focus.widget),
          matching: find.text('Open Settings'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Open Settings'));
      expect(selected, ['settings']);
      await tester.tap(find.text('Retry'));
      expect(retried, 1);
    });

    testWidgets('rows appear when their data is ready, focus stays', (
      tester,
    ) async {
      await setLogicalSize(tester, const Size(1280, 3000));
      List<HomeRow> rows(int n) => [
        for (var i = 0; i < n; i++)
          HomeRow(title: 'Row $i', items: [_item('r$i', MediaKind.movie)]),
      ];
      final model = HomeViewModel(rows: rows(2));
      await tester.pumpWidget(
        _app(Scaffold(body: HomeScreen(viewModel: model))),
      );
      await tester.pump(const Duration(milliseconds: 600));
      final before = FocusManager.instance.primaryFocus;
      model.replaceRows(rows(5));
      await tester.pump();
      // No fixed 2 s / 3 s wait: the rows are there on the next frame.
      expect(find.byKey(const ValueKey('row-Row 4')), findsOneWidget);
      expect(find.byType(FadeTransition), findsWidgets);
      expect(FocusManager.instance.primaryFocus, before);
      await tester.pumpAndSettle();
    });
  });

  group('settings', () {
    testWidgets('sections are ordered and the section is called Providers', (
      tester,
    ) async {
      await setLogicalSize(tester, const Size(1280, 1400));
      await pumpSettings(
        tester,
        AppSettings(MemorySettingsStore()),
        providersPage: settingsProvidersFixture,
      );
      double top(String key) => tester.getTopLeft(find.byKey(ValueKey(key))).dy;
      final order = [
        'section-languages',
        'section-playback',
        'section-subtitles',
        'section-audio',
        'section-video',
        'section-display',
        'section-providers',
        'section-streaming',
        'section-downloads',
        'section-performance',
      ];
      for (var i = 1; i < order.length; i++) {
        expect(top(order[i]), greaterThan(top(order[i - 1])), reason: order[i]);
      }
      expect(find.text('Providers'), findsOneWidget);
      expect(find.text('Sources'), findsNothing);
    });

    test('Farsi: Providers is «ارائه‌دهندگان»', () {
      expect(lookupAppStrings(const Locale('fa')).settings_providers, 'ارائه‌دهندگان');
    });

    test('every setting has a one-sentence description in both languages', () {
      final en = lookupAppStrings(const Locale('en')),
          fa = lookupAppStrings(const Locale('fa'));
      for (final def in settingDefs) {
        for (final text in [
          settingDescription(def, en),
          settingDescription(def, fa),
        ]) {
          expect(text.trim(), isNotEmpty, reason: def.id);
          expect(text.trim(), endsWith('.'), reason: def.id);
        }
      }
    });

    testWidgets('search filters by title and description', (tester) async {
      await setLogicalSize(tester, const Size(1280, 1400));
      await pumpSettings(
        tester,
        AppSettings(MemorySettingsStore()),
        available: SettingCapability.values.toSet(),
      );
      await tester.enterText(
        find.byKey(const ValueKey('settings-search')),
        'next episode',
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('setting-playback.autoPlayNext')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('section-video')), findsNothing);
      // Matches a description only ("headphones").
      await tester.enterText(
        find.byKey(const ValueKey('settings-search')),
        'headphones',
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('setting-audio.outputDevice')),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const ValueKey('settings-search')),
        'zzzz',
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('settings-search-none')),
        findsOneWidget,
      );
    });

    testWidgets('desktop-only fullscreen mode is hidden on phone', (
      tester,
    ) async {
      await setLogicalSize(tester, const Size(400, 800));
      await pumpSettings(
        tester,
        AppSettings(MemorySettingsStore()),
        available: SettingCapability.values.toSet(),
      );
      await tester.enterText(
        find.byKey(const ValueKey('settings-search')),
        'fullscreen',
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('setting-display.fullscreenMode')),
        findsNothing,
      );
    });
  });
}
