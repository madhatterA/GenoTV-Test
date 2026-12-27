import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/fixture_artwork.dart';
import 'support/surface_size.dart';

// Part 01 p12: bold centred card titles (en and fa); every TMDB genre has a
// Farsi name; an unknown genre keeps its English name.
void main() {
  for (final lang in ['en', 'fa']) {
    testWidgets('card title is bold and centred ($lang)', (tester) async {
      await setLogicalSize(tester, const Size(600, 600));
      await tester.pumpWidget(
        ArtworkResolverScope(
          resolver: await loadFixtureArtworkResolver(tester),
          child: MaterialApp(
            locale: Locale(lang),
            localizationsDelegates: AppStrings.localizationsDelegates,
            supportedLocales: AppStrings.supportedLocales,
            theme: AppTheme.dark(tv: false),
            home: Scaffold(
              body: SizedBox(
                width: 200,
                child: PosterCard(
                  item: MediaItem(
                    id: 'tmdb:movie:1',
                    title: lang == 'fa' ? 'عنوان فیلم' : 'Poster title',
                    kind: MediaKind.movie,
                    artwork: Uri.parse('https://example.invalid/p?ar=poster'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final text = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const ValueKey('title-card-name')),
          matching: find.byType(Text),
        ),
      );
      expect(text.textAlign, TextAlign.center);
      expect(text.style!.fontWeight, FontWeight.w700);
      final box = tester.getRect(find.byKey(const ValueKey('title-card-name')));
      final card = tester.getRect(find.byType(PosterCard));
      expect(box.center.dx, closeTo(card.center.dx, 1));
    });
  }

  test('every TMDB movie and TV genre id has a Farsi name', () {
    const ids = [
      28, 12, 16, 35, 80, 99, 18, 10751, 14, 36, 27, 10402, 9648, 10749, 878,
      10770, 53, 10752, 37, 10759, 10762, 10763, 10764, 10765, 10766, 10767,
      10768,
    ];
    for (final id in ids) {
      expect(genreNameFa(id: id), isNotNull, reason: 'id $id');
    }
    expect(genreNameFa(name: 'Science Fiction'), 'علمی‌تخیلی');
    expect(genreNameFa(id: 999999, name: 'Made Up'), isNull);
  });

  testWidgets('an unknown genre shows its English name in Farsi mode', (
    tester,
  ) async {
    late String known, unknown;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('fa'),
        localizationsDelegates: AppStrings.localizationsDelegates,
        supportedLocales: AppStrings.supportedLocales,
        home: Builder(
          builder: (context) {
            known = genreLabel(context, 'Horror', id: 27);
            unknown = genreLabel(context, 'Made Up', id: 999999);
            return const SizedBox();
          },
        ),
      ),
    );
    expect(known, 'ترسناک');
    expect(unknown, 'Made Up');
  });

  test('S12: canonicalGenreKey deduplicates Reality/Reality-TV and Talk/Talk-Show', () {
    expect(canonicalGenreKey('Reality'), canonicalGenreKey('Reality-TV'));
    expect(canonicalGenreKey('Reality'), 'reality');
    expect(canonicalGenreKey('Talk'), canonicalGenreKey('Talk-Show'));
    expect(canonicalGenreKey('Talk'), 'talk');
    expect(canonicalGenreKey('Sci-Fi'), canonicalGenreKey('Science Fiction'));
  });

  testWidgets('S12 & T04: preserved tags and ISO-2 countries localize in en and fa', (
    tester,
  ) async {
    late String animeEn, kdramaEn, standupEn, countryUsEn, countryIrEn;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppStrings.localizationsDelegates,
        supportedLocales: AppStrings.supportedLocales,
        home: Builder(
          builder: (context) {
            animeEn = tagLabel(context, 'anime');
            kdramaEn = tagLabel(context, 'kdrama');
            standupEn = tagLabel(context, 'standup');
            countryUsEn = countryLabel(context, 'us');
            countryIrEn = countryLabel(context, 'IR');
            return const SizedBox();
          },
        ),
      ),
    );
    expect(animeEn, 'Anime');
    expect(kdramaEn, 'K-Drama');
    expect(standupEn, 'Stand-Up');
    expect(countryUsEn, 'United States');
    expect(countryIrEn, 'Iran');

    late String animeFa, kdramaFa, miniseriesFa, countryJpFa, countryUnknownFa;
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('fa'),
        localizationsDelegates: AppStrings.localizationsDelegates,
        supportedLocales: AppStrings.supportedLocales,
        home: Builder(
          builder: (context) {
            animeFa = tagLabel(context, 'anime');
            kdramaFa = tagLabel(context, 'kdrama');
            miniseriesFa = tagLabel(context, 'miniseries');
            countryJpFa = countryLabel(context, 'JP');
            countryUnknownFa = countryLabel(context, 'ZZ', fallback: 'Fallbackia');
            return const SizedBox();
          },
        ),
      ),
    );
    expect(animeFa, 'انیمه');
    expect(kdramaFa, 'سریال کره‌ای');
    expect(miniseriesFa, 'مینی‌سریال');
    expect(countryJpFa, 'ژاپن');
    expect(countryUnknownFa, 'Fallbackia');
  });
}
