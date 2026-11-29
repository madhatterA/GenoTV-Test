import 'dart:async';

import 'package:content_sources/content_sources.dart';
import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'package:video_player/catalogue_views.dart';

const _movie = MediaItem(
  id: 'tmdb:movie:42',
  title: 'Fixture movie',
  kind: MediaKind.movie,
  tmdbId: 42,
);

class _SlowCatalogue extends TmdbCatalogue {
  _SlowCatalogue() : super(client: TmdbClient(http: ProviderHttp()));
  final gate = Completer<void>();

  @override
  Future<TmdbDetails> details(MediaItem item) async {
    await gate.future;
    return TmdbDetails(item: item);
  }
}

class _Recorder extends NavigatorObserver {
  final pushed = <String?>[];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      pushed.add(route.settings.name);
}

Future<(_SlowCatalogue, _Recorder)> _open(WidgetTester tester) async {
  await tester.binding.setSurfaceSize(const Size(1440, 1000));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final catalogue = _SlowCatalogue();
  addTearDown(catalogue.dispose);
  final recorder = _Recorder();
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: const [AppStrings.delegate],
      theme: AppTheme.dark(tv: false),
      navigatorObservers: [InputTimingObserver(), recorder],
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => openTmdbDetail(
              context,
              catalogue: catalogue,
              item: _movie,
              onPlayMovie: (_, _) {},
              onPlayEpisode: (_, _, _) {},
            ),
            child: const Text('Open detail'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open detail'));
  await tester.pump();
  return (catalogue, recorder);
}

void main() {
  testWidgets(
    'the page is pushed at once; a late answer after the user left adds nothing',
    (tester) async {
      final (catalogue, recorder) = await _open(tester);
      expect(recorder.pushed, contains('MovieDetailScreen')); // before details
      await tester.pump();
      Navigator.of(
        tester.element(find.byKey(const ValueKey<String>('detail-page'))),
      ).pop();
      await tester.pumpAndSettle();
      catalogue.gate.complete();
      await tester.pumpAndSettle();
      expect(
        recorder.pushed.where((n) => n == 'MovieDetailScreen'),
        hasLength(1),
      );
      expect(find.byKey(const ValueKey<String>('detail-page')), findsNothing);
    },
  );

  testWidgets('without navigation in between the title page opens once', (
    tester,
  ) async {
    final (catalogue, recorder) = await _open(tester);
    catalogue.gate.complete();
    await tester.pumpAndSettle();
    expect(
      recorder.pushed.where((n) => n == 'MovieDetailScreen'),
      hasLength(1),
    );
  });
}
