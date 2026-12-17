import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/play_flow.dart';
import 'package:video_player/route_checker.dart';

class _Provider implements SourceProvider {
  _Provider(this.id);
  @override
  final String id;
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
    return [
      SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('https://x.example/$id.mkv'),
        label: id,
        quality: '1080p',
      ),
    ];
  }

  @override
  Future<void> dispose() async {}
}

RouteCheck _check(String target, String route) => RouteCheck(
  target: target,
  route: route,
  url: Uri.parse('https://$target/'),
  rule: (_) => true,
);

Widget _flow(
  List<PlayProviderEntry> entries, {
  Listenable? routes,
  bool autoSelectFirstReady = false,
}) =>
    MaterialApp(
      localizationsDelegates: const [AppStrings.delegate],
      theme: ThemeData.dark().copyWith(
        extensions: <ThemeExtension<dynamic>>[RivuletTokens.dark(tv: false)],
      ),
      home: PlayFlowRoute(
        media: const MediaItem(id: 'm', title: 'Movie', kind: MediaKind.movie),
        providers: entries,
        routes: routes,
        autoSelectFirstReady: autoSelectFirstReady,
        onStreamSelected: (_, _) {},
        onBack: () {},
        onPlayLink: (_) async => null,
        onLinkAccepted: () {},
        pickTorrent: null,
      ),
    );

void main() {
  late RouteTable table;
  late _Provider movie, webSource, torrents;
  late List<PlayProviderEntry> entries;
  const blocked = 'Not reachable from here';

  setUp(() {
    table = RouteTable()
      ..define('movie.example', ['direct', 'proxy'])
      ..define('c1.example', ['direct', 'proxy'])
      ..define('c2.example', ['direct', 'proxy']);
    movie = _Provider('movie');
    webSource = _Provider('web-source');
    torrents = _Provider('torrents');
    final webChecks = [_check('c1.example', 'direct'), _check('c2.example', 'direct')];
    // Source checks exist for web-source only: the other rows have no `reachable`.
    entries = [
      PlayProviderEntry(id: 'movie', name: 'movie', provider: movie),
      PlayProviderEntry(
        id: 'web-source',
        name: 'web-source',
        provider: webSource,
        reachable: () => providerReachable(table, webChecks),
      ),
      PlayProviderEntry(id: 'torrents', name: 'torrents', provider: torrents),
    ];
  });

  void block(String target) {
    table.record(target, 'direct', RouteResult.blocked);
    table.record(target, 'proxy', RouteResult.noAnswer);
  }

  Finder mark(String id) => find.descendant(
    of: find.byKey(ValueKey<String>('provider-row-$id')),
    matching: find.text(blocked),
  );

  void phone(WidgetTester tester) {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  testWidgets('provider with checks is marked when every host is blocked; the others never are', (
    tester,
  ) async {
    phone(tester);
    block('movie.example'); // no check feeds a mark for this row
    block('c1.example');
    block('c2.example');
    await tester.pumpWidget(_flow(entries));
    await tester.pumpAndSettle();
    expect(mark('web-source'), findsOneWidget);
    expect(mark('movie'), findsNothing);
    expect(mark('torrents'), findsNothing);
    expect(movie.resolves + webSource.resolves + torrents.resolves, 0);
  });

  testWidgets('provider stays unmarked while one of its roots answers', (tester) async {
    phone(tester);
    block('c1.example'); // c2 is untested
    await tester.pumpWidget(_flow(entries));
    await tester.pumpAndSettle();
    expect(mark('web-source'), findsNothing);
  });

  testWidgets('reachable providers stay idle until the user picks one', (tester) async {
    phone(tester);
    block('c1.example');
    block('c2.example');
    await tester.pumpWidget(_flow(entries));
    await tester.pumpAndSettle();
    expect((movie.resolves, webSource.resolves, torrents.resolves), (0, 0, 0));
    await tester.tap(find.byKey(const ValueKey<String>('provider-row-torrents')));
    await tester.pumpAndSettle();
    expect((movie.resolves, webSource.resolves, torrents.resolves), (0, 0, 1));
  });

  testWidgets('a mark appears while the sheet is open, when a check finishes', (
    tester,
  ) async {
    phone(tester);
    final changes = ValueNotifier<int>(0);
    addTearDown(changes.dispose);
    table.addListener(() => changes.value++);
    await tester.pumpWidget(_flow(entries, routes: changes));
    await tester.pumpAndSettle();
    expect(find.text(blocked), findsNothing);
    block('c1.example');
    block('c2.example');
    await tester.pumpAndSettle();
    expect(mark('web-source'), findsOneWidget);
  });

  testWidgets('autoSelectFirstReady prefers reachable provider ahead of unreachable one', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    block('c1.example');
    block('c2.example');
    // Put the unreachable provider first to prove sorting + auto-select skips it.
    final reordered = [entries[1], entries[2]];
    await tester.pumpWidget(_flow(reordered, autoSelectFirstReady: true));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey<String>('stream-row-0')), findsOneWidget);
    expect(torrents.resolves, 1);
    expect(webSource.resolves, 0);
    final torrentsY = tester
        .getTopLeft(find.byKey(const ValueKey<String>('provider-row-torrents')))
        .dy;
    final webY = tester
        .getTopLeft(
          find.byKey(const ValueKey<String>('provider-row-web-source')),
        )
        .dy;
    expect(torrentsY, lessThan(webY));
  });
}
