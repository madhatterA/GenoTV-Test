import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/fixture_artwork.dart';
import 'support/state_screen_registry.dart';
import 'support/surface_size.dart';

// Part 07 p11: desktop shortcuts, shortcut sheet, scrollbars, narrow/ultra-wide.

const _ids = ['home', 'search', 'settings'];
int _homeBuilds = 0;
double _homeWidth = 0;

AppDestination _dest(String id) => AppDestination(
  id: id,
  label: id,
  icon: Icons.home_filled,
  builder: (ctx) {
    if (id == 'home') {
      _homeBuilds++;
      _homeWidth = MediaQuery.sizeOf(ctx).width;
    }
    return Scaffold(
      body: Padding(
        padding: const EdgeInsets.only(top: 100, left: 40),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ElevatedButton(
              key: ValueKey<String>('page-$id'),
              autofocus: true,
              onPressed: () {},
              child: Text('page-$id'),
            ),
            SizedBox(
              width: 200,
              child: TextField(key: ValueKey<String>('field-$id')),
            ),
            Expanded(
              child: ListView(
                children: [for (var i = 0; i < 60; i++) Text('row $i')],
              ),
            ),
          ],
        ),
      ),
    );
  },
);

Future<void> _pump(
  WidgetTester tester,
  Size size, {
  PlatformCapabilities caps = const PlatformCapabilities(),
}) async {
  await setLogicalSize(tester, size);
  _homeBuilds = 0;
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppStrings.localizationsDelegates,
      supportedLocales: AppStrings.supportedLocales,
      theme: AppTheme.dark(tv: caps.isTv),
      home: AdaptiveBehavior(
        capabilities: caps,
        child: AppShell(
          activeId: 'home',
          destinations: [for (final id in _ids) _dest(id)],
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _chord(
  WidgetTester tester,
  LogicalKeyboardKey modifier,
  LogicalKeyboardKey key,
) async {
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(modifier);
  await tester.pumpAndSettle();
}

void _platform(TargetPlatform p) => debugDefaultTargetPlatformOverride = p;

/// A test that runs under a fake OS and always restores it.
void _osTest(
  String name,
  TargetPlatform platform,
  Future<void> Function(WidgetTester) body,
) => testWidgets(name, (tester) async {
  _platform(platform);
  try {
    await body(tester);
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
});

final _shortcutSheet = find.byKey(const ValueKey<String>('shortcut-sheet'));

void main() {
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('flutter/menu'),
          (_) async => null,
        );
  });

  for (final (platform, modifier) in [
    (TargetPlatform.macOS, LogicalKeyboardKey.metaLeft),
    (TargetPlatform.windows, LogicalKeyboardKey.controlLeft),
  ]) {
    _osTest('$platform: Search, Settings, Refresh shortcuts', platform, (
      tester,
    ) async {
      await _pump(tester, const Size(1280, 800));
      await _chord(tester, modifier, LogicalKeyboardKey.keyF);
      expect(find.byKey(const ValueKey('page-search')), findsOneWidget);
      await _chord(tester, modifier, LogicalKeyboardKey.comma);
      expect(find.byKey(const ValueKey('page-settings')), findsOneWidget);
      // The other OS's modifier does nothing.
      final other = platform == TargetPlatform.macOS
          ? LogicalKeyboardKey.controlLeft
          : LogicalKeyboardKey.metaLeft;
      await _chord(tester, other, LogicalKeyboardKey.keyF);
      expect(find.byKey(const ValueKey('page-search')), findsNothing);
      await _chord(tester, modifier, LogicalKeyboardKey.keyF);
      await _chord(tester, modifier, LogicalKeyboardKey.keyR);
      expect(find.byKey(const ValueKey('page-search')), findsOneWidget);
      await _chord(tester, modifier, LogicalKeyboardKey.comma);
      expect(find.byKey(const ValueKey('page-settings')), findsOneWidget);
    });
  }

  _osTest(
    'slash opens Search, Cmd+R rebuilds the current page',
    TargetPlatform.windows,
    (tester) async {
      await _pump(tester, const Size(1280, 800));
      final before = _homeBuilds;
      await _chord(
        tester,
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.keyR,
      );
      expect(_homeBuilds, greaterThan(before));
      await tester.sendKeyEvent(LogicalKeyboardKey.slash, character: '/');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('page-search')), findsOneWidget);
    },
  );

  _osTest(
    '? opens the shortcut sheet with app and player shortcuts',
    TargetPlatform.windows,
    (tester) async {
      await _pump(tester, const Size(1280, 800));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.slash, character: '?');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(_shortcutSheet, findsOneWidget);
      for (final text in [
        'Keyboard shortcuts',
        'Ctrl F  /  /',
        'Ctrl ,',
        'Ctrl R',
        'Go back',
        'Open the menu',
        'Show this list',
        'Play or pause',
        'Skip 10 seconds back or forward',
        'Volume up or down',
        'Mute or unmute',
        'Full screen',
        'Subtitles on or off',
        'Jump back or forward',
        'Playback stats',
      ]) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(_shortcutSheet, findsNothing);
    },
  );

  _osTest(
    'nothing fires while a text field has focus',
    TargetPlatform.windows,
    (tester) async {
      await _pump(tester, const Size(1280, 800));
      await tester.tap(find.byKey(const ValueKey('field-home')));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.slash, character: '/');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.slash, character: '?');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await _chord(
        tester,
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.keyF,
      );
      await _chord(
        tester,
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.comma,
      );
      expect(find.byKey(const ValueKey('page-home')), findsOneWidget);
      expect(_shortcutSheet, findsNothing);
    },
  );

  _osTest('scrollbar on desktop, none on phone or TV', TargetPlatform.windows, (
    tester,
  ) async {
    await _pump(tester, const Size(1280, 800));
    expect(find.byType(Scrollbar), findsWidgets);
    _platform(TargetPlatform.android);
    await _pump(
      tester,
      const Size(400, 800),
      caps: const PlatformCapabilities.touch(),
    );
    expect(find.byType(Scrollbar), findsNothing);
    await _pump(
      tester,
      const Size(960, 540),
      caps: const PlatformCapabilities.directionalPad(),
    );
    expect(find.byType(Scrollbar), findsNothing);
  });

  _osTest(
    '2560 wide: content capped at 1800 and centred',
    TargetPlatform.windows,
    (tester) async {
      await _pump(tester, const Size(2560, 1000));
      expect(_homeWidth, RivuletSpacing.contentMaxWidth);
      final left =
          RivuletSpacing.sidebarWidth +
          (2560 -
                  RivuletSpacing.sidebarWidth -
                  RivuletSpacing.contentMaxWidth) /
              2;
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('page-home'))).dx,
        left + 40,
      );
      await _pump(tester, const Size(1920, 1000));
      expect(_homeWidth, 1920 - RivuletSpacing.sidebarWidth);
    },
  );

  for (final id in ['home', 'movie_detail', 'play_source', 'settings_root']) {
    _osTest('800x560: $id has no overflow', TargetPlatform.macOS, (
      tester,
    ) async {
      await setLogicalSize(tester, const Size(800, 560));
      final artwork = await loadFixtureArtworkResolver(tester);
      final built = await p06MatrixFixtures[id]!();
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppStrings.localizationsDelegates,
          supportedLocales: AppStrings.supportedLocales,
          theme: AppTheme.dark(tv: false),
          home: AdaptiveBehavior(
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
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
      await built.dispose();
    });
  }
}
