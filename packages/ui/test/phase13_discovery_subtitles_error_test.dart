import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/src/l10n_gen/app_strings_en.dart';
import 'package:ui/src/states/failure_messages.dart';
import 'package:ui/ui.dart';

Widget _app(Widget child, {Locale locale = const Locale('en')}) => MaterialApp(
  theme: AppTheme.dark(tv: false),
  locale: locale,
  supportedLocales: AppStrings.supportedLocales,
  localizationsDelegates: AppStrings.localizationsDelegates,
  home: Scaffold(body: child),
);

void main() {
  testWidgets(
    'SubtitleStylePreview updates live on font, size, position, border, shadow, and background edits',
    (tester) async {
      final values = SettingsValues(MemorySettingsStore());
      await values.write(settingById('subtitles.font'), 'Vazirmatn');
      await values.write(settingById('playback.defaultSubtitleSize'), 'Large');
      await values.write(settingById('subtitles.position'), 20.0);
      await values.write(settingById('subtitles.border'), 4.0);
      await values.write(settingById('subtitles.shadow'), 3.0);
      await values.write(settingById('subtitles.background'), true);

      await tester.pumpWidget(_app(SubtitleStylePreview(values: values)));
      await tester.pump();

      expect(
        find.byKey(const ValueKey<String>('subtitle-style-preview')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('subtitle-preview-bg')),
        findsOneWidget,
      );
      final text = tester.widget<Text>(
        find.byKey(const ValueKey<String>('subtitle-preview-text')),
      );
      expect(text.style?.fontFamily, 'Vazirmatn');
      expect(text.style?.fontSize, greaterThan(18.0));
      expect(text.style?.shadows, isNotEmpty);

      final align = tester.widget<Align>(
        find.byKey(const ValueKey<String>('subtitle-preview-align')),
      );
      expect((align.alignment as Alignment).y, lessThan(0));

      // Disable background and shadow, switch size to Small.
      await values.write(settingById('subtitles.background'), false);
      await values.write(settingById('subtitles.shadow'), 0.0);
      await values.write(settingById('playback.defaultSubtitleSize'), 'Small');
      await tester.pumpWidget(_app(SubtitleStylePreview(values: values)));
      await tester.pump();

      expect(
        find.byKey(const ValueKey<String>('subtitle-preview-bg')),
        findsNothing,
      );
      final updatedText = tester.widget<Text>(
        find.byKey(const ValueKey<String>('subtitle-preview-text')),
      );
      expect(updatedText.style?.fontSize, lessThan(text.style!.fontSize!));
      expect(updatedText.style?.shadows, isEmpty);
    },
  );

  testWidgets(
    'FilterBar opens FilterPanel and submits combined multi-filter, sort, and minImdb query',
    (tester) async {
      TitleQuery? applied;
      final initial = TitleQuery(kind: TitleKind.movie);
      await tester.pumpWidget(
        _app(
          FilterBar(
            query: initial,
            genres: const [
              TitleFilterOption(28, 'Action'),
              TitleFilterOption(18, 'Drama'),
            ],
            countries: const [TitleFilterOption('US', 'United States')],
            showContentFilters: true,
            onChanged: (q) => applied = q,
          ),
        ),
      );
      await tester.pump();

      // Existing filter-chip-0 remains intact alongside trigger.
      expect(find.byKey(const ValueKey<String>('filter-chip-0')), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey<String>('filter-panel-trigger')),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey<String>('filter-panel-genre-28')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('filter-panel-genre-18')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('filter-panel-decade-2010s')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('filter-panel-imdb-7.5')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('filter-panel-sort-rating')),
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('filter-panel-apply')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('filter-panel-apply')),
      );
      await tester.pumpAndSettle();

      expect(applied, isNotNull);
      expect(applied!.genreIds, [18, 28]);
      expect(applied!.yearFrom, 2010);
      expect(applied!.yearTo, 2019);
      expect(applied!.minImdb, 7.5);
      expect(applied!.sort, TitleSort.rating);
    },
  );

  testWidgets(
    'ErrorView keeps raw technical details inside expandable disclosure and renders secondary Switch source button',
    (tester) async {
      String? copied;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              copied = (call.arguments as Map)['text'] as String?;
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final failure = TransportFailure.httpUnreachable(
        cause: const SocketException(
          'x',
          osError: OSError('Connection refused', 111),
        ),
      );
      var switched = false;
      await tester.pumpWidget(
        _app(
          ErrorView(
            failure: failure,
            onRetry: () {},
            onSecondary: () => switched = true,
          ),
        ),
      );
      await tester.pump();

      // Primary message omits raw socket details.
      expect(find.textContaining('Connection refused'), findsNothing);
      expect(
        find.byKey(const ValueKey<String>('error-secondary-action')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey<String>('error-secondary-action')),
      );
      expect(switched, isTrue);

      // Expand code/details disclosure to reveal technical cause.
      await tester.tap(find.text(AppStringsEn().state_showCode));
      await tester.pump();
      expect(find.textContaining('Connection refused'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('error-copy')));
      expect(copied, contains('Connection refused'));
    },
  );

  test('HTTP 403 and 410 produce plain expired-link copy while preserving technical detail', () {
    final f403 = TransportFailure.httpUnreachable(
      cause: 'origin HEAD returned 403',
    );
    final f410 = TransportFailure.httpUnreachable(
      cause: 'origin GET returned 410',
    );
    expect(
      messageForFailure(f403, strings: AppStringsEn()).toLowerCase(),
      contains('expired'),
    );
    expect(
      messageForFailure(f410, strings: AppStringsEn()).toLowerCase(),
      contains('expired'),
    );
    expect(
      technicalDetailForFailure(f403),
      startsWith('HTTP status 403'),
    );
  });
}
