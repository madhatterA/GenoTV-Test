import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/play_flow.dart';

class _Provider implements SourceProvider {
  _Provider(this.id, this.streams);
  @override
  final String id;
  final List<SourceSpec> streams;
  int resolves = 0;
  @override
  String get displayName => id;
  @override
  Future<MediaPage> browse(BrowseQuery query) async =>
      throw UnimplementedError();
  @override
  Future<MediaPage> search(String query, {int limit = 50}) async =>
      throw UnimplementedError();
  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async {
    resolves++;
    return streams;
  }

  @override
  Future<void> dispose() async {}
}

SourceSpec _spec(String name) => SourceSpec(
  kind: SourceKind.httpUrl,
  uri: Uri.parse('https://x.example/$name.mkv'),
  label: name,
  quality: '1080p',
);

Widget _flow(List<_Provider> providers, String? remembered) => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  theme: ThemeData.dark().copyWith(
    extensions: <ThemeExtension<dynamic>>[RivuletTokens.dark(tv: false)],
  ),
  home: PlayFlowRoute(
    media: const MediaItem(id: 'm', title: 'Movie', kind: MediaKind.movie),
    providers: [
      for (final p in providers)
        PlayProviderEntry(id: p.id, name: p.displayName, provider: p),
    ],
    initialProviderId: remembered,
    onStreamSelected: (_, _) {},
    onBack: () {},
    onPlayLink: (_) async => null,
    onLinkAccepted: () {},
    pickTorrent: null,
  ),
);

void main() {
  final key = find.byKey(const ValueKey<String>('stream-play-best'));

  testWidgets('remembered provider opens its streams; Other sources returns', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final a = _Provider('a', [_spec('a1')]);
    final b = _Provider('b', [_spec('b1')]);
    await tester.pumpWidget(_flow([a, b], 'b'));
    await tester.pumpAndSettle();
    expect(b.resolves, 1);
    expect(a.resolves, 0);
    expect(key, findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey<String>('stream-other-sources')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('provider-row-a')),
      findsOneWidget,
    );
    expect(key, findsNothing);
  });

  testWidgets('nothing remembered, or an unknown id, shows the provider list', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final a = _Provider('a', [_spec('a1')]);
    for (final remembered in <String?>[null, 'gone']) {
      await tester.pumpWidget(_flow([a], remembered));
      await tester.pumpAndSettle();
      expect(a.resolves, 0);
      expect(
        find.byKey(const ValueKey<String>('provider-row-a')),
        findsOneWidget,
      );
    }
  });
}
