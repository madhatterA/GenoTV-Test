import 'package:contracts/contracts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/src/play_flow/stream_display.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

SourceSpec _torrent(String name, {int? seeders, int? bytes}) => SourceSpec(
  kind: SourceKind.torrentMagnet,
  uri: Uri.parse('magnet:?xt=urn:btih:${name.hashCode}&dn=$name'),
  label: [name, if (seeders != null) 'Seeders: $seeders'].join('\n'),
  expectedBytes: bytes,
);

final _streams = <SourceSpec>[
  _torrent('Movie.1080p.WEB-DL-A', seeders: 50, bytes: 2000),
  _torrent('Movie.2160p.WEB-DL-B', seeders: 0, bytes: 9000),
  _torrent('Movie.2160p.WEB-DL-C', seeders: 5, bytes: 8000),
  _torrent('Movie.2160p.WEB-DL-D', seeders: 5, bytes: 9000),
];

const _providers = <UiProviderOption>[
  UiProviderOption(id: 'a', name: 'A', state: UiProviderState.ready),
];

Widget _screen({
  required ValueChanged<SourceSpec> onStream,
  VoidCallback? onOther,
  UiStreamList streams = const UiStreamListNone(),
  String? selected,
}) => MaterialApp(
  localizationsDelegates: const [AppStrings.delegate],
  theme: ThemeData.dark().copyWith(
    extensions: <ThemeExtension<dynamic>>[RivuletTokens.dark(tv: false)],
  ),
  home: PlaySourceScreen(
    title: 'Movie',
    providers: _providers,
    selectedProviderId: selected,
    streams: streams,
    onProviderSelected: (_) {},
    onStreamSelected: onStream,
    onBack: () {},
    onOtherSources: onOther,
  ),
);

void main() {
  group('bestStream', () {
    test('resolution, then seeders, then size; 0 seeders never wins', () {
      expect(bestStream(_streams), same(_streams[3]));
      expect(bestStream(_streams.sublist(0, 3)), same(_streams[2]));
    });
    test('seeders beat size inside a resolution', () {
      final list = [
        _torrent('M.1080p-A', seeders: 3, bytes: 9000),
        _torrent('M.1080p-B', seeders: 9, bytes: 1000),
      ];
      expect(bestStream(list), same(list[1]));
    });
    test('without seeders info the biggest of the top resolution wins', () {
      final list = [
        _torrent('M.1080p-A', bytes: 1000),
        _torrent('M.1080p-B', bytes: 5000),
        _torrent('M.720p-C', bytes: 9000),
      ];
      expect(bestStream(list), same(list[1]));
      expect(bestStream(const []), isNull);
    });
  });

  testWidgets('Play best is the first, focused row and plays the best stream', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(1280, 800));
    SourceSpec? played;
    await tester.pumpWidget(
      AdaptiveBehavior(
        initialInputMode: InputMode.keyboard,
        child: _screen(
          onStream: (s) => played = s,
          selected: 'a',
          streams: UiStreamListReady(_streams),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final best = find.byKey(const ValueKey<String>('stream-play-best'));
    expect(best, findsOneWidget);
    expect(
      tester.getTopLeft(best).dy,
      lessThan(
        tester
            .getTopLeft(find.byKey(const ValueKey<String>('stream-row-0')))
            .dy,
      ),
    );
    expect(
      FocusManager.instance.primaryFocus!.context!
          .findAncestorWidgetOfExactType<AppRow>()
          ?.key,
      const ValueKey<String>('stream-play-best'),
    );
    await tester.tap(best);
    expect(played, same(_streams[3]));
  });

  testWidgets('phone: Other sources chip is shown and calls back', (
    tester,
  ) async {
    await setLogicalSize(tester, const Size(400, 800));
    var other = 0;
    await tester.pumpWidget(
      _screen(
        onStream: (_) {},
        onOther: () => other++,
        selected: 'a',
        streams: UiStreamListReady(_streams),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('stream-other-sources')),
    );
    expect(other, 1);
  });

  testWidgets('desktop: no Other sources chip', (tester) async {
    await setLogicalSize(tester, const Size(1280, 800));
    await tester.pumpWidget(
      _screen(
        onStream: (_) {},
        onOther: () {},
        selected: 'a',
        streams: UiStreamListReady(_streams),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('stream-other-sources')),
      findsNothing,
    );
  });
}
