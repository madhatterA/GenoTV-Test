import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/src/play_flow/stream_display.dart';
import 'package:ui/ui.dart';

import 'support/fixture_artwork.dart';
import 'support/surface_size.dart';

const _moviejavanMessage = 'MovieJavan login is not set up yet.';

// Real provider order: MovieJavan (parked — auth not wired up), 30nama,
// DigiMoviez (the owner IS logged in to it, so it's a normal working
// provider here — not a failure fixture).
final _providers = <UiProviderOption>[
  const UiProviderOption(
    id: 'moviejavan',
    name: 'MovieJavan',
    state: UiProviderState.failed,
    message: _moviejavanMessage,
  ),
  const UiProviderOption(
    id: 'thirtynama',
    name: '30nama',
    state: UiProviderState.ready,
  ),
  const UiProviderOption(
    id: 'digimoviez',
    name: 'DigiMoviez',
    state: UiProviderState.ready,
  ),
];

final _streams = <SourceSpec>[
  SourceSpec(
    kind: SourceKind.hlsUrl,
    uri: Uri.parse('https://cdn.thirtynama.example/a.m3u8'),
    label: 'Inception 1080p HLS',
    quality: '1080p',
  ),
  SourceSpec(
    kind: SourceKind.httpUrl,
    uri: Uri.parse('https://cdn.thirtynama.example/b.mkv'),
    label: 'Inception 2160p WEB-DL',
    quality: '2160p',
    expectedBytes: 36400000000,
  ),
  SourceSpec(
    kind: SourceKind.httpUrl,
    uri: Uri.parse('https://cdn.thirtynama.example/c.mkv'),
    label: 'Inception 1080p WEB-DL',
    quality: '1080p',
    expectedBytes: 2400000000,
  ),
];

Widget _app({
  String? selectedProviderId,
  UiStreamList streams = const UiStreamListNone(),
  ValueChanged<String>? onProviderSelected,
  ValueChanged<SourceSpec>? onStreamSelected,
  VoidCallback? onBack,
  VoidCallback? onInsertLink,
}) => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  debugShowCheckedModeBanner: false,
  theme: ThemeData.dark().copyWith(
    extensions: <ThemeExtension<dynamic>>[RivuletTokens.dark(tv: false)],
  ),
  home: PlaySourceScreen(
    title: 'Inception',
    subtitle: '2010 · Movie',
    providers: _providers,
    selectedProviderId: selectedProviderId,
    streams: streams,
    backdropArtwork: 'https://example.invalid/inception-backdrop?ar=land',
    onProviderSelected: onProviderSelected ?? (_) {},
    onStreamSelected: onStreamSelected ?? (_) {},
    onBack: onBack ?? () {},
    onInsertLink: onInsertLink,
  ),
);

Future<Widget> _wrapped(WidgetTester tester, Widget app) async {
  final resolver = await loadFixtureArtworkResolver(tester);
  return ArtworkResolverScope(resolver: resolver, child: app);
}

void main() {
  for (final width in [480.0, 800.0, 1280.0]) {
    testWidgets('torrent peers and file info fit at $width', (tester) async {
      await setLogicalSize(tester, Size(width, 800));
      final torrent = SourceSpec(
        kind: SourceKind.torrentMagnet,
        uri: Uri.parse('magnet:?xt=urn:btih:abc'),
        label: 'Film.1080p.x265-YIFY\nRelease group: YIFY\nSeeders: 733\nLeechers: 66',
        fileHint: 'Film.1080p.x265-YIFY.mkv',
        expectedBytes: 1503238553,
      );
      await tester.pumpWidget(
        await _wrapped(
          tester,
          _app(
            selectedProviderId: 'thirtynama',
            streams: UiStreamListReady([torrent]),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const ValueKey<String>('stream-info')));
      await tester.pumpAndSettle();
      expect(find.text('File name'), findsOneWidget);
      expect(find.text('Film.1080p.x265-YIFY.mkv'), findsOneWidget);
    });
  }
  testWidgets('selecting a provider keeps its row and text size', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(1280, 800));
    await tester.pumpWidget(await _wrapped(tester, _app()));
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey<String>('provider-row-thirtynama'));
    final size = tester.getSize(row);
    final label = find.descendant(of: row, matching: find.byType(Text)).first;
    final textSize = tester.getSize(label);
    await tester.pumpWidget(
      await _wrapped(tester, _app(selectedProviderId: 'thirtynama')),
    );
    await tester.pumpAndSettle();
    expect(tester.getSize(row), size);
    expect(tester.getSize(label), textSize);
    final tokens = RivuletTokens.of(tester.element(row));
    expect(tokens.colors.panelRowSelectedFill.a, lessThan(0.3));
  });

  testWidgets(
    'torrent rows show success-coloured seeders with a down arrow and retained release info',
    (tester) async {
      await setLogicalSize(tester, const Size(1920, 1080));
      final torrent = SourceSpec(
        kind: SourceKind.torrentMagnet,
        uri: Uri.parse('magnet:?xt=urn:btih:abc'),
        label: 'Film.2020.1080p.x265-YIFY\nRelease group: YIFY\nSeeders: 12\nLeechers: 3',
      );
      await tester.pumpWidget(
        await _wrapped(
          tester,
          _app(
            selectedProviderId: 'thirtynama',
            streams: UiStreamListReady([torrent]),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('YIFY'), findsOneWidget);
      // Seeders only: green count with a down arrow; leechers are not shown.
      expect(
        tester.widget<Text>(find.text('12')).style!.color,
        RivuletTokens.of(tester.element(find.text('12'))).colors.success,
      );
      expect(find.byIcon(PhosphorIconsRegular.arrowDown), findsOneWidget);
      expect(find.textContaining('↑'), findsNothing);
      expect(find.text('3'), findsNothing);
      await expectLater(
        find.byType(PlaySourceScreen),
        matchesGoldenFile('goldens/play_source_torrent.png'),
      );
      await tester.tap(find.byKey(const ValueKey<String>('stream-info')));
      await tester.pumpAndSettle();
      expect(find.text('Release'), findsOneWidget);
      expect(find.text('Film.2020.1080p.x265-YIFY'), findsOneWidget);
    },
  );
  for (final size in const [
    Size(480, 480),
    Size(800, 600),
    Size(1280, 800),
    Size(1920, 1080),
  ]) {
    testWidgets(
      'provider + stream list lays out at ${size.width.toInt()}x${size.height.toInt()}',
      (tester) async {
        await setLogicalSize(tester, size);
        await tester.pumpWidget(
          await _wrapped(
            tester,
            _app(
              selectedProviderId: 'thirtynama',
              streams: UiStreamListReady(_streams),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('providers golden', (tester) async {
    await setLogicalSize(tester, const Size(1920, 1080));
    await tester.pumpWidget(await _wrapped(tester, _app(onInsertLink: () {})));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byType(PlaySourceScreen),
      matchesGoldenFile('goldens/play_source_providers.png'),
    );
  });

  testWidgets('loading golden', (tester) async {
    await setLogicalSize(tester, const Size(1920, 1080));
    await tester.pumpWidget(
      await _wrapped(
        tester,
        _app(
          selectedProviderId: 'thirtynama',
          streams: const UiStreamListLoading(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byType(PlaySourceScreen),
      matchesGoldenFile('goldens/play_source_loading.png'),
    );
  });

  testWidgets('streams golden', (tester) async {
    await setLogicalSize(tester, const Size(1920, 1080));
    await tester.pumpWidget(
      await _wrapped(
        tester,
        _app(
          selectedProviderId: 'thirtynama',
          streams: UiStreamListReady(_streams),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byType(PlaySourceScreen),
      matchesGoldenFile('goldens/play_source_streams.png'),
    );
  });

  testWidgets('all compact badges remain on one stream row', (tester) async {
    await setLogicalSize(tester, const Size(1920, 1080));
    final featured = SourceSpec(
      kind: SourceKind.httpUrl,
      uri: Uri.parse(
        'https://cdn.example/Movie.2160p.HDR10%2B.DoVi.10bit.x265.CC.Farsi.Dubbed-CtrlHD.mkv',
      ),
    );
    await tester.pumpWidget(
      await _wrapped(
        tester,
        _app(
          selectedProviderId: 'thirtynama',
          streams: UiStreamListReady([featured]),
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final badge in ['4K', 'HDR10+', 'DV', '10-bit', 'H.265']) {
      expect(find.text(badge), findsOneWidget);
    }
    expect(find.byKey(const ValueKey<String>('badge-cc')), findsOneWidget);
    expect(find.text('Dubbed'), findsOneWidget);
    expect(find.text('CtrlHD'), findsOneWidget);
    expect(
      tester.getCenter(find.text('4K')).dy,
      tester.getCenter(find.text('H.265')).dy,
    );
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byType(PlaySourceScreen),
      matchesGoldenFile('goldens/play_source_badges.png'),
    );
  });

  testWidgets('streams focused golden — stream row 1 focused', (tester) async {
    await setLogicalSize(tester, const Size(1920, 1080));
    await tester.pumpWidget(
      await _wrapped(
        tester,
        _app(
          selectedProviderId: 'thirtynama',
          streams: UiStreamListReady(_streams),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // Row 0 autofocuses on mount (Decisions: "first stream row takes
    // focus"); move to row 1 explicitly with a directional key the row
    // itself doesn't intercept, then simulate focus arriving there so the
    // pill/focus-ring treatment is provable without shipping a
    // key-driven up/down traversal this phase doesn't ask for.
    // `stream-row-1` wraps two `Focus` widgets: an outer one (arrow-left
    // handling only, its own unrelated implicit node) and `PanelRow`'s own
    // inner one, which shares `_StreamRowState`'s node — the one that
    // actually drives both the pill/ring visual and the row content's
    // focused-foreground color. `.last` is the inner one.
    final row1 = tester.widget<Focus>(
      find
          .descendant(
            of: find.byKey(const ValueKey<String>('stream-row-1')),
            matching: find.byType(Focus),
          )
          .last,
    );
    row1.focusNode?.requestFocus();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byType(PlaySourceScreen),
      matchesGoldenFile('goldens/play_source_streams_focused.png'),
    );
  });

  testWidgets('failed golden — tapped provider fails (MovieJavan auth)', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(1920, 1080));
    await tester.pumpWidget(
      await _wrapped(
        tester,
        _app(
          selectedProviderId: 'moviejavan',
          streams: const UiStreamListFailed(_moviejavanMessage),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byType(PlaySourceScreen),
      matchesGoldenFile('goldens/play_source_failed.png'),
    );
  });

  testWidgets('tapping a provider row calls onProviderSelected', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(1920, 1080));
    String? selected;
    await tester.pumpWidget(
      await _wrapped(tester, _app(onProviderSelected: (id) => selected = id)),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('provider-row-thirtynama')),
    );
    await tester.pump();
    expect(selected, 'thirtynama');
    expect(tester.takeException(), isNull);
  });

  testWidgets('tapping stream row 2 calls onStreamSelected with second spec', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(1920, 1080));
    SourceSpec? selected;
    await tester.pumpWidget(
      await _wrapped(
        tester,
        _app(
          selectedProviderId: 'thirtynama',
          streams: UiStreamListReady(_streams),
          onStreamSelected: (spec) => selected = spec,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('stream-row-1')));
    await tester.pump();
    expect(selected, _streams[1]);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'HLS variants show one Auto row and file info shows filename only',
    (tester) async {
      await setLogicalSize(tester, const Size(1920, 1080));
      final variants = [
        _streams.first,
        SourceSpec(
          kind: SourceKind.hlsUrl,
          uri: Uri.parse('https://cdn.example/auto.m3u8?token=private'),
          label: 'HLS Auto',
        ),
        _streams[1],
      ];
      await tester.pumpWidget(
        await _wrapped(
          tester,
          _app(
            selectedProviderId: 'thirtynama',
            streams: UiStreamListReady(variants),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('stream-row-2')), findsNothing);
      expect(find.text('HLS'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey<String>('stream-info')).first);
      await tester.pumpAndSettle();
      expect(find.text('auto.m3u8'), findsOneWidget);
      expect(find.textContaining('token=private'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Escape calls onBack', (tester) async {
    await setLogicalSize(tester, const Size(1920, 1080));
    var backCalled = false;
    await tester.pumpWidget(
      await _wrapped(tester, _app(onBack: () => backCalled = true)),
    );
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(backCalled, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a provider row keeps its height while its links load', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(1280, 800));
    Widget screen(UiProviderState state) => MaterialApp(
      localizationsDelegates: const [AppStrings.delegate],
      theme: ThemeData.dark().copyWith(
        extensions: <ThemeExtension<dynamic>>[RivuletTokens.dark(tv: false)],
      ),
      home: PlaySourceScreen(
        title: 'Inception',
        providers: [
          UiProviderOption(id: 'thirtynama', name: '30nama', state: state),
        ],
        selectedProviderId: 'thirtynama',
        streams: state == UiProviderState.loading
            ? const UiStreamListLoading()
            : UiStreamListReady(_streams),
        onProviderSelected: (_) {},
        onStreamSelected: (_) {},
        onBack: () {},
      ),
    );
    final row = find.byKey(const ValueKey<String>('provider-row-thirtynama'));
    await tester.pumpWidget(
      await _wrapped(tester, screen(UiProviderState.ready)),
    );
    await tester.pumpAndSettle();
    final ready = tester.getSize(row);
    await tester.pumpWidget(
      await _wrapped(tester, screen(UiProviderState.loading)),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(
      find.byKey(const ValueKey<String>('provider-loading')),
      findsOneWidget,
    );
    expect(tester.getSize(row), ready);
  });

  testWidgets('streams sort by size; torrents also by seeds', (tester) async {
    await setLogicalSize(tester, const Size(1280, 800));
    SourceSpec torrent(String name, int seeders, int bytes) => SourceSpec(
      kind: SourceKind.torrentMagnet,
      uri: Uri.parse('magnet:?xt=urn:btih:$name'),
      label: '$name.1080p-GRP\nRelease group: $name\nSeeders: $seeders',
      expectedBytes: bytes,
    );
    final specs = [
      torrent('Small', 900, 1000),
      torrent('Huge', 5, 9000),
      torrent('Mid', 300, 5000),
    ];
    Future<List<String>> order() async {
      final names = <String>[];
      for (var i = 0; i < 3; i++) {
        final row = find.byKey(ValueKey<String>('stream-row-$i'));
        names.add(
          ['Small', 'Huge', 'Mid'].firstWhere(
            (n) => find
                .descendant(of: row, matching: find.text(n))
                .evaluate()
                .isNotEmpty,
          ),
        );
      }
      return names;
    }

    await tester.pumpWidget(
      await _wrapped(
        tester,
        _app(
          selectedProviderId: 'thirtynama',
          streams: UiStreamListReady(specs),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(await order(), ['Small', 'Huge', 'Mid']); // default order kept
    await tester.tap(find.byKey(const ValueKey<String>('stream-sort')));
    await tester.pumpAndSettle();
    expect(find.text('Size'), findsOneWidget);
    expect(find.text('Seeds'), findsOneWidget);
    await tester.tap(find.text('Size'));
    await tester.pumpAndSettle();
    expect(await order(), ['Huge', 'Mid', 'Small']);
    await tester.tap(find.byKey(const ValueKey<String>('stream-sort')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Seeds'));
    await tester.pumpAndSettle();
    expect(await order(), ['Small', 'Mid', 'Huge']);
  });

  testWidgets('non-torrent streams offer Size only', (tester) async {
    await setLogicalSize(tester, const Size(1280, 800));
    await tester.pumpWidget(
      await _wrapped(
        tester,
        _app(
          selectedProviderId: 'thirtynama',
          streams: UiStreamListReady(_streams),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('stream-sort')));
    await tester.pumpAndSettle();
    expect(find.text('Size'), findsOneWidget);
    expect(find.text('Seeds'), findsNothing);
  });

  testWidgets(
    'torrent titles with a bare % render in default and sorted order',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 800));
      final specs = [
        // Magnet whose display name holds a raw '%'; no label, so the name
        // comes from the magnet itself.
        SourceSpec(
          kind: SourceKind.torrentMagnet,
          uri: Uri.parse('magnet:?xt=urn:btih:aaa&dn=Movie 100% Uncut 2160p'),
          expectedBytes: 9000,
        ),
        SourceSpec(
          kind: SourceKind.torrentMagnet,
          uri: Uri.parse('magnet:?xt=urn:btih:bbb'),
          label: 'Movie 100% Uncut 2160p\nRelease group: GRP\nSeeders: 5',
          fileHint: 'Movie 100% Uncut 2160p.mkv',
          expectedBytes: 5000,
        ),
      ];
      await tester.pumpWidget(
        await _wrapped(
          tester,
          _app(
            selectedProviderId: 'thirtynama',
            streams: UiStreamListReady(specs),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        parseStreamDisplay(specs[0], providerName: 'T').fileName,
        'Movie 100% Uncut 2160p',
      );
      for (final choice in ['Size', 'Seeds']) {
        await tester.tap(find.byKey(const ValueKey<String>('stream-sort')));
        await tester.pumpAndSettle();
        await tester.tap(find.text(choice));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const ValueKey<String>('stream-row-1')),
          findsOneWidget,
        );
      }
      await tester.tap(find.byKey(const ValueKey<String>('stream-info')).first);
      await tester.pumpAndSettle();
      expect(find.textContaining('100% Uncut'), findsWidgets);
    },
  );

  group('N22 two-pane remote & keyboard navigation', () {
    Widget tvHost({
      required List<UiProviderOption> providers,
      String? selectedProviderId,
      UiStreamList streams = const UiStreamListNone(),
      VoidCallback? onBack,
      VoidCallback? onLogin,
      ValueChanged<String>? onProviderLogin,
      VoidCallback? onRetry,
      VoidCallback? onRefresh,
      BackDispatcher? backDispatcher,
      PageEntry? pageEntry,
      ValueChanged<LogicalKeyboardKey>? onLeakedKey,
    }) {
      Widget screen = PlaySourceScreen(
        title: 'Inception',
        subtitle: '2010 · Movie',
        providers: providers,
        selectedProviderId: selectedProviderId,
        streams: streams,
        onProviderSelected: (_) {},
        onStreamSelected: (_) {},
        onBack: onBack ?? () {},
        onLogin: onLogin,
        onProviderLogin: onProviderLogin,
        onRetry: onRetry,
        onRefresh: onRefresh,
      );
      if (pageEntry != null) {
        screen = PageEntryFocus(entry: pageEntry, child: screen);
      }
      if (backDispatcher != null) {
        screen = AppShellScope(backDispatcher: backDispatcher, child: screen);
      }
      if (onLeakedKey != null) {
        screen = Focus(
          canRequestFocus: false,
          onKeyEvent: (_, event) {
            if (event is KeyDownEvent) onLeakedKey(event.logicalKey);
            return KeyEventResult.ignored;
          },
          child: screen,
        );
      }
      return MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        debugShowCheckedModeBanner: false,
        theme: ThemeData.dark().copyWith(
          extensions: <ThemeExtension<dynamic>>[RivuletTokens.dark(tv: true)],
        ),
        home: AdaptiveBehavior(
          capabilities: const PlatformCapabilities.directionalPad(),
          child: screen,
        ),
      );
    }

    FocusNode focusNodeInside(WidgetTester tester, Finder container) {
      final focus = tester.widget<Focus>(
        find.descendant(of: container, matching: find.byType(Focus)).first,
      );
      return focus.focusNode!;
    }

    bool isFocusInside(WidgetTester tester, Finder container) {
      final primary = FocusManager.instance.primaryFocus;
      if (primary == null) return false;
      final nodes = find
          .descendant(of: container, matching: find.byType(Focus))
          .evaluate()
          .map((e) => (e.widget as Focus).focusNode);
      return nodes.contains(primary);
    }

    testWidgets(
      'Right reaches trailing BuyButton then ErrorView Login, and Left returns to selected provider',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 720));
        var loginCalls = 0;
        final loginProviders = <UiProviderOption>[
          const UiProviderOption(
            id: 'moviejavan',
            name: 'MovieJavan',
            state: UiProviderState.failed,
            message: 'Log in first',
            needsLogin: true,
          ),
          const UiProviderOption(
            id: 'thirtynama',
            name: '30nama',
            state: UiProviderState.failed,
            message: 'Log in first',
            needsLogin: true,
          ),
          const UiProviderOption(
            id: 'torrents',
            name: 'Torrents',
            state: UiProviderState.ready,
          ),
        ];
        final leaked = <LogicalKeyboardKey>[];
        await tester.pumpWidget(
          tvHost(
            providers: loginProviders,
            selectedProviderId: 'thirtynama',
            streams: const UiStreamListFailed(
              'Log in first',
              needsLogin: true,
            ),
            onLogin: () => loginCalls++,
            onLeakedKey: leaked.add,
          ),
        );
        await tester.pumpAndSettle();

        final thirtyRow = find.byKey(
          const ValueKey<String>('provider-row-thirtynama'),
        );
        final thirtyLogin = find.byKey(
          const ValueKey<String>('provider-login-thirtynama'),
        );
        final errorPanel = find.byKey(
          const ValueKey<String>('play-source-failed'),
        );

        // Start from the selected provider row.
        focusNodeInside(tester, thirtyRow).requestFocus();
        await tester.pump();
        expect(isFocusInside(tester, thirtyRow), isTrue);
        expect(isFocusInside(tester, thirtyLogin), isFalse);

        // 1st Right steps onto the trailing BuyButton ("Log in").
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(isFocusInside(tester, thirtyLogin), isTrue);

        // Left from BuyButton returns to the provider row.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        expect(isFocusInside(tester, thirtyRow), isTrue);
        expect(isFocusInside(tester, thirtyLogin), isFalse);

        // Right -> BuyButton -> Right -> ErrorView primary ("Log in") button.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(isFocusInside(tester, thirtyLogin), isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(isFocusInside(tester, errorPanel), isTrue);

        // Select activates Login on ErrorView.
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await tester.pump();
        expect(loginCalls, 1);

        // Left from ErrorView returns to the currently selected provider (30nama), NOT index 0.
        leaked.clear();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        expect(FocusManager.instance.primaryFocus, focusNodeInside(tester, thirtyRow));
        expect(leaked, isEmpty);
      },
    );

    testWidgets(
      'Right returns ignored when stream pane has no focusable control, and reaches Retry on failure',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 720));
        final leaked = <LogicalKeyboardKey>[];
        await tester.pumpWidget(
          tvHost(
            providers: _providers,
            selectedProviderId: 'thirtynama',
            streams: const UiStreamListNone(),
            onLeakedKey: leaked.add,
          ),
        );
        await tester.pumpAndSettle();

        final thirtyRow = find.byKey(
          const ValueKey<String>('provider-row-thirtynama'),
        );
        focusNodeInside(tester, thirtyRow).requestFocus();
        await tester.pump();

        // No focusable control in stream pane -> Right must return ignored.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(leaked, contains(LogicalKeyboardKey.arrowRight));

        // Now show Retry error -> Right jumps straight to Retry button.
        leaked.clear();
        var retried = false;
        await tester.pumpWidget(
          tvHost(
            providers: _providers,
            selectedProviderId: 'thirtynama',
            streams: const UiStreamListFailed('Network timeout'),
            onRetry: () => retried = true,
            onLeakedKey: leaked.add,
          ),
        );
        await tester.pumpAndSettle();
        focusNodeInside(tester, thirtyRow).requestFocus();
        await tester.pump();

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(
          isFocusInside(
            tester,
            find.byKey(const ValueKey<String>('play-source-failed')),
          ),
          isTrue,
        );
        expect(leaked, isEmpty);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(retried, isTrue);
      },
    );

    testWidgets(
      'Right reaches stream-info, Left steps back to row then selected provider, and Left from Sort/Refresh never leaks',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 720));
        final leaked = <LogicalKeyboardKey>[];
        await tester.pumpWidget(
          tvHost(
            providers: _providers,
            selectedProviderId: 'thirtynama',
            streams: UiStreamListReady(_streams),
            onRefresh: () {},
            onLeakedKey: leaked.add,
          ),
        );
        await tester.pumpAndSettle();

        final thirtyRow = find.byKey(
          const ValueKey<String>('provider-row-thirtynama'),
        );
        final playBest = find.byKey(
          const ValueKey<String>('stream-play-best'),
        );
        final row0 = find.byKey(const ValueKey<String>('stream-row-0'));
        final row0Info = find.descendant(
          of: row0,
          matching: find.byKey(const ValueKey<String>('stream-info')),
        );
        final sortChip = find.byKey(const ValueKey<String>('stream-sort'));
        final refreshChip = find.byKey(
          const ValueKey<String>('stream-refresh'),
        );

        // TV mode auto-focuses first stream control on mount.
        expect(
          FocusManager.instance.primaryFocus,
          focusNodeInside(tester, playBest),
        );

        // Move to stream-row-0 -> Right reaches stream-info -> Left steps back to row0 -> Left jumps to selected provider.
        focusNodeInside(tester, row0).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pump();
        expect(isFocusInside(tester, row0Info), isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        expect(FocusManager.instance.primaryFocus, focusNodeInside(tester, row0));

        leaked.clear();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        expect(
          FocusManager.instance.primaryFocus,
          focusNodeInside(tester, thirtyRow),
        );
        expect(leaked, isEmpty);

        // From Refresh -> Left moves to Sort -> Left returns to selected provider (never leaks!).
        focusNodeInside(tester, refreshChip).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        expect(isFocusInside(tester, sortChip), isTrue);

        leaked.clear();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pump();
        expect(
          FocusManager.instance.primaryFocus,
          focusNodeInside(tester, thirtyRow),
        );
        expect(leaked, isEmpty);
      },
    );

    testWidgets(
      'registers BackDispatcher, PopScope, and PageEntryFocus',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 720));
        final dispatcher = BackDispatcher();
        final entry = PageEntry();
        var backCount = 0;
        await tester.pumpWidget(
          tvHost(
            providers: _providers,
            selectedProviderId: 'thirtynama',
            streams: UiStreamListReady(_streams),
            onBack: () => backCount++,
            backDispatcher: dispatcher,
            pageEntry: entry,
          ),
        );
        await tester.pumpAndSettle();

        expect(entry.node, isNotNull);
        expect(dispatcher.hasHandlers, isTrue);
        expect(dispatcher.dispatch(), isTrue);
        expect(backCount, 1);

        // PopScope handles system maybePop() as well.
        final nav = Navigator.of(
          tester.element(find.byType(PlaySourceScreen)),
        );
        await nav.maybePop();
        await tester.pump();
        expect(backCount, 2);
      },
    );

    testWidgets(
      'guards _focusStreamsAfterFrame on Desktop pointer mode and empty streams',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 800));
        // Desktop defaults to InputMode.pointer: transitioning to Ready must NOT steal focus.
        await tester.pumpWidget(
          await _wrapped(
            tester,
            _app(
              selectedProviderId: 'thirtynama',
              streams: const UiStreamListNone(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final thirtyRow = find.byKey(
          const ValueKey<String>('provider-row-thirtynama'),
        );
        final thirtyNode = focusNodeInside(tester, thirtyRow);
        thirtyNode.requestFocus();
        await tester.pump();
        expect(FocusManager.instance.primaryFocus, thirtyNode);

        await tester.pumpWidget(
          await _wrapped(
            tester,
            _app(
              selectedProviderId: 'thirtynama',
              streams: UiStreamListReady(_streams),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          FocusManager.instance.primaryFocus,
          thirtyNode,
          reason: 'Desktop pointer click must not yank focus to stream row 0',
        );

        // Empty streams in TV mode must not throw or lose focus to an unattached node.
        await tester.pumpWidget(
          tvHost(
            providers: _providers,
            selectedProviderId: 'thirtynama',
            streams: const UiStreamListReady(<SourceSpec>[]),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          isFocusInside(
            tester,
            find.byKey(const ValueKey<String>('play-source-providers')),
          ),
          isTrue,
        );
      },
    );

    testWidgets(
      'D-pad focus stays locked on selected stream row when late streams or slower provider finishes',
      (tester) async {
        await setLogicalSize(tester, const Size(1920, 1080));
        final initialProviders = <UiProviderOption>[
          const UiProviderOption(
            id: 'fast',
            name: 'Fast',
            state: UiProviderState.ready,
          ),
          const UiProviderOption(
            id: 'slow',
            name: 'Slow',
            state: UiProviderState.loading,
          ),
        ];
        final initialStreams = <SourceSpec>[
          SourceSpec(
            kind: SourceKind.httpUrl,
            uri: Uri.parse('https://fast.example/1080p.mkv'),
            quality: '1080p',
            label: 'Fast 1080p',
          ),
          SourceSpec(
            kind: SourceKind.httpUrl,
            uri: Uri.parse('https://fast.example/720p.mkv'),
            quality: '720p',
            label: 'Fast 720p',
          ),
        ];

        await tester.pumpWidget(
          tvHost(
            providers: initialProviders,
            selectedProviderId: 'fast',
            streams: UiStreamListReady(initialStreams, loadingMore: true),
          ),
        );
        await tester.pumpAndSettle();

        // Move focus down onto stream-row-1 (Fast 720p).
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        final focusedBefore = FocusManager.instance.primaryFocus;
        expect(focusedBefore, isNotNull);
        expect(
          isFocusInside(
            tester,
            find.byKey(const ValueKey<String>('stream-row-1')),
          ),
          isTrue,
        );

        // Append a late stream AND mark the slower provider ready.
        final updatedProviders = <UiProviderOption>[
          const UiProviderOption(
            id: 'fast',
            name: 'Fast',
            state: UiProviderState.ready,
          ),
          const UiProviderOption(
            id: 'slow',
            name: 'Slow',
            state: UiProviderState.ready,
          ),
        ];
        final updatedStreams = <SourceSpec>[
          ...initialStreams,
          SourceSpec(
            kind: SourceKind.httpUrl,
            uri: Uri.parse('https://fast.example/480p.mkv'),
            quality: '480p',
            label: 'Fast 480p',
          ),
        ];
        await tester.pumpWidget(
          tvHost(
            providers: updatedProviders,
            selectedProviderId: 'fast',
            streams: UiStreamListReady(updatedStreams, loadingMore: false),
          ),
        );
        await tester.pumpAndSettle();

        expect(FocusManager.instance.primaryFocus, same(focusedBefore));
        expect(
          isFocusInside(
            tester,
            find.byKey(const ValueKey<String>('stream-row-1')),
          ),
          isTrue,
        );
      },
    );

    test('parseStreamDisplay emits 5.1, 7.1, Atmos, Persian Sub, and Fast without false positives', () {
      final atmos = parseStreamDisplay(
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse(
            'https://example.invalid/Movie.2025.2160p.Atmos.7.1.Farsi.Sub.mkv',
          ),
        ),
        providerName: 'Test',
        fast: true,
      );
      expect(
        atmos.badges,
        containsAll(<String>['4K', 'Atmos', '7.1', 'Persian Sub', 'Fast']),
      );
      expect(atmos.badges, isNot(contains('5.1')));

      final fiveOne = parseStreamDisplay(
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse(
            'https://example.invalid/Show.S01E01.1080p.DDP5.1.Persian_Sub.mkv',
          ),
          label: 'Speed: Fast',
        ),
        providerName: 'Test',
      );
      expect(
        fiveOne.badges,
        containsAll(<String>['1080p', '5.1', 'Persian Sub', 'Fast']),
      );

      final groupGuard = parseStreamDisplay(
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse(
            'https://example.invalid/Movie.2025.1080p-Atmos.mkv',
          ),
        ),
        providerName: 'Test',
      );
      expect(groupGuard.badges, isNot(contains('Atmos')));
      expect(groupGuard.badges, isNot(contains('Fast')));
      expect(groupGuard.badges, isNot(contains('Persian Sub')));
      expect(groupGuard.badges, isNot(contains('5.1')));
    });

    testWidgets(
      'not-logged-in provider shows status immediately, is dimmed vs connected, and Login passes providerId',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 720));
        final loginIds = <String>[];
        await tester.pumpWidget(
          tvHost(
            providers: const <UiProviderOption>[
              UiProviderOption(
                id: 'ccloud',
                name: 'CCloud',
                state: UiProviderState.ready,
              ),
              UiProviderOption(
                id: 'film2media',
                name: 'Film2Media',
                state: UiProviderState.idle,
                needsLogin: true,
              ),
              UiProviderOption(
                id: 'zarfilm',
                name: 'ZarFilm',
                state: UiProviderState.failed,
                message: 'Timed out',
              ),
            ],
            streams: const UiStreamListNone(),
            onProviderLogin: loginIds.add,
          ),
        );
        await tester.pumpAndSettle();

        final ccloudRow = find.byKey(
          const ValueKey<String>('provider-row-ccloud'),
        );
        final f2mRow = find.byKey(
          const ValueKey<String>('provider-row-film2media'),
        );
        final zarRow = find.byKey(
          const ValueKey<String>('provider-row-zarfilm'),
        );

        // Immediately shows "Not signed in" before any click.
        expect(
          find.descendant(of: f2mRow, matching: find.text('Not signed in')),
          findsOneWidget,
        );

        // Visual hierarchy: connected provider full opacity; signed-out and failed dimmed.
        double opacityOf(Finder row) => tester
            .widget<Opacity>(
              find.descendant(
                of: row,
                matching: find.byKey(
                  const ValueKey<String>('app-row-content-opacity'),
                ),
              ),
            )
            .opacity;
        expect(opacityOf(ccloudRow), 1.0);
        expect(opacityOf(f2mRow), lessThan(1.0));
        expect(opacityOf(zarRow), lessThan(1.0));

        // Login button passes the exact providerId.
        await tester.tap(
          find.byKey(const ValueKey<String>('provider-login-film2media')),
        );
        await tester.pump();
        expect(loginIds, <String>['film2media']);
      },
    );

    testWidgets(
      'switching selection across idle, loading, ready, and failed keeps provider row order and idle/loading/ready heights invariant',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 800));
        final ids = <String>['ccloud', 'thirtynama', 'digimoviez'];
        final states = <String, UiProviderState>{
          for (final id in ids) id: UiProviderState.idle,
        };
        String? selectedId;
        UiStreamList streams = const UiStreamListNone();
        late StateSetter setHost;

        Widget buildHost() => StatefulBuilder(
          builder: (context, setState) {
            setHost = setState;
            return tvHost(
              providers: <UiProviderOption>[
                for (final id in ids)
                  UiProviderOption(
                    id: id,
                    name: id,
                    state: states[id]!,
                    message: states[id] == UiProviderState.failed
                        ? 'Timed out'
                        : null,
                  ),
              ],
              selectedProviderId: selectedId,
              streams: streams,
            );
          },
        );

        await tester.pumpWidget(buildHost());
        await tester.pumpAndSettle();

        List<String> rowOrder() {
          final items = <(double, String)>[
            for (final id in ids)
              (
                tester
                    .getTopLeft(find.byKey(ValueKey<String>('provider-row-$id')))
                    .dy,
                id,
              ),
          ]..sort((a, b) => a.$1.compareTo(b.$1));
          return <String>[for (final item in items) item.$2];
        }

        final initialRects = <String, Rect>{
          for (final id in ids)
            id: tester.getRect(find.byKey(ValueKey<String>('provider-row-$id'))),
        };
        expect(rowOrder(), ids);

        // Switch ccloud -> loading -> ready
        setHost(() {
          selectedId = 'ccloud';
          states['ccloud'] = UiProviderState.loading;
          streams = const UiStreamListLoading();
        });
        await tester.pump(const Duration(milliseconds: 50));
        expect(rowOrder(), ids);
        for (final id in ids) {
          expect(
            tester.getRect(find.byKey(ValueKey<String>('provider-row-$id'))),
            initialRects[id],
          );
        }

        setHost(() {
          states['ccloud'] = UiProviderState.ready;
          streams = UiStreamListReady(_streams);
        });
        await tester.pumpAndSettle();
        expect(rowOrder(), ids);
        for (final id in ids) {
          expect(
            tester.getRect(find.byKey(ValueKey<String>('provider-row-$id'))),
            initialRects[id],
          );
        }

        // Switch to thirtynama -> loading -> failed, then back to ccloud
        setHost(() {
          selectedId = 'thirtynama';
          states['thirtynama'] = UiProviderState.loading;
          streams = const UiStreamListLoading();
        });
        await tester.pump(const Duration(milliseconds: 50));
        expect(rowOrder(), ids);

        setHost(() {
          states['thirtynama'] = UiProviderState.failed;
          streams = const UiStreamListFailed('Timed out');
        });
        await tester.pumpAndSettle();
        expect(rowOrder(), ids);

        setHost(() {
          selectedId = 'digimoviez';
          states['digimoviez'] = UiProviderState.ready;
          streams = UiStreamListReady(_streams);
        });
        await tester.pumpAndSettle();
        expect(rowOrder(), ids);
        expect(
          tester.getSize(
            find.byKey(const ValueKey<String>('provider-row-digimoviez')),
          ),
          initialRects['digimoviez']!.size,
        );
      },
    );
  });

  group('responsive layout, 2-row badges, and RTL back button', () {
    testWidgets(
      'many stream badges wrap to 2 readable rows without changing row height',
      (tester) async {
        await setLogicalSize(tester, const Size(800, 600));
        final manyBadges = SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse(
            'https://cdn.example/Film.2160p.HDR10%2B.DoVi.10bit.x265.Atmos.7.1.Farsi.Dubbed-CtrlHD.mkv',
          ),
          expectedBytes: 24500000000,
        );
        final fewBadges = SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('https://cdn.example/Film.1080p.x264-CtrlHD.mkv'),
          expectedBytes: 2400000000,
        );
        await tester.pumpWidget(
          await _wrapped(
            tester,
            _app(
              selectedProviderId: 'thirtynama',
              streams: UiStreamListReady([manyBadges, fewBadges]),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final rowMany = find.byKey(const ValueKey<String>('stream-row-0'));
        final rowFew = find.byKey(const ValueKey<String>('stream-row-1'));
        expect(tester.getSize(rowMany).height, tester.getSize(rowFew).height);

        // No FittedBox shrinking on stream badges.
        expect(
          find.descendant(of: rowMany, matching: find.byType(FittedBox)),
          findsNothing,
        );

        // Confirm badges remain at a readable font size and wrap into 2 rows.
        final firstBadgeText = tester.widget<Text>(
          find.descendant(of: rowMany, matching: find.text('4K')),
        );
        expect(firstBadgeText.style!.fontSize, greaterThanOrEqualTo(11));

        final badgeCentersY = <double>{
          for (final label in [
            '4K',
            'HDR10+',
            'DV',
            '10-bit',
            'H.265',
            'Atmos',
            '7.1',
            'Dubbed',
          ])
            (tester
                        .getCenter(
                          find.descendant(
                            of: rowMany,
                            matching: find.text(label),
                          ),
                        )
                        .dy *
                    2)
                .round() /
            2,
        };
        expect(badgeCentersY.length, 2);
      },
    );

    testWidgets(
      'shrinking window narrows providers pane relative to streams pane',
      (tester) async {
        Future<(double providers, double streams)> measure(Size size) async {
          await setLogicalSize(tester, size);
          await tester.pumpWidget(
            await _wrapped(
              tester,
              _app(
                selectedProviderId: 'thirtynama',
                streams: UiStreamListReady(_streams),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          return (
            tester
                .getSize(
                  find.byKey(const ValueKey<String>('play-source-providers-pane')),
                )
                .width,
            tester
                .getSize(
                  find.byKey(const ValueKey<String>('play-source-streams-pane')),
                )
                .width,
          );
        }

        final (pWide, sWide) = await measure(const Size(1280, 800));
        final (pMed, sMed) = await measure(const Size(800, 600));

        expect(pMed, lessThan(pWide));
        expect(pMed, greaterThanOrEqualTo(220.0));
        expect(sMed, greaterThan(pMed));
        expect(pWide / (pWide + sWide), lessThan(0.5));
        expect(sMed / (pMed + sMed), greaterThan(0.5));
      },
    );

    testWidgets(
      'narrow 420x800 collapses side-by-side panes and back returns to providers',
      (tester) async {
        var backCalls = 0;
        await setLogicalSize(tester, const Size(1280, 800));
        await tester.pumpWidget(
          await _wrapped(
            tester,
            _app(
              selectedProviderId: 'thirtynama',
              streams: UiStreamListReady(_streams),
              onBack: () => backCalls++,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('play-source-providers')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('play-source-streams')),
          findsOneWidget,
        );

        // Shrink dynamically to phone width: selected provider's streams stay shown,
        // side-by-side providers pane disappears.
        await setLogicalSize(tester, const Size(420, 800));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          find.byKey(const ValueKey<String>('play-source-providers')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey<String>('play-source-streams')),
          findsOneWidget,
        );
        final topBack = find.byKey(const ValueKey<String>('top-back'));
        expect(topBack, findsOneWidget);

        // Tapping Back in narrow streams view returns to providers without leaving page.
        await tester.tap(topBack);
        await tester.pumpAndSettle();
        expect(backCalls, 0);
        expect(
          find.byKey(const ValueKey<String>('play-source-providers')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('play-source-streams')),
          findsNothing,
        );

        // Expanding back above breakpoint restores side-by-side layout.
        await setLogicalSize(tester, const Size(1280, 800));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey<String>('play-source-providers')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('play-source-streams')),
          findsOneWidget,
        );

        // Tapping Back in wide split view leaves the page via onBack.
        await tester.tap(find.byKey(const ValueKey<String>('top-back')));
        await tester.pumpAndSettle();
        expect(backCalls, 1);
      },
    );

    for (final (label, size) in const [
      ('desktop split', Size(1280, 800)),
      ('narrow phone videos', Size(420, 800)),
    ]) {
      testWidgets(
        'RTL / Farsi places back button on the right ($label)',
        (tester) async {
          await setLogicalSize(tester, size);
          await tester.pumpWidget(
            await _wrapped(
              tester,
              MaterialApp(
                locale: const Locale('fa'),
                localizationsDelegates: const [AppStrings.delegate],
                debugShowCheckedModeBanner: false,
                theme: ThemeData.dark().copyWith(
                  extensions: <ThemeExtension<dynamic>>[
                    RivuletTokens.dark(tv: false),
                  ],
                ),
                home: Directionality(
                  textDirection: TextDirection.rtl,
                  child: PlaySourceScreen(
                    title: 'اپیزود ۱',
                    subtitle: 'فصل ۱',
                    providers: _providers,
                    selectedProviderId: 'thirtynama',
                    streams: UiStreamListReady(_streams),
                    onProviderSelected: (_) {},
                    onStreamSelected: (_) {},
                    onBack: () {},
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          final backRect = tester.getRect(
            find.byKey(const ValueKey<String>('top-back')),
          );
          expect(backRect.center.dx, greaterThan(size.width / 2));
        },
      );
    }

    for (final size in const [Size(720, 600), Size(800, 600)]) {
      testWidgets(
        'narrow desktop ${size.width.toInt()}x${size.height.toInt()} keeps provider names on a single line',
        (tester) async {
          await setLogicalSize(tester, size);
          const providers = <UiProviderOption>[
            UiProviderOption(
              id: 'thirtynama',
              name: '30nama',
              state: UiProviderState.ready,
            ),
            UiProviderOption(
              id: 'film2media',
              name: 'Film2Media',
              state: UiProviderState.failed,
              needsLogin: true,
              unreachable: true,
            ),
            UiProviderOption(
              id: 'digimoviez',
              name: 'DigiMoviez',
              state: UiProviderState.failed,
              unreachable: true,
            ),
          ];
          await tester.pumpWidget(
            await _wrapped(
              tester,
              MaterialApp(
                localizationsDelegates: const [AppStrings.delegate],
                debugShowCheckedModeBanner: false,
                theme: ThemeData.dark().copyWith(
                  extensions: <ThemeExtension<dynamic>>[
                    RivuletTokens.dark(tv: false),
                  ],
                ),
                home: PlaySourceScreen(
                  title: 'Inception',
                  subtitle: '2010 · Movie',
                  providers: providers,
                  selectedProviderId: 'thirtynama',
                  streams: UiStreamListReady(_streams),
                  onProviderSelected: (_) {},
                  onStreamSelected: (_) {},
                  onBack: () {},
                  onLogin: () {},
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          final paneFinder = find.byKey(
            const ValueKey<String>('play-source-providers-pane'),
          );
          final paneWidth = tester.getSize(paneFinder).width;
          expect(paneWidth, greaterThanOrEqualTo(220.0));
          for (final name in const ['30nama', 'Film2Media', 'DigiMoviez']) {
            final textFinder = find.descendant(
              of: paneFinder,
              matching: find.text(name),
            );
            expect(textFinder, findsOneWidget);
            final textWidget = tester.widget<Text>(textFinder);
            expect(textWidget.maxLines, 1);
            expect(textWidget.overflow, TextOverflow.ellipsis);
            final rect = tester.getRect(textFinder);
            expect(
              rect.height,
              lessThan(32.0),
              reason: '$name must render on a single line, got ${rect.height}',
            );
          }
        },
      );
    }

    testWidgets(
      'selected provider row has a distinct highlighted background fill and border',
      (tester) async {
        await setLogicalSize(tester, const Size(1280, 800));
        await tester.pumpWidget(
          await _wrapped(
            tester,
            _app(
              selectedProviderId: 'thirtynama',
              streams: UiStreamListReady(_streams),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final selectedRow = find.byKey(
          const ValueKey<String>('provider-row-thirtynama'),
        );
        final unselectedRow = find.byKey(
          const ValueKey<String>('provider-row-digimoviez'),
        );
        final selectedHighlight = find.descendant(
          of: selectedRow,
          matching: find.byKey(
            const ValueKey<String>('app-row-selected-highlight'),
          ),
        );
        final unselectedHighlight = find.descendant(
          of: unselectedRow,
          matching: find.byKey(
            const ValueKey<String>('app-row-selected-highlight'),
          ),
        );
        expect(selectedHighlight, findsOneWidget);
        expect(unselectedHighlight, findsNothing);

        final box = tester.widget<DecoratedBox>(selectedHighlight);
        final decoration = box.decoration as BoxDecoration;
        expect(decoration.color, isNotNull);
        expect(decoration.color!.a, greaterThan(0));
        expect(decoration.border, isNotNull);
      },
    );
  });
}
