import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

Widget _app(Widget home) => MaterialApp(
  supportedLocales: const [Locale('en'), Locale('fa')],
  localizationsDelegates: AppStrings.localizationsDelegates,
  theme: AppTheme.dark(tv: false),
  home: home,
);

DownloadItem _item(String key, {DownloadKeep keep = DownloadKeep.none, int have = 50, int total = 100}) =>
    DownloadItem(
      id: 'tmdb:tv:2',
      title: 'Show',
      kind: MediaKind.episode,
      season: 1,
      episode: 2,
      providerName: 'Source A',
      streamLabel: '720p',
      cacheKey: key,
      sourceKey: 'src-$key',
      providerId: 'source-a',
      keep: keep,
      have: have * 1024 * 1024,
      total: total * 1024 * 1024,
    );

Widget _page(
  List<DownloadItem> Function() items, {
  void Function(DownloadItem)? onPlay,
  Future<String?> Function(DownloadItem)? onDelete,
  Future<String?> Function()? onDeleteAll,
  Future<String?> Function(DownloadItem)? onKeep,
  Future<void> Function(DownloadItem)? onStop,
  Future<bool> Function()? isDiskLow,
}) => _app(
  DownloadsPage(
    load: () async => items(),
    onPlay: onPlay ?? (_) {},
    onDelete: onDelete ?? (_) async => null,
    onDeleteAll: onDeleteAll ?? () async => null,
    onKeep: onKeep ?? (_) async => null,
    onStop: onStop ?? (_) async {},
    isDiskLow: isDiskLow,
  ),
);

void main() {
  setUp(() {});

  testWidgets('a half-downloaded stream shows 50%, its sizes, provider and label; tap plays it', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    DownloadItem? played;
    await tester.pumpWidget(_page(() => [_item('a')], onPlay: (i) => played = i));
    await tester.pumpAndSettle();
    expect(find.text('Show · S01E02'), findsOneWidget);
    expect(find.text('Source A · 720p'), findsOneWidget);
    expect(find.text('50% · 50.0 MB of 100.0 MB'), findsOneWidget);
    expect(find.text('50.0 MB used'), findsOneWidget);
    await tester.tap(find.text('Show · S01E02'));
    await tester.pump();
    expect(played?.cacheKey, 'a');
  });

  testWidgets('nothing stored shows the empty text', (tester) async {
    await tester.pumpWidget(_page(() => const []));
    await tester.pumpAndSettle();
    expect(find.textContaining('Nothing is stored yet'), findsOneWidget);
  });

  testWidgets('delete asks first; Cancel deletes nothing, confirm deletes that row and reloads', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final rows = [_item('a'), _item('b')];
    final deleted = <String>[];
    await tester.pumpWidget(
      _page(
        () => List.of(rows),
        onDelete: (i) async {
          deleted.add(i.cacheKey);
          rows.removeWhere((r) => r.cacheKey == i.cacheKey);
          return null;
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('download-delete-a')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('confirm-cancel')));
    await tester.pumpAndSettle();
    expect(deleted, isEmpty);
    await tester.tap(find.byKey(const ValueKey('download-delete-a')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('confirm-ok')));
    await tester.pumpAndSettle();
    expect(deleted, ['a']);
    expect(find.byKey(const ValueKey('download-delete-a')), findsNothing);
    expect(find.byKey(const ValueKey('download-delete-b')), findsOneWidget);
  });

  testWidgets('a refusal from delete is shown', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_page(() => [_item('a')], onDelete: (_) async => 'This stream is playing now.'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('download-delete-a')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('confirm-ok')));
    await tester.pump(const Duration(milliseconds: 700));
    expect(find.text('This stream is playing now.'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('Delete all asks, then calls once', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var calls = 0;
    await tester.pumpWidget(_page(() => [_item('a')], onDeleteAll: () async {
      calls++;
      return null;
    }));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('downloads-delete-all')));
    await tester.pumpAndSettle();
    expect(calls, 0);
    await tester.tap(find.byKey(const ValueKey('confirm-ok')));
    await tester.pumpAndSettle();
    expect(calls, 1);
  });

  testWidgets('a kept download shows Downloading %, Paused, and a stop button; a complete file offers no keep', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var stopped = '';
    var keep = DownloadKeep.downloading;
    await tester.pumpWidget(
      _page(
        () => [_item('a', keep: keep, have: 43), _item('full', have: 100)],
        onStop: (i) async => stopped = i.cacheKey,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Downloading 43% · 43.0 MB of 100.0 MB'), findsOneWidget);
    expect(find.byKey(const ValueKey('download-keep-full')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('download-keep-a')));
    await tester.pumpAndSettle();
    expect(stopped, 'a');
    keep = DownloadKeep.paused;
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      _page(() => [_item('a', keep: keep, have: 43)]),
    );
    await tester.pumpAndSettle();
    expect(find.text('Paused'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('keep downloading calls onKeep for a partial stream', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    String? kept;
    await tester.pumpWidget(_page(() => [_item('a')], onKeep: (i) async {
      kept = i.cacheKey;
      return null;
    }));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('download-keep-a')));
    await tester.pumpAndSettle();
    expect(kept, 'a');
  });

  testWidgets('downloading row displays progress, bytes and live speed', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _page(
        () => [
          DownloadItem(
            id: 'tmdb:tv:2',
            title: 'Breaking Bad',
            kind: MediaKind.episode,
            season: 4,
            episode: 2,
            providerName: 'Source A',
            streamLabel: '1080p',
            cacheKey: 'bb-s04e02',
            sourceKey: 'src-bb',
            keep: DownloadKeep.downloading,
            have: 512 * 1024 * 1024,
            total: 1024 * 1024 * 1024,
            bytesPerSecond: 12 * 1024 * 1024,
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text('Downloading 50% · 512.0 MB of 1.0 GB · 12.0 MB/s'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('disk-insufficient error on a paused download shows the no-space message', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _page(
        () => [
          DownloadItem(
            id: 'tmdb:movie:9',
            title: 'Big Movie',
            kind: MediaKind.movie,
            cacheKey: 'big',
            sourceKey: 'src-big',
            keep: DownloadKeep.paused,
            have: 10 * 1024 * 1024,
            total: 2 * 1024 * 1024 * 1024,
            error: const TransportFailure.diskInsufficient(cause: 'no space'),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text('Not enough free disk space to download this file.'),
      findsOneWidget,
    );
  });

  testWidgets('low-disk banner appears only when disk is low and downloads exist', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _page(() => [_item('a')], isDiskLow: () async => true),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('downloads-low-disk-banner')), findsOneWidget);
    expect(
      find.text('Storage space is low. Consider deleting some downloads to free up space.'),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      _page(() => [_item('a')], isDiskLow: () async => false),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('downloads-low-disk-banner')), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      _page(() => const [], isDiskLow: () async => true),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('downloads-low-disk-banner')), findsNothing);
  });
}
