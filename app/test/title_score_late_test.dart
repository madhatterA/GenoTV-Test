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

class _Catalogue extends TmdbCatalogue {
  _Catalogue() : super(client: TmdbClient(http: ProviderHttp()));
  final scoreGate = Completer<TitleRatings>();
  int ratingsCalls = 0;
  bool pageShownWhenAsked = false;

  @override
  Future<TmdbDetails> details(MediaItem item) async => TmdbDetails(item: item);

  @override
  Future<TitleRatings> ratings(TmdbDetails details) {
    ratingsCalls++;
    pageShownWhenAsked = find.byKey(const ValueKey<String>('detail-page')).evaluate().isNotEmpty;
    return scoreGate.future;
  }
}

void main() {
  testWidgets('the title page opens first and the IMDb score arrives late, on the same page', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1440, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final catalogue = _Catalogue();
    addTearDown(catalogue.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        theme: AppTheme.dark(tv: false),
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
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(const ValueKey<String>('detail-page')), findsOneWidget, reason: 'the page is up before the score');
    expect(catalogue.ratingsCalls, 1);
    expect(find.text('8.8'), findsNothing);

    catalogue.scoreGate.complete(const TitleRatings(imdb: '8.8'));
    await tester.pump();
    await tester.pump();
    expect(find.text('8.8'), findsOneWidget, reason: 'the score appears when it arrives');
    expect(find.byKey(const ValueKey<String>('detail-page')), findsOneWidget);
  });
}
