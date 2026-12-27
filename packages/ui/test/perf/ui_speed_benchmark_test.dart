import 'dart:convert';
import 'dart:math' as math;

import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:contracts/fakes.dart';
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import '../support/fixture_artwork.dart';
import '../support/state_screen_registry.dart';
import '../support/surface_size.dart';

const Size _viewport = Size(1280, 800);

Map<String, double> _stats(List<int> micros) {
  final sorted = List<int>.from(micros)..sort();
  final sum = sorted.fold<int>(0, (a, b) => a + b);
  double ms(int us) => double.parse((us / 1000.0).toStringAsFixed(3));
  int pct(double p) =>
      sorted[math.min(sorted.length - 1, (p * (sorted.length - 1)).round())];
  return <String, double>{
    'avg': ms((sum / sorted.length).round()),
    'p50': ms(pct(0.50)),
    'p95': ms(pct(0.95)),
    'max': ms(sorted.last),
  };
}

Widget _wrapApp(
  Widget child, {
  required ImageProvider Function(String url) artwork,
  bool tv = false,
  PlatformCapabilities platform = const PlatformCapabilities(),
}) => ArtworkResolverScope(
  resolver: artwork,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    localizationsDelegates: AppStrings.localizationsDelegates,
    supportedLocales: AppStrings.supportedLocales,
    theme: AppTheme.dark(tv: tv),
    home: AdaptiveBehavior(
      capabilities: platform,
      child: tv ? TvScale(child: child) : child,
    ),
  ),
);

AppShell _buildShell({
  required String activeId,
  required Widget Function(BuildContext) homeBuilder,
  required Widget Function(BuildContext) settingsBuilder,
}) => AppShell(
  activeId: activeId,
  destinations: <AppDestination>[
    AppDestination(
      id: 'home',
      label: 'Home',
      icon: PhosphorIconsRegular.house,
      activeIcon: PhosphorIconsFill.house,
      builder: homeBuilder,
    ),
    AppDestination(
      id: 'movies',
      label: 'Movies',
      icon: PhosphorIconsRegular.filmSlate,
      activeIcon: PhosphorIconsFill.filmSlate,
      builder: (_) => const SizedBox.shrink(),
    ),
    AppDestination(
      id: 'series',
      label: 'Series',
      icon: PhosphorIconsRegular.television,
      activeIcon: PhosphorIconsFill.television,
      builder: (_) => const SizedBox.shrink(),
    ),
    AppDestination(
      id: 'settings',
      label: 'Settings',
      icon: PhosphorIconsRegular.gear,
      activeIcon: PhosphorIconsFill.gear,
      builder: settingsBuilder,
    ),
  ],
);

Future<List<int>> _measureScrollFrames(
  WidgetTester tester, {
  required Finder scrollableFinder,
  int warmup = 5,
  int frames = 60,
  double step = 18.0,
}) async {
  final state = tester.state<ScrollableState>(scrollableFinder.first);
  final pos = state.position;
  final maxExtent = math.max(1.0, pos.maxScrollExtent);

  for (var i = 0; i < warmup; i++) {
    final target = ((i + 1) * step) % maxExtent;
    pos.jumpTo(target);
    await tester.pump(const Duration(milliseconds: 16));
  }

  final samples = <int>[];
  final sw = Stopwatch();
  for (var i = 0; i < frames; i++) {
    final raw = (i + 1) * step;
    final cycle = maxExtent * 2;
    final m = raw % cycle;
    final target = m <= maxExtent ? m : cycle - m;
    sw
      ..reset()
      ..start();
    pos.jumpTo(target);
    await tester.pump(const Duration(milliseconds: 16));
    sw.stop();
    samples.add(sw.elapsedMicroseconds);
  }
  return samples;
}

void main() {
  final results = <String, Map<String, double>>{};

  tearDownAll(() {
    // Emit readable summary table + machine-parseable JSON line.
    final buf = StringBuffer()
      ..writeln('')
      ..writeln('=== UI Speed Benchmark Summary (1280x800, ms) ===')
      ..writeln(
        '${'workload'.padRight(42)} ${'avg'.padLeft(8)} ${'p50'.padLeft(8)} ${'p95'.padLeft(8)} ${'max'.padLeft(8)}',
      )
      ..writeln('-' * 78);
    results.forEach((name, s) {
      buf.writeln(
        '${name.padRight(42)} '
        '${s['avg']!.toStringAsFixed(3).padLeft(8)} '
        '${s['p50']!.toStringAsFixed(3).padLeft(8)} '
        '${s['p95']!.toStringAsFixed(3).padLeft(8)} '
        '${s['max']!.toStringAsFixed(3).padLeft(8)}',
      );
    });
    buf.writeln('BENCH_JSON:${jsonEncode(results)}');
    // ignore: avoid_print
    print(buf.toString());
  });

  testWidgets('ambient_bg cold cache and 100 repaints', (tester) async {
    await setLogicalSize(tester, _viewport);
    final artwork = await loadFixtureArtworkResolver(tester);
    final coldSamples = <int>[];
    final sw = Stopwatch();

    // Warm-up + 10 cold mounts with distinct keys so _GlowLayer regenerates.
    for (var i = 0; i < 12; i++) {
      sw
        ..reset()
        ..start();
      await tester.pumpWidget(
        _wrapApp(
          AmbientBackground(
            key: ValueKey<int>(i),
            child: const SizedBox.expand(),
          ),
          artwork: artwork,
        ),
      );
      await tester.pump();
      sw.stop();
      if (i >= 2) coldSamples.add(sw.elapsedMicroseconds);
    }
    results['ambient_bg_cold_cache'] = _stats(coldSamples);

    // 100 steady-state repaints on the CustomPaint render object.
    final customPaintFinder = find.descendant(
      of: find.byType(AmbientBackground),
      matching: find.byType(CustomPaint),
    );
    expect(customPaintFinder, findsWidgets);
    final renderObj = tester.renderObject(customPaintFinder.first);

    for (var i = 0; i < 5; i++) {
      renderObj.markNeedsPaint();
      await tester.pump(const Duration(milliseconds: 16));
    }

    final repaintSamples = <int>[];
    for (var i = 0; i < 100; i++) {
      sw
        ..reset()
        ..start();
      renderObj.markNeedsPaint();
      await tester.pump(const Duration(milliseconds: 16));
      sw.stop();
      repaintSamples.add(sw.elapsedMicroseconds);
    }
    results['ambient_bg_100_repaints'] = _stats(repaintSamples);
  });

  testWidgets('home_screen initial build and 60 scroll frames', (tester) async {
    await setLogicalSize(tester, _viewport);
    final artwork = await loadFixtureArtworkResolver(tester);
    final sw = Stopwatch();
    final initialSamples = <int>[];

    for (var i = 0; i < 4; i++) {
      final model = HomeViewModel(
        rows: fixtureHomeRows(),
        loadState: HomeLoadState.content,
        firstDeferredSectionReady: true,
        secondDeferredSectionReady: true,
      );
      sw
        ..reset()
        ..start();
      await tester.pumpWidget(
        _wrapApp(
          _buildShell(
            activeId: 'home',
            homeBuilder: (_) => HomeScreen(
              key: ValueKey<int>(i),
              viewModel: model,
              progress: <String, PlaybackProgress>{
                'fixture-0-0': PlaybackProgress(
                  mediaId: 'fixture-0-0',
                  position: const Duration(minutes: 35),
                  duration: const Duration(minutes: 100),
                  updatedAt: DateTime.utc(2026, 10, 9),
                  completed: false,
                ),
              },
              onItemTap: (_) {},
              onRetry: () {},
            ),
            settingsBuilder: (_) => const SizedBox.shrink(),
          ),
          artwork: artwork,
        ),
      );
      await tester.pump();
      sw.stop();
      if (i >= 1) initialSamples.add(sw.elapsedMicroseconds);
      await tester.pumpWidget(const SizedBox.shrink());
      model.dispose();
    }
    results['home_screen_initial_build'] = _stats(initialSamples);

    final model = HomeViewModel(
      rows: fixtureHomeRows(),
      loadState: HomeLoadState.content,
      firstDeferredSectionReady: true,
      secondDeferredSectionReady: true,
    );
    addTearDown(model.dispose);
    await tester.pumpWidget(
      _wrapApp(
        _buildShell(
          activeId: 'home',
          homeBuilder: (_) => HomeScreen(
            viewModel: model,
            progress: <String, PlaybackProgress>{
              'fixture-0-0': PlaybackProgress(
                mediaId: 'fixture-0-0',
                position: const Duration(minutes: 35),
                duration: const Duration(minutes: 100),
                updatedAt: DateTime.utc(2026, 10, 9),
                completed: false,
              ),
              'fixture-0-1': PlaybackProgress(
                mediaId: 'fixture-0-1',
                position: const Duration(minutes: 70),
                duration: const Duration(minutes: 100),
                updatedAt: DateTime.utc(2026, 10, 9),
                completed: false,
              ),
            },
            onItemTap: (_) {},
            onRetry: () {},
          ),
          settingsBuilder: (_) => const SizedBox.shrink(),
        ),
        artwork: artwork,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final scrollSamples = await _measureScrollFrames(
      tester,
      scrollableFinder: find.descendant(
        of: find.byType(HomeScreen),
        matching: find.byType(Scrollable),
      ),
    );
    results['home_screen_60_scroll_frames'] = _stats(scrollSamples);
  });

  testWidgets('settings_screen initial build and 60 scroll frames', (
    tester,
  ) async {
    await setLogicalSize(tester, _viewport);
    final artwork = await loadFixtureArtworkResolver(tester);
    final report = CapabilityReport(
      hardwareDecode: true,
      decoders: const <String>['h264', 'hevc'],
      hdrOutput: true,
      hdrFormats: const <String>['hdr10'],
      displayModeSwitching: false,
      audioPassthrough: false,
      passthroughFormats: const <String>[],
      diagnostics: const <String, String>{'fixture': 'bench'},
    );
    final sw = Stopwatch();
    final initialSamples = <int>[];

    for (var i = 0; i < 4; i++) {
      final settings = AppSettings(MemorySettingsStore());
      sw
        ..reset()
        ..start();
      await tester.pumpWidget(
        _wrapApp(
          _buildShell(
            activeId: 'settings',
            homeBuilder: (_) => const SizedBox.shrink(),
            settingsBuilder: (_) => SettingsScreen(
              key: ValueKey<int>(i),
              settings: settings,
              capabilities: report,
              available: const <SettingCapability>{},
            ),
          ),
          artwork: artwork,
        ),
      );
      await tester.pump();
      sw.stop();
      if (i >= 1) initialSamples.add(sw.elapsedMicroseconds);
      await tester.pumpWidget(const SizedBox.shrink());
    }
    results['settings_screen_initial_build'] = _stats(initialSamples);

    final settings = AppSettings(MemorySettingsStore());
    await tester.pumpWidget(
      _wrapApp(
        _buildShell(
          activeId: 'settings',
          homeBuilder: (_) => const SizedBox.shrink(),
          settingsBuilder: (_) => SettingsScreen(
            settings: settings,
            capabilities: report,
            available: const <SettingCapability>{},
          ),
        ),
        artwork: artwork,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final scrollSamples = await _measureScrollFrames(
      tester,
      scrollableFinder: find.descendant(
        of: find.byType(SettingsScreen),
        matching: find.byType(Scrollable),
      ),
    );
    results['settings_screen_60_scroll_frames'] = _stats(scrollSamples);
  });

  testWidgets('library_screen initial build and 60 scroll frames', (
    tester,
  ) async {
    await setLogicalSize(tester, _viewport);
    final artwork = await loadFixtureArtworkResolver(tester);
    final items = browseGridItems(count: 48);
    final sw = Stopwatch();
    final initialSamples = <int>[];

    for (var i = 0; i < 4; i++) {
      sw
        ..reset()
        ..start();
      await tester.pumpWidget(
        _wrapApp(
          LibraryScreen(
            key: ValueKey<int>(i),
            items: items,
            scope: BrowseScope.movies,
            genres: browseGenres,
            countries: browseCountries,
            onItemTap: (_) {},
          ),
          artwork: artwork,
        ),
      );
      await tester.pump();
      sw.stop();
      if (i >= 1) initialSamples.add(sw.elapsedMicroseconds);
      await tester.pumpWidget(const SizedBox.shrink());
    }
    results['library_screen_initial_build'] = _stats(initialSamples);

    await tester.pumpWidget(
      _wrapApp(
        LibraryScreen(
          items: items,
          scope: BrowseScope.movies,
          genres: browseGenres,
          countries: browseCountries,
          onItemTap: (_) {},
        ),
        artwork: artwork,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final scrollSamples = await _measureScrollFrames(
      tester,
      scrollableFinder: find.descendant(
        of: find.byType(LibraryScreen),
        matching: find.byType(Scrollable),
      ),
    );
    results['library_screen_60_scroll_frames'] = _stats(scrollSamples);
  });

  testWidgets('movie_detail initial build and 60 scroll frames', (
    tester,
  ) async {
    await setLogicalSize(tester, _viewport);
    final artwork = await loadFixtureArtworkResolver(tester);
    final presentation = moviePresentation(resume: true);
    final sw = Stopwatch();
    final initialSamples = <int>[];

    for (var i = 0; i < 4; i++) {
      sw
        ..reset()
        ..start();
      await tester.pumpWidget(
        _wrapApp(
          FavouritesScope(
            repository: FakeFavouritesRepository(),
            child: MovieDetailScreen(
              key: ValueKey<int>(i),
              presentation: presentation,
              onPlay: () {},
              onRelatedTap: (_) {},
              onTrailerTap: (_) {},
              onLinkTap: (_) {},
              onCastTap: (_) {},
            ),
          ),
          artwork: artwork,
        ),
      );
      await tester.pump();
      sw.stop();
      if (i >= 1) initialSamples.add(sw.elapsedMicroseconds);
      await tester.pumpWidget(const SizedBox.shrink());
    }
    results['movie_detail_initial_build'] = _stats(initialSamples);

    await tester.pumpWidget(
      _wrapApp(
        FavouritesScope(
          repository: FakeFavouritesRepository(),
          child: MovieDetailScreen(
            presentation: presentation,
            onPlay: () {},
            onRelatedTap: (_) {},
            onTrailerTap: (_) {},
            onLinkTap: (_) {},
            onCastTap: (_) {},
          ),
        ),
        artwork: artwork,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final scrollSamples = await _measureScrollFrames(
      tester,
      scrollableFinder: find.descendant(
        of: find.byType(MovieDetailScreen),
        matching: find.byType(Scrollable),
      ),
    );
    results['movie_detail_60_scroll_frames'] = _stats(scrollSamples);
  });

  Future<List<int>> benchGlassButton(
    WidgetTester tester, {
    required bool tv,
    required ImageProvider Function(String url) artwork,
  }) async {
    final platform = tv
        ? const PlatformCapabilities(isTv: true)
        : const PlatformCapabilities();
    final focusA = FocusNode();
    final focusB = FocusNode();
    addTearDown(focusA.dispose);
    addTearDown(focusB.dispose);

    await tester.pumpWidget(
      _wrapApp(
        AmbientBackground(
          child: Center(
            child: GlassSurface(
              padding: const EdgeInsets.all(24),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  AppButton.primary(
                    label: 'Play',
                    icon: PhosphorIconsFill.play,
                    focusNode: focusA,
                    onActivate: () {},
                  ),
                  const SizedBox(width: 12),
                  AppButton.secondary(
                    label: 'Details',
                    overMedia: true,
                    focusNode: focusB,
                    onActivate: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
        artwork: artwork,
        tv: tv,
        platform: platform,
      ),
    );
    await tester.pump();

    for (var i = 0; i < 6; i++) {
      (i.isEven ? focusA : focusB).requestFocus();
      await tester.pump(const Duration(milliseconds: 16));
    }

    final sw = Stopwatch();
    final samples = <int>[];
    for (var i = 0; i < 100; i++) {
      sw
        ..reset()
        ..start();
      if (i % 10 == 0) {
        (i % 20 == 0 ? focusA : focusB).requestFocus();
      }
      await tester.pump(const Duration(milliseconds: 16));
      sw.stop();
      samples.add(sw.elapsedMicroseconds);
    }
    return samples;
  }

  testWidgets('glass_button interaction 100 frames desktop', (tester) async {
    await setLogicalSize(tester, _viewport);
    final artwork = await loadFixtureArtworkResolver(tester);
    final samples = await benchGlassButton(
      tester,
      tv: false,
      artwork: artwork,
    );
    results['glass_button_interaction_100_frames_desktop'] = _stats(samples);
  });

  testWidgets('glass_button interaction 100 frames tv', (tester) async {
    await setLogicalSize(tester, _viewport);
    final artwork = await loadFixtureArtworkResolver(tester);
    final samples = await benchGlassButton(
      tester,
      tv: true,
      artwork: artwork,
    );
    results['glass_button_interaction_100_frames_tv'] = _stats(samples);
  });
}
