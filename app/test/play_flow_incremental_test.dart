import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/play_flow.dart';

class _StubProvider implements SourceProvider {
  _StubProvider(this.id);
  @override
  final String id;
  @override
  String get displayName => id;
  @override
  Future<MediaPage> browse(BrowseQuery query) async =>
      MediaPage(items: const [], hasMore: false);
  @override
  Future<MediaPage> search(String query, {int limit = 50}) async =>
      MediaPage(items: const [], hasMore: false);
  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async => const [];
  @override
  Future<void> dispose() async {}
}

void main() {
  const media = MediaItem(
    id: 'tmdb:tv:107113:s1e1',
    title: 'Only Murders',
    kind: MediaKind.episode,
    seasonNumber: 1,
    episodeNumber: 1,
  );

  final hlsStream = SourceSpec(
    kind: SourceKind.hlsUrl,
    uri: Uri.parse('https://cdn.example/master.m3u8'),
    quality: '1080p',
    label: 'HLS · Auto',
  );
  final downloadStream = SourceSpec(
    kind: SourceKind.httpUrl,
    uri: Uri.parse('https://cdn.example/episode.1080p.mkv'),
    quality: '1080p',
    label: '1080p WEB-DL',
    expectedBytes: 1200 * 1024 * 1024,
  );

  testWidgets(
    'fast partial HLS batch renders immediately before delayed download batch completes',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final log = MemoryLogger();
      final finishDownload = Completer<void>();
      final entry = PlayProviderEntry(
        id: 'thirtynama',
        name: '30nama',
        provider: _StubProvider('thirtynama'),
        resolveIncremental: (item, {onPartial, cancel}) async {
          onPartial?.call([hlsStream]);
          await finishDownload.future;
          onPartial?.call([downloadStream]);
          return [hlsStream, downloadStream];
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: PlayFlowRoute(
            media: media,
            providers: [entry],
            autoSelectFirstReady: true,
            logger: log,
            onStreamSelected: (_, _) {},
            onBack: () {},
            onPlayLink: (_) async => null,
            onLinkAccepted: () {},
            pickTorrent: null,
          ),
        ),
      );

      // Pump a single frame: HLS stream is already visible while download is still pending.
      await tester.pump();
      expect(find.byKey(const ValueKey<String>('stream-row-0')), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('play-source-loading-more')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey<String>('stream-row-1')), findsNothing);

      // Verify resolve_start telemetry was logged.
      expect(
        log.records.any(
          (r) =>
              r.scope.contains('sources') &&
              r.message.startsWith('resolve_start') &&
              (r.data as Map?)?['mediaId'] == media.id,
        ),
        isTrue,
      );

      // Now finish the delayed download branch: second stream appends and loading indicator clears.
      finishDownload.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('stream-row-0')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('stream-row-1')), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('play-source-loading-more')),
        findsNothing,
      );
    },
  );

  testWidgets(
    'stalled provider cancels RequestCancelToken on deadline expiry (default 12s ceiling)',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      // Confirm default ceiling is 12 seconds.
      final defaultWidget = PlayFlowRoute(
        media: media,
        providers: [
          PlayProviderEntry(
            id: 'digimoviez',
            name: 'DigiMoviez',
            provider: _StubProvider('digimoviez'),
          ),
        ],
        onStreamSelected: (_, _) {},
        onBack: () {},
        onPlayLink: (_) async => null,
        onLinkAccepted: () {},
        pickTorrent: null,
      );
      expect(defaultWidget.resolveTimeout, const Duration(seconds: 12));

      RequestCancelToken? observedToken;
      var cancelCalls = 0;
      final never = Completer<List<SourceSpec>>();
      final entry = PlayProviderEntry(
        id: 'digimoviez',
        name: 'DigiMoviez',
        provider: _StubProvider('digimoviez'),
        cancel: () => cancelCalls++,
        resolveIncremental: (item, {onPartial, cancel}) {
          observedToken = cancel;
          return never.future;
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: AppTheme.dark(tv: false),
          home: PlayFlowRoute(
            media: media,
            providers: [entry],
            autoSelectFirstReady: true,
            resolveTimeout: const Duration(milliseconds: 60),
            onStreamSelected: (_, _) {},
            onBack: () {},
            onPlayLink: (_) async => null,
            onLinkAccepted: () {},
            pickTorrent: null,
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pumpAndSettle();

      expect(observedToken, isNotNull);
      expect(observedToken!.isCancelled, isTrue);
      expect(cancelCalls, 1);
      expect(
        find.byKey(const ValueKey<String>('play-source-failed')),
        findsOneWidget,
      );
    },
  );
}
