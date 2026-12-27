import 'dart:async';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/play_flow.dart';
import 'package:video_player/source_prefetch.dart';

class _AuthProvider implements SourceProvider {
  _AuthProvider([
    this.failure = const ContentSourceFailure.authRequired(
      'This source needs an active subscription.',
    ),
  ]);

  final ProviderFailure failure;

  @override
  String get id => 'digimoviez';
  @override
  String get displayName => 'DigiMoviez';
  @override
  Future<MediaPage> browse(BrowseQuery query) async =>
      throw UnimplementedError();
  @override
  Future<MediaPage> search(String query, {int limit = 50}) async =>
      throw UnimplementedError();
  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async => throw failure;
  @override
  Future<void> dispose() async {}
}

class _ScriptedProvider implements SourceProvider {
  _ScriptedProvider(this.id, this._onResolve);

  @override
  final String id;
  final Future<List<SourceSpec>> Function() _onResolve;

  @override
  String get displayName => id;
  @override
  Future<MediaPage> browse(BrowseQuery query) async =>
      throw UnimplementedError();
  @override
  Future<MediaPage> search(String query, {int limit = 50}) async =>
      throw UnimplementedError();
  @override
  Future<List<SourceSpec>> resolve(MediaItem item) => _onResolve();
  @override
  Future<void> dispose() async {}
}

void main() {
  testWidgets('auth_required offers sign-in for a signed-out source', (
    tester,
  ) async {
    await _pumpPlayFlow(tester, const ContentSourceFailure.authRequired());
    expect(tester.takeException(), isNull);
    expect(find.text('Sign in to continue'), findsOneWidget);
  });

  testWidgets('subscription_required does not offer sign-in again', (
    tester,
  ) async {
    await _pumpPlayFlow(
      tester,
      const ContentSourceFailure.subscriptionRequired(),
    );
    expect(tester.takeException(), isNull);
    expect(
      find.text('DigiMoviez needs an active subscription.'),
      findsOneWidget,
    );
    expect(find.text('Sign in to continue'), findsNothing);
  });

  testWidgets('TV Right reaches Login in failed panel and Left returns to signed-out provider', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var loginOpened = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: ThemeData.dark().copyWith(
          extensions: <ThemeExtension<dynamic>>[RivuletTokens.dark(tv: true)],
        ),
        home: AdaptiveBehavior(
          capabilities: const PlatformCapabilities.directionalPad(),
          child: PlayFlowRoute(
            media: const MediaItem(
              id: 'm',
              title: 'Movie',
              kind: MediaKind.movie,
            ),
            providers: [
              PlayProviderEntry(
                id: 'digimoviez',
                name: 'DigiMoviez',
                provider: _AuthProvider(
                  const ContentSourceFailure.authRequired(),
                ),
              ),
            ],
            onStreamSelected: (_, _) {},
            onBack: () {},
            onLogin: () async => loginOpened++,
            onPlayLink: (_) async => null,
            onLinkAccepted: () {},
            pickTorrent: null,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('provider-row-digimoviez')),
    );
    await tester.pumpAndSettle();

    // Left returns to the signed-out provider row.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    final rowFocus = tester
        .widget<Focus>(
          find
              .descendant(
                of: find.byKey(
                  const ValueKey<String>('provider-row-digimoviez'),
                ),
                matching: find.byType(Focus),
              )
              .first,
        )
        .focusNode;
    expect(FocusManager.instance.primaryFocus, rowFocus);

    // 1st Right reaches the trailing Login BuyButton; 2nd Right reaches ErrorView Login.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(loginOpened, 1);
  });

  testWidgets(
    'clicking and switching providers never reorders rows across loading, ready, empty, failed, auth_required, and latency updates',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      const media = MediaItem(id: 'm', title: 'Movie', kind: MediaKind.movie);
      final tracker = ProviderLatencyTracker();
      tracker.record('alpha', const Duration(milliseconds: 200), fromCache: false);
      tracker.record('beta', const Duration(milliseconds: 500), fromCache: false);
      tracker.record('gamma', const Duration(milliseconds: 900), fromCache: false);

      final alphaGate = Completer<List<SourceSpec>>();
      final betaGate = Completer<List<SourceSpec>>();
      final gammaGate = Completer<List<SourceSpec>>();
      final deltaGate = Completer<List<SourceSpec>>();

      final entries = <PlayProviderEntry>[
        PlayProviderEntry(
          id: 'gamma',
          name: 'Gamma',
          provider: _ScriptedProvider('gamma', () => gammaGate.future),
        ),
        PlayProviderEntry(
          id: 'signedout',
          name: 'SignedOut',
          signedIn: () => false,
          provider: _ScriptedProvider(
            'signedout',
            () async => throw const ContentSourceFailure.authRequired(),
          ),
        ),
        PlayProviderEntry(
          id: 'alpha',
          name: 'Alpha',
          provider: _ScriptedProvider('alpha', () => alphaGate.future),
        ),
        PlayProviderEntry(
          id: 'beta',
          name: 'Beta',
          provider: _ScriptedProvider('beta', () => betaGate.future),
        ),
        PlayProviderEntry(
          id: 'delta',
          name: 'Delta',
          provider: _ScriptedProvider('delta', () => deltaGate.future),
        ),
      ];
      final prefetch = SourcePrefetch(media, entries);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: ThemeData.dark().copyWith(
            extensions: <ThemeExtension<dynamic>>[RivuletTokens.dark(tv: false)],
          ),
          home: PlayFlowRoute(
            media: media,
            providers: entries,
            latencyTracker: tracker,
            prefetch: prefetch,
            onStreamSelected: (_, _) {},
            onBack: () {},
            onLogin: () async {},
            onPlayLink: (_) async => null,
            onLinkAccepted: () {},
            pickTorrent: null,
          ),
        ),
      );
      await tester.pump();

      const expectedIds = <String>['alpha', 'beta', 'gamma', 'delta', 'signedout'];
      List<String> currentOrder() {
        final positioned = <(double, String)>[
          for (final id in expectedIds)
            (
              tester
                  .getTopLeft(find.byKey(ValueKey<String>('provider-row-$id')))
                  .dy,
              id,
            ),
        ]..sort((a, b) => a.$1.compareTo(b.$1));
        return <String>[for (final entry in positioned) entry.$2];
      }

      Map<String, double> currentPositions() => <String, double>{
        for (final id in expectedIds)
          id: tester
              .getTopLeft(find.byKey(ValueKey<String>('provider-row-$id')))
              .dy,
      };

      // Known signed-out provider starts at the bottom once on open; known
      // latency ranks alpha -> beta -> gamma -> delta (no latency yet).
      expect(currentOrder(), expectedIds);
      final initialPositions = currentPositions();

      // Prefetch completes with mixed outcomes (ready, empty, auth_required).
      gammaGate.complete(<SourceSpec>[
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('https://gamma.example/movie.mkv'),
          label: 'Gamma 1080p',
          quality: '1080p',
        ),
      ]);
      await tester.pump();
      expect(currentOrder(), expectedIds);
      expect(currentPositions(), initialPositions);

      betaGate.complete(const <SourceSpec>[]);
      await tester.pump();
      expect(currentOrder(), expectedIds);
      expect(currentPositions(), initialPositions);

      alphaGate.completeError(const ContentSourceFailure.authRequired());
      await tester.pump();
      expect(currentOrder(), expectedIds);

      deltaGate.completeError(UnexpectedFailure(cause: 'Timed out'));
      await tester.pumpAndSettle();
      expect(currentOrder(), expectedIds);

      // Now manually click/switch between providers and record inverted latency.
      tracker.record('gamma', const Duration(milliseconds: 50), fromCache: false);
      for (final id in const <String>['gamma', 'alpha', 'beta', 'delta', 'signedout', 'gamma']) {
        await tester.tap(find.byKey(ValueKey<String>('provider-row-$id')));
        await tester.pump();
        expect(currentOrder(), expectedIds, reason: 'while loading $id');
        await tester.pumpAndSettle();
        expect(currentOrder(), expectedIds, reason: 'after settling $id');
      }
    },
  );
}

Future<void> _pumpPlayFlow(WidgetTester tester, ProviderFailure failure) async {
  tester.view.physicalSize = const Size(400, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: const [AppStrings.delegate],
      theme: ThemeData.dark().copyWith(
        extensions: <ThemeExtension<dynamic>>[RivuletTokens.dark(tv: false)],
      ),
      home: PlayFlowRoute(
        media: const MediaItem(id: 'm', title: 'Movie', kind: MediaKind.movie),
        providers: [
          PlayProviderEntry(
            id: 'digimoviez',
            name: 'DigiMoviez',
            provider: _AuthProvider(failure),
          ),
        ],
        onStreamSelected: (_, _) {},
        onBack: () {},
        onLogin: () async {},
        onPlayLink: (_) async => null,
        onLinkAccepted: () {},
        pickTorrent: null,
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey<String>('provider-row-digimoviez')));
  await tester.pumpAndSettle();
}
