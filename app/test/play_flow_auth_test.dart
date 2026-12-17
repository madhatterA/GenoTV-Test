import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/play_flow.dart';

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
