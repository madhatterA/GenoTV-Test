import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/play_flow.dart';

class _AuthProvider implements SourceProvider {
  @override
  String get id => 'auth-source';
  @override
  String get displayName => 'Auth Source';
  @override
  Future<MediaPage> browse(BrowseQuery query) async =>
      throw UnimplementedError();
  @override
  Future<MediaPage> search(String query, {int limit = 50}) async =>
      throw UnimplementedError();
  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async =>
      throw const ContentSourceFailure.authRequired(
        'This source needs an active subscription.',
      );
  @override
  Future<void> dispose() async {}
}

void main() {
  testWidgets('an auth_required answer from a provider is shown, not thrown', (
    tester,
  ) async {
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
          media: const MediaItem(
            id: 'm',
            title: 'Movie',
            kind: MediaKind.movie,
          ),
          providers: [
            PlayProviderEntry(
              id: 'auth-source',
              name: 'Auth Source',
              provider: _AuthProvider(),
            ),
          ],
          initialProviderId: null,
          onStreamSelected: (_, _) {},
          onBack: () {},
          onPlayLink: (_) async => null,
          onLinkAccepted: () {},
          pickTorrent: null,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
