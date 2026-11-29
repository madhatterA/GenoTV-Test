import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/src/player/stats/player_stats.dart';
import 'package:ui/src/player/stats/stats_popover.dart';
import 'package:ui/ui.dart';

void main() {
  testWidgets('844x390: a short Info sheet scrolls and Advanced stays reachable', (tester) async {
    tester.view.physicalSize = const Size(844, 390);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final stats = PlayerStatsController(
      PlayerStatsSource(
        kind: SourceKind.torrentMagnet,
        uri: Uri.parse('magnet:?xt=urn:btih:abc'),
        readTransport: () async => const TransportStats(
          downloadBytesPerSecond: 1e6,
          downloadedBytes: 1024,
          totalBytes: 4096,
          connections: 2,
          torrent: TorrentStats(
            seeds: 3,
            peers: 4,
            uploadBytesPerSecond: 10,
            piecesHave: 1,
            piecesTotal: 4,
            pieceSize: 1024,
            availability: 1.0,
            infoHash: 'abc',
          ),
        ),
      ),
    );
    addTearDown(stats.dispose);
    var advanced = 0;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomRight,
            // The room a landscape phone leaves above the rail.
            child: SizedBox(
              width: 320,
              height: 110,
              child: StatsPopover(controller: stats, onAdvanced: () => advanced++),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull, reason: 'no overflow');
    final advancedButton = find.byKey(const ValueKey('stats-advanced'));
    expect(advancedButton, findsOneWidget);
    expect(tester.getRect(advancedButton).bottom, lessThanOrEqualTo(390));
    await tester.tap(advancedButton);
    expect(advanced, 1);
    // rows beyond the visible height are reachable by scrolling
    await tester.drag(find.byKey(const ValueKey('stats-popover-scroll')), const Offset(0, -300));
    await tester.pump();
    expect(find.byKey(const ValueKey('stats-popover-Peers connected')), findsOneWidget);
  });

  testWidgets('Keep downloading shows for a kept-able stream, calls back, and shows why it could not', (tester) async {
    tester.view.physicalSize = const Size(844, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final stats = PlayerStatsController(
      PlayerStatsSource(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('http://x/a.mkv'),
      ),
    );
    addTearDown(stats.dispose);
    var calls = 0;
    Widget popover({Future<String?> Function()? keep}) => MaterialApp(
      localizationsDelegates: const [AppStrings.delegate],
      theme: AppTheme.dark(tv: false),
      home: Scaffold(
        body: SizedBox(
          width: 320,
          height: 400,
          child: StatsPopover(controller: stats, onAdvanced: () {}, onKeepDownloading: keep),
        ),
      ),
    );
    await tester.pumpWidget(popover());
    expect(find.byKey(const ValueKey('stats-keep-downloading')), findsNothing);
    await tester.pumpWidget(
      popover(keep: () async {
        calls++;
        return 'too big';
      }),
    );
    await tester.tap(find.byKey(const ValueKey('stats-keep-downloading')));
    await tester.pump();
    expect(calls, 1);
    expect(find.text('too big'), findsOneWidget);
  });
}
