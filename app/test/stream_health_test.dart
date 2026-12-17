import 'dart:async';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/play_flow.dart';
import 'package:video_player/source_cache.dart';
import 'package:video_player/stream_health.dart';
import 'package:core/core.dart';

SourceSpec _spec(String name, {SourceKind kind = SourceKind.httpUrl}) => SourceSpec(
  kind: kind,
  uri: Uri.parse('https://x.example/$name.mkv'),
  label: name,
  quality: '1080p',
);

class _Provider implements SourceProvider {
  _Provider(this.id, this.resolveWith);
  @override
  final String id;
  final Future<List<SourceSpec>> Function() resolveWith;
  @override
  String get displayName => id;
  @override
  Future<MediaPage> browse(BrowseQuery query) async => throw UnimplementedError();
  @override
  Future<MediaPage> search(String query, {int limit = 50}) async => throw UnimplementedError();
  @override
  Future<List<SourceSpec>> resolve(MediaItem item) => resolveWith();
  @override
  Future<void> dispose() async {}
}

/// A few frames: the screen has looping animations, so pumpAndSettle never ends.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  test('10 links: never more than 3 checks at once, every link gets a mark', () async {
    var live = 0, peak = 0;
    final checker = StreamHealthChecker(
      concurrency: 3,
      check: (spec) async {
        live++;
        if (live > peak) peak = live;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        live--;
        return !spec.uri.path.contains('dead');
      },
    );
    final idle = Completer<void>();
    final c = StreamHealthChecker(concurrency: 3, check: checker.check, onIdle: idle.complete);
    c.add([for (var i = 0; i < 10; i++) _spec(i == 4 ? 'dead4' : 'ok$i')]);
    await idle.future;
    expect(peak, 3);
    expect(c.health, hasLength(10));
    expect(c.health['https://x.example/dead4.mkv'], StreamHealth.dead);
    expect(c.health.values.where((h) => h == StreamHealth.works), hasLength(9));
  });

  test('concurrency=1: one check at a time', () async {
    var live = 0, peak = 0;
    final idle = Completer<void>();
    final c = StreamHealthChecker(
      concurrency: 1,
      check: (spec) async {
        live++;
        if (live > peak) peak = live;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        live--;
        return true;
      },
      onIdle: idle.complete,
    );
    c.add([for (var i = 0; i < 6; i++) _spec('c$i')]);
    await idle.future;
    expect(peak, 1);
  });

  test('torrents are not checked; a link already seen is not checked twice; saved marks stay until the new answer', () async {
    final calls = <String>[];
    final gate = Completer<bool>();
    final c = StreamHealthChecker(
      concurrency: 3,
      check: (spec) {
        calls.add(spec.uri.toString());
        return gate.future;
      },
    );
    c.seed({'https://x.example/a.mkv': StreamHealth.works});
    c.add([
      _spec('a'),
      _spec('a'),
      SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse('magnet:?xt=urn:btih:1')),
    ]);
    expect(calls, ['https://x.example/a.mkv']);
    expect(c.health['https://x.example/a.mkv'], StreamHealth.works, reason: 'saved mark shows while re-checking');
    expect(c.health.length, 1);
    gate.complete(false);
    await Future<void>.delayed(Duration.zero);
    expect(c.health['https://x.example/a.mkv'], StreamHealth.dead);
  });

  test('a link check never goes to the proxy: a live HLS playlist is read direct, master then first quality', () async {
    HttpOverrides.global = null;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final hits = <String>[];
    final seenHeaders = <String?>[];
    server.listen((request) async {
      hits.add(request.uri.path);
      seenHeaders.add(request.headers.value('x-token'));
      final r = request.response;
      switch (request.uri.path) {
        case '/master.m3u8':
          r.write('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nq1/index.m3u8\n');
        case '/q1/index.m3u8':
          r.write('#EXTM3U\n#EXTINF:1,\nseg.ts\n');
        case '/block.m3u8':
          r.write('<html>blocked</html>');
        case '/badq.m3u8':
          r.write('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nmissing.m3u8\n');
        default:
          r.statusCode = 404;
      }
      await r.close();
    });
    SourceSpec hls(String p) => SourceSpec(
      kind: SourceKind.hlsUrl,
      uri: Uri.parse('http://127.0.0.1:${server.port}$p'),
      headers: const {'x-token': 't'},
    );
    expect(await checkStreamLink(hls('/master.m3u8')), isTrue);
    expect(hits, ['/master.m3u8', '/q1/index.m3u8']);
    expect(seenHeaders.every((h) => h == 't'), isTrue, reason: "the link's own headers");
    expect(await checkStreamLink(hls('/block.m3u8')), isFalse);
    expect(await checkStreamLink(hls('/badq.m3u8')), isFalse);
    expect(await checkStreamLink(hls('/nothing.m3u8')), isFalse);
  });

  test('saved marks: written beside the list, read back, the list keeps its age', () async {
    final dir = Directory.systemTemp.createTempSync('marks-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final cache = SourceCache(dir, MemoryLogger());
    const item = MediaItem(id: 'm', title: 'M', kind: MediaKind.movie);
    await cache.write('p', item, [_spec('a')]);
    final file = dir.listSync().whereType<File>().single;
    final old = DateTime.now().subtract(const Duration(hours: 5));
    file.setLastModifiedSync(old);
    await cache.writeHealth('p', item, {'https://x.example/a.mkv': 'works'});
    expect(await cache.readHealth('p', item), {'https://x.example/a.mkv': 'works'});
    expect((await cache.read('p', item))!.single.uri.path, '/a.mkv');
    expect(file.lastModifiedSync().difference(old).inSeconds.abs(), lessThan(2));
  });

  Widget flow(PlayProviderEntry entry, Future<bool> Function(SourceSpec) check, {
    Future<Map<String, String>> Function(String, MediaItem)? saved,
  }) => MaterialApp(
    localizationsDelegates: const [AppStrings.delegate],
    theme: ThemeData.dark().copyWith(
      extensions: <ThemeExtension<dynamic>>[RivuletTokens.dark(tv: false)],
    ),
    home: PlayFlowRoute(
      media: const MediaItem(id: 'm', title: 'Movie', kind: MediaKind.movie),
      providers: [entry],
      checkLink: check,
      savedHealth: saved,
      onStreamSelected: (_, _) {},
      onBack: () {},
      onPlayLink: (_) async => null,
      onLinkAccepted: () {},
      pickTorrent: null,
    ),
  );

  testWidgets('Playtorrio: checks start as sites answer (before the last one); marks show live; a dead link is marked; order unchanged', (tester) async {
    tester.view.physicalSize = const Size(600, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final arrivals = StreamController<SourceSpec>.broadcast();
    addTearDown(arrivals.close);
    final last = Completer<List<SourceSpec>>();
    final checked = <String>[];
    final gates = <String, Completer<bool>>{};
    final provider = _Provider('playtorrio_direct', () => last.future);
    await tester.pumpWidget(flow(
      PlayProviderEntry(
        id: 'playtorrio_direct',
        name: 'Playtorrio Direct',
        provider: provider,
        checkLinks: 3,
        arrivals: arrivals.stream,
      ),
      (spec) {
        checked.add(spec.uri.path);
        return (gates[spec.uri.path] = Completer<bool>()).future;
      },
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('provider-row-playtorrio_direct')));
    await tester.pump();
    await tester.pump();
    arrivals.add(_spec('one'));
    arrivals.add(_spec('two'));
    await tester.pump();
    expect(checked, ['/one.mkv', '/two.mkv'], reason: 'resolve has not finished yet');
    gates['/one.mkv']!.complete(true);
    gates['/two.mkv']!.complete(false);
    await tester.pump();
    last.complete([_spec('one'), _spec('two'), _spec('three')]);
    await settle(tester);
    expect(checked, ['/one.mkv', '/two.mkv', '/three.mkv'], reason: 'known links are not checked again');
    expect(find.byKey(const ValueKey<String>('stream-health-works')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('stream-health-dead')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('stream-health-checking')), findsOneWidget);
    expect(find.text('Not working'), findsOneWidget);
    gates['/three.mkv']!.complete(true);
    await settle(tester);
    expect(find.byKey(const ValueKey<String>('stream-health-works')), findsNWidgets(2));
    // The rows keep the list's order.
    final rows = [for (var i = 0; i < 3; i++) tester.getTopLeft(find.byKey(ValueKey<String>('stream-row-$i'))).dy];
    expect(rows, [...rows]..sort());
  });

  testWidgets('providers without checkLinks start 0 checks', (tester) async {
    tester.view.physicalSize = const Size(600, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var checks = 0;
    await tester.pumpWidget(flow(
      PlayProviderEntry(
        id: 'unprobed',
        name: 'Unprobed',
        provider: _Provider('unprobed', () async => [_spec('a'), _spec('b')]),
      ),
      (spec) async {
        checks++;
        return true;
      },
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('provider-row-unprobed')));
    await tester.pumpAndSettle();
    expect(checks, 0);
    expect(find.byKey(const ValueKey<String>('stream-health-checking')), findsNothing);
  });

  testWidgets('sequential link check: checked one at a time; saved marks show at once and are re-checked', (tester) async {
    tester.view.physicalSize = const Size(600, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var live = 0, peak = 0;
    final gate = Completer<void>();
    await tester.pumpWidget(flow(
      PlayProviderEntry(
        id: 'probed',
        name: 'Probed',
        provider: _Provider('probed', () async => [_spec('a'), _spec('b'), _spec('c')]),
        checkLinks: 1,
      ),
      (spec) async {
        live++;
        if (live > peak) peak = live;
        await gate.future;
        live--;
        return true;
      },
      saved: (_, _) async => {'https://x.example/b.mkv': 'dead'},
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('provider-row-probed')));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('stream-health-dead')), findsOneWidget, reason: 'saved mark at once');
    gate.complete();
    await settle(tester);
    expect(peak, 1);
    expect(find.byKey(const ValueKey<String>('stream-health-works')), findsNWidgets(3));
  });
}
