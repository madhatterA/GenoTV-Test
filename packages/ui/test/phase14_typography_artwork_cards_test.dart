import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:contracts/contracts.dart' show MediaItem, MediaKind;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:skeletonizer/skeletonizer.dart';
import 'package:ui/src/detail/rating_mark.dart';
import 'package:ui/ui.dart';

Future<Uint8List> _pngBytes(int w, int h, ui.Color color) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawRect(
    ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    ui.Paint()..color = color,
  );
  final image = await recorder.endRecording().toImage(w, h);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

Widget _wrap({
  required Widget child,
  bool tv = false,
  bool phone = false,
  bool disableAnimations = false,
  bool highContrast = false,
  Locale locale = const Locale('en'),
  double dpr = 2.0,
  ArtworkResolver? resolver,
}) {
  final size = tv
      ? const Size(1280, 720)
      : phone
      ? const Size(400, 800)
      : const Size(1280, 800);
  final caps = tv
      ? const PlatformCapabilities.directionalPad()
      : phone
      ? const PlatformCapabilities.touch()
      : const PlatformCapabilities();
  return MaterialApp(
    locale: locale,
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
        size: size,
        devicePixelRatio: dpr,
        disableAnimations: disableAnimations,
        highContrast: highContrast,
      ),
      child: AdaptiveBehavior(
        capabilities: caps,
        child: ArtworkResolverScope(
          resolver: resolver ?? (url) => MemoryImage(Uint8List(0)),
          child: Scaffold(body: child),
        ),
      ),
    ),
  );
}

bool _hasHairlineForegroundBorder(WidgetTester tester, Finder root) {
  final hairline = RivuletColors.dark().artworkOutline;
  final boxes = tester.widgetList<DecoratedBox>(
    find.descendant(of: root, matching: find.byType(DecoratedBox)),
  );
  for (final box in boxes) {
    if (box.position != DecorationPosition.foreground) continue;
    final dec = box.decoration;
    if (dec is! BoxDecoration) continue;
    final border = dec.border;
    if (border is Border &&
        border.top.color == hairline &&
        border.top.width == 1) {
      return true;
    }
  }
  return false;
}

void main() {
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
  });

  group('Phase 14 #32 typography tokens', () {
    testWidgets('ProgressOverlay uses caption and label tokens', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          child: const Stack(
            children: <Widget>[
              ProgressOverlay(unwatchedCount: 4),
            ],
          ),
        ),
      );
      final badge = tester.widget<Text>(find.text('4'));
      expect(badge.style!.fontSize, RivuletTokens.dark(tv: false).typeStyles.caption.fontSize);

      await tester.pumpWidget(
        _wrap(
          child: const Stack(
            children: <Widget>[
              ProgressOverlay(progress: 0.4, infoText: 'S1, E2 • 35m'),
            ],
          ),
        ),
      );
      final info = tester.widget<Text>(find.text('S1, E2 • 35m'));
      expect(info.style!.fontSize, RivuletTokens.dark(tv: false).typeStyles.label.fontSize);
    });

    testWidgets('RatingMark default style uses title token and preserves brand palette', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(child: const RatingMark(imdb: '8.4', scale: 1)),
      );
      final score = tester.widget<Text>(find.text('8.4'));
      final expected = RivuletTokens.dark(tv: false).typeStyles.title;
      expect(score.style!.fontSize, expected.fontSize);
      expect(score.style!.color, RatingBrandPalette.score);
      expect(score.style!.fontFamily, expected.fontFamily);
      expect(RatingBrandPalette.imdb, const Color(0xFFF5C518));
      expect(RatingBrandPalette.tmdb, const Color(0xFF0D253F));
      expect(RatingBrandPalette.tomato, const Color(0xFFFA320A));
    });
  });

  group('Phase 14 #33 official title logos', () {
    test('MovieDetailPresentation.copyWith keeps and updates logo', () {
      final base = MovieDetailPresentation(
        item: const MediaItem(
          id: 'm1',
          title: 'Dune',
          kind: MediaKind.movie,
        ),
        logo: Uri.parse('https://example.invalid/logo1.png'),
      );
      expect(base.copyWith(isWatched: true).logo, base.logo);
      final next = Uri.parse('https://example.invalid/logo2.png');
      expect(base.copyWith(logo: next).logo, next);
    });

    testWidgets('DetailHero renders bounded logo and preserves semantic label/key', (
      tester,
    ) async {
      final bytes = (await tester.runAsync(
        () => _pngBytes(400, 120, const Color(0xFFFFFFFF)),
      ))!;
      final logoUri = Uri.parse('https://example.invalid/title-logo.png');
      await tester.pumpWidget(
        _wrap(
          resolver: (_) => MemoryImage(bytes),
          child: DetailHero(
            presentation: MovieDetailPresentation(
              item: const MediaItem(
                id: 'm-logo',
                title: 'Harbor Light',
                kind: MediaKind.movie,
              ),
              logo: logoUri,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final titleFinder = find.byKey(const ValueKey<String>('detail-hero-title'));
      expect(titleFinder, findsOneWidget);
      final semantics = tester.widget<Semantics>(titleFinder);
      expect(semantics.properties.label, 'Harbor Light');
      final box = tester.widget<ConstrainedBox>(
        find.descendant(
          of: titleFinder,
          matching: find.byType(ConstrainedBox),
        ).first,
      );
      expect(box.constraints.maxHeight, 96);
      final img = tester.widget<Image>(
        find.descendant(of: titleFinder, matching: find.byType(Image)),
      );
      expect(img.fit, BoxFit.contain);
    });

    testWidgets('DetailHero and HeroBackdrop fall back to text when logo fails', (
      tester,
    ) async {
      final logoUri = Uri.parse('https://example.invalid/broken-logo.png');
      await tester.pumpWidget(
        _wrap(
          resolver: (_) => MemoryImage(Uint8List.fromList(<int>[1, 2, 3])),
          child: SingleChildScrollView(
            child: Column(
              children: <Widget>[
                HeroBackdrop(
                  item: const MediaItem(
                    id: 'h-fallback',
                    title: 'Night Ferry',
                    kind: MediaKind.movie,
                  ),
                  logo: logoUri,
                ),
                DetailHero(
                  presentation: MovieDetailPresentation(
                    item: const MediaItem(
                      id: 'd-fallback',
                      title: 'Salt Wind',
                      kind: MediaKind.movie,
                    ),
                    logo: logoUri,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('Night Ferry'), findsOneWidget);
      expect(find.text('Salt Wind'), findsOneWidget);
    });

    testWidgets('phone logo maxHeight clamps to 64', (tester) async {
      final bytes = (await tester.runAsync(
        () => _pngBytes(300, 100, const Color(0xFFFFFFFF)),
      ))!;
      await tester.pumpWidget(
        _wrap(
          phone: true,
          resolver: (_) => MemoryImage(bytes),
          child: DetailHero(
            presentation: MovieDetailPresentation(
              item: const MediaItem(
                id: 'm-phone-logo',
                title: 'Compact Title',
                kind: MediaKind.movie,
              ),
              logo: Uri.parse('https://example.invalid/phone-logo.png'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final box = tester.widget<ConstrainedBox>(
        find.descendant(
          of: find.byKey(const ValueKey<String>('detail-hero-title')),
          matching: find.byType(ConstrainedBox),
        ).first,
      );
      expect(box.constraints.maxHeight, 64);
    });
  });

  group('Phase 14 #35 and #48 hairline borders and cast DPR bounds', () {
    testWidgets('PosterCard and ContinueCard render 1px hairline foreground border', (
      tester,
    ) async {
      const item = MediaItem(
        id: 'card-1',
        title: 'Card One',
        kind: MediaKind.movie,
      );
      await tester.pumpWidget(
        _wrap(
          child: const Row(
            children: <Widget>[
              SizedBox(width: 150, height: 260, child: PosterCard(item: item)),
              SizedBox(
                width: 288,
                height: 220,
                child: ContinueCard(item: item),
              ),
            ],
          ),
        ),
      );
      expect(_hasHairlineForegroundBorder(tester, find.byType(PosterCard)), isTrue);
      expect(_hasHairlineForegroundBorder(tester, find.byType(ContinueCard)), isTrue);
    });

    testWidgets('DetailHero poster has hairline border and stays 2:3', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          child: DetailHero(
            presentation: MovieDetailPresentation(
              item: const MediaItem(
                id: 'm-poster',
                title: 'Poster Test',
                kind: MediaKind.movie,
              ),
              poster: Uri.parse('https://example.invalid/p.jpg'),
            ),
          ),
        ),
      );
      final poster = find.byKey(const ValueKey<String>('detail-poster'));
      expect(_hasHairlineForegroundBorder(tester, poster), isTrue);
      final size = tester.getSize(poster);
      expect(size.height, closeTo(size.width * 1.5, 0.5));
    });

    testWidgets('Cast thumb sets DPR decode bounds, hairline border, and s32 fallback icon', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          dpr: 2.0,
          child: MovieDetailScreen(
            presentation: MovieDetailPresentation(
              item: const MediaItem(
                id: 'm-cast',
                title: 'Cast Movie',
                kind: MediaKind.movie,
              ),
              cast: <CastMember>[
                CastMember(
                  id: 1,
                  name: 'Actor With Photo',
                  photo: Uri.parse('https://example.invalid/actor.jpg'),
                ),
                const CastMember(id: 2, name: 'Actor Without Photo'),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      final thumbs = find.byKey(const ValueKey<String>('cast-thumb'));
      expect(thumbs, findsNWidgets(2));
      expect(_hasHairlineForegroundBorder(tester, thumbs.at(0)), isTrue);
      expect(_hasHairlineForegroundBorder(tester, thumbs.at(1)), isTrue);

      final art = tester.widget<ArtworkView>(
        find.descendant(of: thumbs.at(0), matching: find.byType(ArtworkView)),
      );
      expect(art.decodeWidthPx, isNotNull);
      expect(art.decodeHeightPx, isNotNull);

      final icon = tester.widget<Icon>(
        find.descendant(of: thumbs.at(1), matching: find.byType(Icon)),
      );
      expect(icon.size, RivuletSpacing.s32);
    });
  });

  group('Phase 14 #37 focus lift shadow (!tv only)', () {
    Iterable<BoxShadow> _shadowsIn(WidgetTester tester, Key key) => tester
        .widgetList<DecoratedBox>(
          find.descendant(
            of: find.byKey(key),
            matching: find.byType(DecoratedBox),
          ),
        )
        .map((d) => d.decoration)
        .whereType<BoxDecoration>()
        .expand((d) => d.boxShadow ?? const <BoxShadow>[]);

    testWidgets('desktop keyboard focus paints subtle BoxShadow', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        final node = FocusNode();
        addTearDown(node.dispose);
        await tester.pumpWidget(
          _wrap(
            child: FocusableCard(
              surfaceId: 's',
              itemId: 'c1',
              memory: FocusMemory(),
              focusNode: node,
              child: const SizedBox.expand(),
            ),
          ),
        );
        node.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        final shadows = _shadowsIn(tester, const ValueKey<String>('c1'));
        expect(shadows, hasLength(1));
        expect(shadows.first.blurRadius, 18);
        expect(shadows.first.offset, const Offset(0, 6));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('TV and highContrast keep zero BoxShadow on focused card', (
      tester,
    ) async {
      try {
        final tvNode = FocusNode();
        addTearDown(tvNode.dispose);
        await tester.pumpWidget(
          _wrap(
            tv: true,
            child: FocusableCard(
              surfaceId: 's',
              itemId: 'c-tv',
              memory: FocusMemory(),
              focusNode: tvNode,
              child: const SizedBox.expand(),
            ),
          ),
        );
        tvNode.requestFocus();
        await tester.pumpAndSettle();
        expect(_shadowsIn(tester, const ValueKey<String>('c-tv')), isEmpty);

        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        final hcNode = FocusNode();
        addTearDown(hcNode.dispose);
        await tester.pumpWidget(
          _wrap(
            highContrast: true,
            child: FocusableCard(
              surfaceId: 's',
              itemId: 'c-hc',
              memory: FocusMemory(),
              focusNode: hcNode,
              child: const SizedBox.expand(),
            ),
          ),
        );
        hcNode.requestFocus();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(_shadowsIn(tester, const ValueKey<String>('c-hc')), isEmpty);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  group('Phase 14 #42 flush leading fact alignment and qualityBadges omitted', () {
    testWidgets('leading year link aligns flush without Transform.translate and omits qualityBadges', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          child: DetailHero(
            presentation: const MovieDetailPresentation(
              item: MediaItem(
                id: 'm-align',
                title: 'Aligned Title',
                kind: MediaKind.movie,
              ),
              year: '2024',
              contentRating: 'PG-13',
              qualityBadges: <String>['4K', 'HDR10'],
              links: <DetailLink>[
                DetailLink('2024', '2024', 'primary_release_year'),
              ],
            ),
            onLinkTap: (_) {},
          ),
        ),
      );
      final titleLeft = tester
          .getTopLeft(find.byKey(const ValueKey<String>('detail-hero-title')))
          .dx;
      final yearLink = find.byKey(
        const ValueKey<String>('detail-link-primary_release_year-2024'),
      );
      expect(
        tester
            .getTopLeft(find.descendant(of: yearLink, matching: find.text('2024')))
            .dx,
        closeTo(titleLeft, 0.5),
      );
      expect(
        find.ancestor(of: yearLink, matching: find.byType(Transform)),
        findsNothing,
      );
      expect(find.text('4K'), findsNothing);
      expect(find.text('HDR10'), findsNothing);
      expect(find.text('PG-13'), findsOneWidget);
    });
  });

  group('Phase 14 #43 tokenized skeleton pulse and artwork placeholder border', () {
    testWidgets('MediaGridSkeleton uses RivuletMotion.skeletonPulse on desktop and SolidColorEffect on TV', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(child: MediaGridSkeleton(memory: FocusMemory())),
      );
      final desktopEffect =
          tester.widget<SkeletonizerScope>(find.byType(SkeletonizerScope)).config.effect;
      expect(desktopEffect, isA<PulseEffect>());
      expect(
        (desktopEffect as PulseEffect).duration,
        RivuletMotion.skeletonPulse,
      );

      await tester.pumpWidget(
        _wrap(tv: true, child: MediaGridSkeleton(memory: FocusMemory())),
      );
      final tvEffect =
          tester.widget<SkeletonizerScope>(find.byType(SkeletonizerScope)).config.effect;
      expect(tvEffect, isA<SolidColorEffect>());
    });

    testWidgets('ArtworkView loading placeholder renders hairline border', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          child: SizedBox(
            width: 120,
            height: 180,
            child: ArtworkView(
              requestId: 'loading-art',
              provider: const NetworkImage('https://example.invalid/slow.jpg'),
              aspect: 2 / 3,
              fallbackKind: MediaKind.movie,
            ),
          ),
        ),
      );
      final hairline = RivuletColors.dark().artworkOutline;
      final bordered = tester.widgetList<DecoratedBox>(
        find.descendant(
          of: find.byType(ArtworkView),
          matching: find.byType(DecoratedBox),
        ),
      ).any((box) {
        final d = box.decoration;
        return d is BoxDecoration &&
            d.border is Border &&
            (d.border! as Border).top.color == hairline;
      });
      expect(bordered, isTrue);
    });
  });

  group('Phase 14 #45 editorial episode cards', () {
    const ep = SeriesEpisode(
      season: 1,
      episode: 3,
      title: 'S01E03 · Storm Warning',
      duration: Duration(minutes: 45),
      description: 'A long storm traps the crew inside the station overnight.',
    );

    testWidgets('renders S1 • E3 pill, runtime chip, hairline thumb border, and phone 1-line description', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          phone: true,
          child: EpisodeRow(
            episode: ep,
            onPlay: () {},
            onShowDetails: () {},
          ),
        ),
      );
      expect(find.byKey(const ValueKey<String>('episode-row-1-3')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('episode-details-1-3')), findsOneWidget);
      expect(find.text('S1 • E3'), findsOneWidget);
      expect(find.text('45 min'), findsOneWidget);
      expect(
        _hasHairlineForegroundBorder(
          tester,
          find.byKey(const ValueKey<String>('episode-thumb')),
        ),
        isTrue,
      );
      final phoneDesc = tester.widget<Text>(find.text(ep.description));
      expect(phoneDesc.maxLines, 1);

      await tester.pumpWidget(
        _wrap(
          child: EpisodeRow(episode: ep, onPlay: () {}),
        ),
      );
      final desktopDesc = tester.widget<Text>(find.text(ep.description));
      expect(desktopDesc.maxLines, 2);
    });

    testWidgets('renders localized Persian season/episode tag', (tester) async {
      await tester.pumpWidget(
        _wrap(
          locale: const Locale('fa'),
          child: EpisodeRow(episode: ep, onPlay: () {}),
        ),
      );
      expect(find.text('فصل ۱ • قسمت ۳'), findsOneWidget);
    });
  });
}
