import 'dart:async';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/play_flow.dart';
import 'package:video_player/source_prefetch.dart';

class _Provider implements SourceProvider {
  _Provider(this.id, this.streams, {this.pending, this.error});
  @override
  final String id;
  final List<SourceSpec> streams;
  final Future<List<SourceSpec>>? pending;
  final Object? error;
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
    if (error != null) throw error!;
    return pending ?? Future.value(streams);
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

Widget _flow(
  List<_Provider> providers, {
  String? initialProviderId,
  bool autoSelectFirstReady = false,
  Duration resolveTimeout = const Duration(seconds: 15),
  SourcePrefetch? prefetch,
  List<PlayProviderEntry>? entries,
}) => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  theme: ThemeData.dark().copyWith(
    extensions: <ThemeExtension<dynamic>>[RivuletTokens.dark(tv: false)],
  ),
  home: PlayFlowRoute(
    media: const MediaItem(id: 'm', title: 'Movie', kind: MediaKind.movie),
    providers:
        entries ??
        [
          for (final p in providers)
            PlayProviderEntry(id: p.id, name: p.displayName, provider: p),
        ],
    initialProviderId: initialProviderId,
    autoSelectFirstReady: autoSelectFirstReady,
    resolveTimeout: resolveTimeout,
    prefetch: prefetch,
    onStreamSelected: (_, _) {},
    onBack: () {},
    onPlayLink: (_) async => null,
    onLinkAccepted: () {},
    pickTorrent: null,
  ),
);

void main() {
  testWidgets(
    'phone starts on sources and can switch while loading or after an error',
    (tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final waiting = Completer<List<SourceSpec>>();
      final failing = _Provider('a', [], pending: waiting.future);
      final working = _Provider('b', [_spec('b1')]);
      final rowA = find.byKey(const ValueKey<String>('provider-row-a'));
      final rowB = find.byKey(const ValueKey<String>('provider-row-b'));
      final other = find.byKey(const ValueKey<String>('stream-other-sources'));
      final best = find.byKey(const ValueKey<String>('stream-play-best'));

      await tester.pumpWidget(_flow([failing, working]));
      await tester.pumpAndSettle();
      expect((failing.resolves, working.resolves), (0, 0));
      expect(rowB, findsOneWidget);

      await tester.tap(rowA);
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('play-source-loading')),
        findsOneWidget,
      );
      await tester.tap(other);
      await tester.pumpAndSettle();
      expect(rowB, findsOneWidget);

      await tester.tap(rowA);
      await tester.pump();
      waiting.completeError(UnexpectedFailure(cause: 'IMDb did not match'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('play-source-failed')),
        findsOneWidget,
      );
      await tester.tap(other);
      await tester.pumpAndSettle();

      await tester.tap(rowB);
      await tester.pumpAndSettle();
      expect(best, findsOneWidget);
      await tester.tap(other);
      await tester.pumpAndSettle();
      expect(rowA, findsOneWidget);
      expect(best, findsNothing);
    },
  );

  testWidgets(
    'reopening with initialProviderId goes straight to the remembered provider streams (F4)',
    (tester) async {
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final signedOut = _Provider(
        'moviejavan',
        [],
        error: const ContentSourceFailure.authRequired(),
      );
      final torrents = _Provider('torrents', [_spec('t1'), _spec('t2')]);

      await tester.pumpWidget(
        _flow(
          [signedOut, torrents],
          initialProviderId: 'torrents',
          autoSelectFirstReady: true,
        ),
      );
      await tester.pumpAndSettle();

      // Lands straight on Torrents streams with "Other sources" available.
      expect(find.byKey(const ValueKey<String>('stream-row-0')), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('stream-other-sources')),
        findsOneWidget,
      );
      expect(torrents.resolves, 1);
      expect(signedOut.resolves, 0);

      // Tapping "Other sources" returns to the provider list without re-auto-selecting.
      await tester.tap(
        find.byKey(const ValueKey<String>('stream-other-sources')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('play-source-providers')),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'autoSelectFirstReady sorts ready/anonymous providers ahead of signed-out Persian providers (M4)',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const media = MediaItem(id: 'm', title: 'Movie', kind: MediaKind.movie);
      final moviejavan = _Provider(
        'moviejavan',
        [],
        error: const ContentSourceFailure.authRequired(),
      );
      final film2media = _Provider(
        'film2media',
        [],
        error: const ContentSourceFailure.authRequired(),
      );
      final torrents = _Provider('torrents', [_spec('yts-1080p')]);
      final entries = [
        PlayProviderEntry(
          id: 'moviejavan',
          name: 'MovieJavan',
          provider: moviejavan,
          signedIn: () => false,
        ),
        PlayProviderEntry(
          id: 'film2media',
          name: 'Film2Media',
          provider: film2media,
          signedIn: () => false,
        ),
        PlayProviderEntry(id: 'torrents', name: 'Torrents', provider: torrents),
      ];
      final prefetch = SourcePrefetch(media, entries);

      await tester.pumpWidget(
        _flow(
          [moviejavan, film2media, torrents],
          entries: entries,
          prefetch: prefetch,
          autoSelectFirstReady: true,
        ),
      );
      await tester.pumpAndSettle();

      // Settled straight onto Torrents stream-row-0 without stalling on login.
      expect(find.byKey(const ValueKey<String>('stream-row-0')), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('play-source-failed')),
        findsNothing,
      );

      // Torrents is sorted above signed-out Persian providers.
      final torrentsY = tester
          .getTopLeft(find.byKey(const ValueKey<String>('provider-row-torrents')))
          .dy;
      final moviejavanY = tester
          .getTopLeft(
            find.byKey(const ValueKey<String>('provider-row-moviejavan')),
          )
          .dy;
      expect(torrentsY, lessThan(moviejavanY));
    },
  );

  testWidgets(
    'remembered provider requiring login falls back to first usable provider',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final moviejavan = _Provider(
        'moviejavan',
        [],
        error: const ContentSourceFailure.authRequired(),
      );
      final torrents = _Provider('torrents', [_spec('fallback-1080p')]);

      await tester.pumpWidget(
        _flow(
          [moviejavan, torrents],
          initialProviderId: 'moviejavan',
          autoSelectFirstReady: true,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey<String>('stream-row-0')), findsOneWidget);
      expect(torrents.resolves, 1);
    },
  );

  testWidgets(
    'resolveTimeout bounds hanging providers so PlayFlowRoute settles onto play-source-failed',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      var cancelled = 0;
      final stalled = _Provider(
        'stalled',
        [],
        pending: Completer<List<SourceSpec>>().future,
      );
      final entries = [
        PlayProviderEntry(
          id: 'stalled',
          name: 'Stalled',
          provider: stalled,
          cancel: () => cancelled++,
        ),
      ];

      await tester.pumpWidget(
        _flow(
          [stalled],
          entries: entries,
          autoSelectFirstReady: true,
          resolveTimeout: const Duration(milliseconds: 50),
        ),
      );
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey<String>('play-source-failed')),
        findsOneWidget,
      );
      expect(cancelled, 1);
    },
  );

  testWidgets(
    'faster rolling-latency providers rank ahead of slower providers (S48)',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final tracker = ProviderLatencyTracker();
      tracker.record('slow', const Duration(milliseconds: 4500), fromCache: false);
      tracker.record('fast', const Duration(milliseconds: 350), fromCache: false);
      // Cache hits (0 ms / fromCache: true) do not skew live EWMA latency.
      tracker.record('slow', Duration.zero, fromCache: true);
      expect(tracker.latencyMs('slow'), closeTo(4500, 1));

      final slow = _Provider('slow', [_spec('slow-1080p')]);
      final fast = _Provider('fast', [_spec('fast-1080p')]);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: const [AppStrings.delegate],
          theme: ThemeData.dark().copyWith(
            extensions: <ThemeExtension<dynamic>>[RivuletTokens.dark(tv: false)],
          ),
          home: PlayFlowRoute(
            media: const MediaItem(id: 'm', title: 'Movie', kind: MediaKind.movie),
            providers: [
              PlayProviderEntry(id: 'slow', name: 'Slow', provider: slow),
              PlayProviderEntry(id: 'fast', name: 'Fast', provider: fast),
            ],
            latencyTracker: tracker,
            onStreamSelected: (_, _) {},
            onBack: () {},
            onPlayLink: (_) async => null,
            onLinkAccepted: () {},
            pickTorrent: null,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final fastY = tester
          .getTopLeft(find.byKey(const ValueKey<String>('provider-row-fast')))
          .dy;
      final slowY = tester
          .getTopLeft(find.byKey(const ValueKey<String>('provider-row-slow')))
          .dy;
      expect(fastY, lessThan(slowY));
    },
  );
}
