import 'package:contracts/contracts.dart' show MediaItem, MediaKind;
import 'package:contracts/fakes.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/src/components/app_switch.dart';
import 'package:ui/ui.dart';

Widget _wrap({
  required Widget child,
  bool tv = false,
  bool phone = false,
  bool disableAnimations = false,
  bool opaque = false,
  Size? size,
}) {
  final logical = size ??
      (tv
          ? const Size(1280, 720)
          : phone
          ? const Size(400, 800)
          : const Size(1280, 800));
  final caps = tv
      ? const PlatformCapabilities.directionalPad()
      : phone
      ? const PlatformCapabilities.touch()
      : const PlatformCapabilities();
  return MaterialApp(
    localizationsDelegates: const [
      AppStrings.delegate,
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    supportedLocales: const [Locale('en'), Locale('fa')],
    theme: AppTheme.dark(tv: tv),
    home: MediaQuery(
      data: MediaQueryData(
        size: logical,
        disableAnimations: disableAnimations,
      ),
      child: UiAccessibility(
        reduceTransparency: opaque,
        child: AdaptiveBehavior(
          capabilities: caps,
          child: Scaffold(body: child),
        ),
      ),
    ),
  );
}

void main() {
  group('Phase 15 #40 non-TV Hero transitions', () {
    const item = MediaItem(
      id: 'shared-1',
      title: 'Shared Film',
      kind: MediaKind.movie,
    );

    testWidgets('PosterCard, ContinueCard, and DetailHero wrap art in Hero on desktop/phone', (
      tester,
    ) async {
      for (final phone in <bool>[false, true]) {
        await tester.pumpWidget(
          _wrap(
            phone: phone,
            child: SingleChildScrollView(
              child: Column(
                children: <Widget>[
                  const SizedBox(
                    width: 150,
                    height: 260,
                    child: PosterCard(item: item, heroTag: 'shelf:shared-1'),
                  ),
                  const SizedBox(
                    width: 288,
                    height: 220,
                    child: ContinueCard(item: item, heroTag: 'cont:shared-1'),
                  ),
                  DetailHero(
                    heroTag: 'detail:shared-1',
                    presentation: MovieDetailPresentation(
                      item: item,
                      poster: Uri.parse('https://example.invalid/p.jpg'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        final tags = tester
            .widgetList<Hero>(find.byType(Hero))
            .map((h) => h.tag)
            .toList();
        expect(tags, containsAll(<String>[
          'shelf:shared-1',
          'cont:shared-1',
          'detail:shared-1',
        ]));
      }
    });

    testWidgets('Hero is omitted on TV and under disableAnimations', (
      tester,
    ) async {
      for (final (tv, reduced) in <(bool, bool)>[(true, false), (false, true)]) {
        await tester.pumpWidget(
          _wrap(
            tv: tv,
            disableAnimations: reduced,
            child: SingleChildScrollView(
              child: Column(
                children: <Widget>[
                  const SizedBox(
                    width: 150,
                    height: 260,
                    child: PosterCard(item: item, heroTag: 'shelf:shared-1'),
                  ),
                  const SizedBox(
                    width: 288,
                    height: 220,
                    child: ContinueCard(item: item, heroTag: 'cont:shared-1'),
                  ),
                  DetailHero(
                    heroTag: 'detail:shared-1',
                    presentation: MovieDetailPresentation(
                      item: item,
                      poster: Uri.parse('https://example.invalid/p.jpg'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        expect(find.byType(Hero), findsNothing);
      }
    });

    testWidgets('two MediaShelves with same MediaItem emit distinct unique Hero tags', (
      tester,
    ) async {
      final memory = FocusMemory();
      await tester.pumpWidget(
        _wrap(
          child: Column(
            children: <Widget>[
              MediaShelf(
                title: 'Trending',
                items: const <MediaItem>[item],
                memory: memory,
                onFocused: (_) {},
              ),
              MediaShelf(
                title: 'Continue Watching',
                isContinueRow: true,
                items: const <MediaItem>[item],
                memory: memory,
                onFocused: (_) {},
              ),
            ],
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final tags = tester
          .widgetList<Hero>(find.byType(Hero))
          .map((h) => h.tag)
          .toList();
      expect(tags, <String>['Trending:shared-1', 'Continue Watching:shared-1']);
      expect(tags.toSet().length, tags.length);
    });

    testWidgets('MovieDetailScreen and SeriesDetailScreen forward heroTag; MediaGridSkeleton omits Hero', (
      tester,
    ) async {
      final presentation = MovieDetailPresentation(
        item: item,
        poster: Uri.parse('https://example.invalid/p.jpg'),
      );
      await tester.pumpWidget(
        _wrap(
          child: MovieDetailScreen(
            presentation: presentation,
            heroTag: 'movie-hero:shared-1',
          ),
        ),
      );
      expect(
        tester.widgetList<Hero>(find.byType(Hero)).map((h) => h.tag),
        contains('movie-hero:shared-1'),
      );

      final vm = SeriesViewModel(seasons: const <SeriesSeason>[]);
      addTearDown(vm.dispose);
      await tester.pumpWidget(
        _wrap(
          child: SeriesDetailScreen(
            presentation: presentation,
            viewModel: vm,
            heroTag: 'series-hero:shared-1',
            onPlay: (_) {},
          ),
        ),
      );
      expect(
        tester.widgetList<Hero>(find.byType(Hero)).map((h) => h.tag),
        contains('series-hero:shared-1'),
      );

      await tester.pumpWidget(
        _wrap(child: MediaGridSkeleton(memory: FocusMemory())),
      );
      expect(find.byType(Hero), findsNothing);
    });
  });

  group('Phase 15 #41 OverlayShell and PlayerDesktopPill cleanup', () {
    testWidgets('OverlayShell uses TintedSurface.overMedia + AppIconButton with zero BackdropFilter', (
      tester,
    ) async {
      var closed = false;
      await tester.pumpWidget(
        _wrap(
          child: OverlayShell(
            title: 'Tracks',
            onClose: () => closed = true,
            child: const Text('Body'),
          ),
        ),
      );
      expect(find.byKey(const ValueKey<String>('overlay-shell')), findsOneWidget);
      expect(tester.widget(find.byKey(const ValueKey<String>('overlay-shell'))), isA<TintedSurface>());
      expect(find.byType(BackdropFilter), findsNothing);
      expect(find.byType(Card), findsNothing);
      expect(find.byType(ListTile), findsNothing);
      expect(find.byType(AppIconButton), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey<String>('close-player-overlay')));
      await tester.pump();
      expect(closed, isTrue);
    });

    testWidgets('RivuletMotion.chromeFade is 180ms and PlayerDesktopPill lays out cleanly', (
      tester,
    ) async {
      expect(RivuletMotion.chromeFade, const Duration(milliseconds: 180));
      final controller = FakePlaybackController()
        ..setDuration(const Duration(minutes: 90));
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        _wrap(
          size: const Size(760, 480),
          child: Align(
            alignment: Alignment.bottomCenter,
            child: PlayerDesktopPill(
              controller: controller,
              state: controller.currentState,
              onSubtitles: () {},
              onAudio: () {},
              onInfo: () {},
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final wrap = tester.widget<Wrap>(
        find.descendant(
          of: find.byKey(const ValueKey<String>('player-desktop-pill')),
          matching: find.byType(Wrap),
        ),
      );
      expect(wrap.spacing, RivuletSpacing.s8);
      expect(wrap.runSpacing, RivuletSpacing.s8);
    });
  });

  group('Phase 15 #46 EmptyView monochrome geometric motif', () {
    testWidgets('renders CustomPaint empty-motif and respects opaque mode', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(child: const EmptyView(headline: 'Nothing here')),
      );
      final motif = find.byKey(const ValueKey<String>('empty-motif'));
      expect(motif, findsOneWidget);
      expect(tester.getSize(motif), const Size(120, 84));

      await tester.pumpWidget(
        _wrap(opaque: true, child: const EmptyView(headline: 'Nothing here')),
      );
      final icon = tester.widget<Icon>(find.byType(Icon));
      expect(icon.color, RivuletColors.dark().textPrimary);
      expect(find.byKey(const ValueKey<String>('empty-motif')), findsOneWidget);
    });
  });

  group('Phase 15 #51 RivuletMotion.spring and chip/switch animations', () {
    test('RivuletMotion.spring settles smoothly from 0 to 1', () {
      expect(RivuletMotion.spring.transform(0), 0);
      expect(RivuletMotion.spring.transform(1), 1);
      final mid = RivuletMotion.spring.transform(0.3);
      expect(mid, greaterThan(0.3));
      expect(mid, lessThanOrEqualTo(1.05));
    });

    testWidgets('AppChip animates with spring on desktop and snaps on TV/reduced motion', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(child: AppChip(label: 'Drama', selected: true, onActivate: () {})),
      );
      final desktopAnim = tester.widget<TweenAnimationBuilder<double>>(
        find.descendant(
          of: find.byType(AppChip),
          matching: find.byType(TweenAnimationBuilder<double>),
        ).last,
      );
      expect(desktopAnim.duration, RivuletMotion.fast);
      expect(desktopAnim.curve, RivuletMotion.spring);
      expect(
        find.descendant(
          of: find.byType(AppChip),
          matching: find.byType(DecoratedBox),
        ),
        findsWidgets,
      );
      expect(
        find.descendant(
          of: find.byType(AppChip),
          matching: find.byType(AnimatedSwitcher),
        ),
        findsOneWidget,
      );

      for (final (tv, reduced) in <(bool, bool)>[(true, false), (false, true)]) {
        await tester.pumpWidget(
          _wrap(
            tv: tv,
            disableAnimations: reduced,
            child: AppChip(label: 'Drama', selected: true, onActivate: () {}),
          ),
        );
        final instant = tester.widget<TweenAnimationBuilder<double>>(
          find.descendant(
            of: find.byType(AppChip),
            matching: find.byType(TweenAnimationBuilder<double>),
          ).last,
        );
        expect(instant.duration, Duration.zero);
      }
    });

    testWidgets('AppSwitch uses RivuletMotion.spring and snaps on TV/reduced motion', (
      tester,
    ) async {
      await tester.pumpWidget(_wrap(child: const AppSwitch(value: false)));
      final anim = tester.widget<AnimatedContainer>(
        find.descendant(
          of: find.byType(AppSwitch),
          matching: find.byType(AnimatedContainer),
        ),
      );
      expect(anim.duration, RivuletMotion.fast);
      expect(anim.curve, RivuletMotion.spring);

      await tester.pumpWidget(
        _wrap(disableAnimations: true, child: const AppSwitch(value: true)),
      );
      final reduced = tester.widget<AnimatedContainer>(
        find.descendant(
          of: find.byType(AppSwitch),
          matching: find.byType(AnimatedContainer),
        ),
      );
      expect(reduced.duration, Duration.zero);
    });
  });
}
