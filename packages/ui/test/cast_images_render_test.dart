import 'dart:convert';

import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

void main() {
  testWidgets(
    'cast thumbs render resolved artwork, user placeholder when null, and survive duplicate person IDs',
    (tester) async {
      final tinyPng = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
      );
      final requestedUrls = <String>[];

      final presentation = MovieDetailPresentation(
        item: const MediaItem(
          id: 'tmdb:tv:94605',
          title: 'Arcane',
          kind: MediaKind.episode,
        ),
        cast: [
          CastMember(
            name: 'Kevin Alejandro',
            role: 'Jayce',
            id: 116474,
            photo: Uri.parse(
              'https://img.genotv.net/t/p/w185/bh4aQqP7kJzL2Ls9tj5OmhsBlqi.jpg',
            ),
          ),
          // Duplicate person ID (e.g. older server response for multi-role VA).
          CastMember(
            name: 'Kevin Alejandro',
            role: 'Workshop Owner',
            id: 116474,
            photo: Uri.parse(
              'https://img.genotv.net/t/p/w185/bh4aQqP7kJzL2Ls9tj5OmhsBlqi.jpg',
            ),
          ),
          const CastMember(
            name: 'Unknown Extra',
            role: 'Guard',
            id: 999999,
          ),
        ],
      );

      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        ArtworkResolverScope(
          resolver: (url) {
            requestedUrls.add(url);
            return MemoryImage(tinyPng);
          },
          child: MaterialApp(
            localizationsDelegates: const [AppStrings.delegate],
            theme: AppTheme.dark(tv: false),
            home: Scaffold(
              body: DetailSections(
                presentation: presentation,
                memory: FocusMemory(),
                onCastTap: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey<String>('cast-thumb')), findsNWidgets(3));
      expect(
        requestedUrls,
        contains(
          'https://img.genotv.net/t/p/w185/bh4aQqP7kJzL2Ls9tj5OmhsBlqi.jpg',
        ),
      );
      expect(find.byType(ArtworkView), findsNWidgets(2));
      expect(find.byType(TintedSurface), findsOneWidget);
    },
  );
}
