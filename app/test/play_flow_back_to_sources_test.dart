import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/play_flow.dart';

class _Provider implements SourceProvider {
  _Provider(this.id);
  @override
  final String id;
  int resolves = 0;
  @override
  String get displayName => id;
  @override
  Future<MediaPage> browse(BrowseQuery query) async => throw UnimplementedError();
  @override
  Future<MediaPage> search(String query, {int limit = 50}) async =>
      throw UnimplementedError();
  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async {
    resolves++;
    return [
      for (var i = 0; i < 3; i++)
        SourceSpec(
          kind: SourceKind.httpUrl,
          uri: Uri.parse('https://x.example/$i.mkv'),
          label: 'stream$i',
          quality: '1080p',
        ),
    ];
  }

  @override
  Future<void> dispose() async {}
}

void main() {
  testWidgets('pick a source, the player errors, Back returns to the loaded list', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final provider = _Provider('torrents');
    final navKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navKey,
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: Builder(
          builder: (context) => PlayFlowRoute(
            media: const MediaItem(id: 'm', title: 'Movie', kind: MediaKind.movie),
            providers: [PlayProviderEntry(id: 'torrents', name: 'torrents', provider: provider)],
            initialProviderId: 'torrents',
            // Same contract as the app: the player is pushed above the list, the list is not popped.
            onStreamSelected: (_, _) => Navigator.of(context).push<void>(
              MaterialPageRoute<void>(
                builder: (_) => const Scaffold(body: Text('player: unable to continue')),
              ),
            ),
            onBack: () {},
            onPlayLink: (_) async => null,
            onLinkAccepted: () {},
            pickTorrent: null,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final list = find.byKey(const ValueKey<String>('stream-play-best'));
    expect(list, findsOneWidget);
    await tester.tap(list);
    await tester.pumpAndSettle();
    expect(find.text('player: unable to continue'), findsOneWidget);

    await navKey.currentState!.maybePop(); // Back from the error
    await tester.pumpAndSettle();
    expect(find.text('player: unable to continue'), findsNothing);
    expect(list, findsOneWidget);
    expect(provider.resolves, 1, reason: 'the list was kept, not reloaded');
  });
}
