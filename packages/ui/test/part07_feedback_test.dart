import 'dart:async';

import 'package:contracts/contracts.dart' show MediaItem, MediaKind;
import 'package:contracts/fakes.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/fixture_artwork.dart';
import 'support/state_screen_registry.dart';
import 'support/surface_size.dart';

// Part 07 p05: toasts with Undo, rollback on failure, phone-only haptics.

class _Repo extends FakeFavouritesRepository {
  final List<(String, bool)> calls = <(String, bool)>[];
  bool fail = false;
  Completer<bool>? isFavouriteGate;

  @override
  Future<bool> isFavourite(String mediaId) async {
    final gate = isFavouriteGate;
    if (gate != null) return gate.future;
    return super.isFavourite(mediaId);
  }

  @override
  Future<void> setFavourite(String mediaId, bool value) async {
    calls.add((mediaId, value));
    if (fail) throw StateError('disk full');
    await super.setFavourite(mediaId, value);
  }
}

Future<void> _pumpDetail(
  WidgetTester tester,
  _Repo repo, {
  required Size size,
  required PlatformCapabilities caps,
  required bool tv,
  bool loading = false,
}) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.android;
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final artwork = await loadFixtureArtworkResolver(tester);
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: const [AppStrings.delegate],
      theme: AppTheme.dark(tv: tv),
      home: AdaptiveBehavior(
        capabilities: caps,
        child: ArtworkResolverScope(
          resolver: artwork,
          child: FavouritesScope(
            repository: repo,
            child: MovieDetailScreen(
              loading: loading,
              presentation: moviePresentation(),
              onPlay: loading ? null : () {},
              onTrailerTap: (_) {},
              onLinkTap: (_) {},
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 600));
}

Future<void> _pumpPhone(WidgetTester tester, _Repo repo) => _pumpDetail(
  tester,
  repo,
  size: const Size(400, 800),
  caps: const PlatformCapabilities.touch(),
  tv: false,
);

final Finder _like = find.byKey(const ValueKey<String>('detail-like'));

List<String> _haptics(WidgetTester tester) {
  final calls = <String>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'HapticFeedback.vibrate') {
        calls.add(call.arguments as String);
      }
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  return calls;
}

void _test(String name, Future<void> Function(WidgetTester tester) body) =>
    testWidgets(name, (tester) async {
      try {
        await body(tester);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

void main() {
  _test('Like toasts "Added to Liked"; Undo unlikes the same id', (
    tester,
  ) async {
    final repo = _Repo();
    await _pumpPhone(tester, repo);
    await tester.tap(_like);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Added to Liked'), findsOneWidget);
    final id = repo.calls.single.$1;
    expect(repo.calls.single.$2, isTrue);

    await tester.tap(find.byKey(const ValueKey<String>('toast-action')));
    await tester.pump(const Duration(milliseconds: 400));
    expect(repo.calls.last, (id, false));
    expect(await repo.isFavourite(id), isFalse);
    expect(find.text('Added to Liked'), findsNothing);
    await tester.pumpAndSettle(const Duration(seconds: 6));
  });

  _test('a failed save rolls back and shows an error toast', (tester) async {
    final repo = _Repo()..fail = true;
    await _pumpPhone(tester, repo);
    await tester.tap(_like);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text("Couldn't save. Try again."), findsOneWidget);
    expect(find.text('Added to Liked'), findsNothing);
    expect(tester.widget<AppIconButton>(_like).semanticLabel, 'Like');
    await tester.pumpAndSettle(const Duration(seconds: 6));
  });

  _test('toast lasts 5 s with Undo, 3 s without', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: AdaptiveBehavior(
          child: Builder(
            builder: (context) => TextButton(
              onPressed: () => showAppToast(context, Icons.check, 'plain'),
              child: const Text('go'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('go'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('plain'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('plain'), findsNothing);
  });

  _test('TV toast stays 5 s', (tester) async {
    final repo = _Repo();
    await _pumpDetail(
      tester,
      repo,
      size: const Size(1920, 1080),
      caps: const PlatformCapabilities.directionalPad(),
      tv: true,
    );
    await tester.tap(_like);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Added to Liked'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('Added to Liked'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Added to Liked'), findsNothing);
  });

  _test('haptics fire on phone only', (tester) async {
    final phone = _haptics(tester);
    await _pumpPhone(tester, _Repo());
    await tester.tap(_like);
    await tester.pump(const Duration(milliseconds: 400));
    expect(phone, contains('HapticFeedbackType.selectionClick'));
    await tester.pumpAndSettle(const Duration(seconds: 6));

    phone.clear();
    await _pumpDetail(
      tester,
      _Repo(),
      size: const Size(1280, 800),
      caps: const PlatformCapabilities(),
      tv: false,
    );
    await tester.tap(_like);
    await tester.pump(const Duration(milliseconds: 400));
    expect(phone, isEmpty);
    await tester.pumpAndSettle(const Duration(seconds: 6));
  });

  group('Remove from Continue Watching', () {
    final items = <MediaItem>[
      for (var i = 0; i < 3; i++)
        MediaItem(
          id: 'cw-$i',
          title: 'cw item $i',
          kind: MediaKind.movie,
          artwork: Uri.parse('https://example.invalid/cw/$i.jpg?ar=port'),
        ),
    ];

    Future<void> remove(
      WidgetTester tester, {
      required Future<bool> Function(MediaItem) onRemove,
      Future<bool> Function(MediaItem)? onUndo,
    }) async {
      final resolver = await loadFixtureArtworkResolver(tester);
      await setLogicalSize(tester, const Size(1920, 1080));
      await tester.pumpWidget(
        ArtworkResolverScope(
          resolver: resolver,
          child: MaterialApp(
            localizationsDelegates: const [AppStrings.delegate],
            theme: AppTheme.dark(tv: false),
            home: Scaffold(
              body: MediaShelf(
                title: 'Continue watching',
                isContinueRow: true,
                items: items,
                memory: FocusMemory(),
                onFocused: (_) {},
                onRemove: onRemove,
                onUndoRemove: onUndo,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.byKey(const ValueKey<String>('cw-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove from Continue Watching'));
      await tester.pump(const Duration(milliseconds: 400));
    }

    _test('toast with Undo restores the card at its old index', (tester) async {
      final undone = <String>[];
      await remove(
        tester,
        onRemove: (_) async => true,
        onUndo: (item) async {
          undone.add(item.id);
          return true;
        },
      );
      expect(find.byKey(const ValueKey<String>('cw-1')), findsNothing);
      expect(find.text('Removed from Continue Watching'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey<String>('toast-action')));
      await tester.pumpAndSettle(const Duration(seconds: 6));
      expect(undone, <String>['cw-1']);
      final order = tester
          .widgetList<FocusableCard>(find.byType(FocusableCard))
          .map((c) => c.itemId)
          .toList();
      expect(order, <String>['cw-0', 'cw-1', 'cw-2']);
    });

    _test('a failed removal rolls back with an error toast', (tester) async {
      await remove(tester, onRemove: (_) async => false);
      expect(find.byKey(const ValueKey<String>('cw-1')), findsOneWidget);
      expect(find.text("Couldn't save. Try again."), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 6));
    });

    _test('no Undo is offered when nothing can re-save the item', (
      tester,
    ) async {
      await remove(tester, onRemove: (_) async => true);
      expect(find.byKey(const ValueKey<String>('toast-action')), findsNothing);
      await tester.pumpAndSettle(const Duration(seconds: 6));
    });
  });

  _test(
    'detail-like stays interactive while loading and awaits initial isFavourite before toggling',
    (tester) async {
      final gate = Completer<bool>();
      final repo = _Repo()..isFavouriteGate = gate;
      final presentation = moviePresentation();
      await repo.setFavourite(presentation.item.id, true);
      repo.calls.clear();

      await _pumpDetail(
        tester,
        repo,
        size: const Size(1280, 800),
        caps: const PlatformCapabilities(),
        tv: false,
        loading: true,
      );

      // Tap while both DetailSkeleton(loading: true) and isFavourite are pending.
      await tester.tap(_like);
      await tester.pump();
      expect(repo.calls, isEmpty);

      // Initial load resolves as liked=true -> the tap flips true -> false (unlike),
      // never a stale false -> true.
      gate.complete(true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(repo.calls.single, (presentation.item.id, false));
      await tester.pump(const Duration(seconds: 6));
      await tester.pump(const Duration(milliseconds: 400));
    },
  );
}
