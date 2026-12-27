import 'dart:convert';

import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

final _transparentPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
);

void main() {
  testWidgets('moving to another row glides over ~300 ms, one scroll, no snap', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(960, 540));
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final nodes = [for (var i = 0; i < 4; i++) FocusNode()];
    addTearDown(() {
      for (final n in nodes) {
        n.dispose();
      }
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(tv: true),
        home: AdaptiveBehavior(
          capabilities: const PlatformCapabilities.directionalPad(),
          child: SingleChildScrollView(
            controller: controller,
            child: Column(
              children: [
                for (var i = 0; i < 4; i++)
                  Builder(
                    builder: (context) => Focus(
                      focusNode: nodes[i],
                      onFocusChange: (focused) {
                        if (focused) FocusableCard.revealSection(context);
                      },
                      child: const SizedBox(height: 400),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    nodes[0].requestFocus();
    await tester.pumpAndSettle();
    final start = controller.offset;
    nodes[1].requestFocus();
    await tester.pump(); // focus change
    await tester.pump(); // post-frame callback starts the animation
    final samples = <double>[];
    for (var ms = 0; ms < 340; ms += 20) {
      await tester.pump(const Duration(milliseconds: 20));
      samples.add(controller.offset);
    }
    // Moves monotonically, still moving after 100 ms, finished by ~300 ms.
    for (var i = 1; i < samples.length; i++) {
      expect(samples[i], greaterThanOrEqualTo(samples[i - 1]));
    }
    expect(samples[4], lessThan(samples.last), reason: 'still gliding at 100 ms');
    expect(samples[4], greaterThan(start));
    // Largest single-frame step stays a fraction of the whole move.
    final total = samples.last - start;
    var biggest = samples.first - start;
    for (var i = 1; i < samples.length; i++) {
      biggest = biggest > samples[i] - samples[i - 1]
          ? biggest
          : samples[i] - samples[i - 1];
    }
    expect(biggest, lessThan(total * 0.4));
  });

  testWidgets(
    'S38: MediaRow forward scroll precaches up to 6 tiles ahead, backward scroll reverses, dispose stops cleanly',
    (tester) async {
      await setLogicalSize(tester, const Size(1280, 720));
      final requested = <String>[];
      final items = <MediaItem>[
        for (var i = 0; i < 30; i++)
          MediaItem(
            id: 'item-$i',
            title: 'Movie $i',
            kind: MediaKind.movie,
            artwork: Uri.parse('https://img.genotv.net/t/p/w342/m$i.jpg'),
          ),
      ];
      await tester.pumpWidget(
        ArtworkResolverScope(
          resolver: (url) {
            requested.add(url);
            return MemoryImage(_transparentPng);
          },
          child: MaterialApp(
            localizationsDelegates: const [AppStrings.delegate],
            theme: AppTheme.dark(tv: false),
            home: AdaptiveBehavior(
              child: Scaffold(
                body: MediaRow(
                  title: 'Trending',
                  items: items,
                  memory: FocusMemory(),
                  onFocused: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final listFinder = find.descendant(
        of: find.byType(MediaRow),
        matching: find.byType(ListView),
      );
      final scrollable = tester.widget<ListView>(listFinder).controller!;

      // Scroll forward: lookahead should fetch upcoming items beyond viewport.
      requested.clear();
      scrollable.jumpTo(400);
      await tester.pump();
      await tester.pump();
      final forwardIndices = requested
          .map((u) => RegExp(r'/m(\d+)\.jpg$').firstMatch(u)?.group(1))
          .whereType<String>()
          .map(int.parse)
          .toSet();
      expect(forwardIndices, isNotEmpty);
      expect(forwardIndices.reduce((a, b) => a > b ? a : b), greaterThan(7));

      // Scroll further right, then reverse backward: lookahead reverses toward lower indices.
      scrollable.jumpTo(1600);
      await tester.pump();
      requested.clear();
      scrollable.jumpTo(1200);
      await tester.pump();
      await tester.pump();
      final backwardIndices = requested
          .map((u) => RegExp(r'/m(\d+)\.jpg$').firstMatch(u)?.group(1))
          .whereType<String>()
          .map(int.parse)
          .toSet();
      expect(backwardIndices, isNotEmpty);
      expect(backwardIndices.reduce((a, b) => a < b ? a : b), lessThan(8));

      // Dispose cleanly with zero exceptions or orphaned requests.
      final countAtDispose = requested.length;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      expect(requested.length, countAtDispose);
      expect(tester.takeException(), isNull);
    },
  );
}
