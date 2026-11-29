// U3 (planning/UI_QUIRKS_PLAN.md): the player menus use their space. With 12
// subtitle tracks, a phone held sideways shows at least 5 rows and a TV at
// least 8, the panel fills the side, and the D-pad still walks every row.

import 'dart:async';

import 'package:contracts/contracts.dart' hide PlatformCapabilities;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

import 'support/surface_size.dart';

class _Controller implements PlaybackController {
  final selections = <TrackSelection>[];
  @override
  PlaybackState currentState = PlaybackState.initial();
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #selectTrack) {
      selections.add(invocation.positionalArguments.first as TrackSelection);
      return Future<void>.value();
    }
    if (invocation.memberName == #events) return const Stream<PlaybackEvent>.empty();
    return super.noSuchMethod(invocation);
  }
}

final _tracks = [
  for (var i = 0; i < 12; i++)
    Track(
      id: 'sub$i',
      type: TrackType.subtitle,
      title: 'Subtitle $i',
      language: 'en',
      codec: 'subrip',
    ),
];

Future<Rect> _open(
  WidgetTester tester,
  Size size, {
  required bool tv,
  TextDirection direction = TextDirection.ltr,
}) async {
  await setLogicalSize(tester, size);
  final opener = FocusNode(debugLabel: 'opener');
  addTearDown(opener.dispose);
  final controller = _Controller();
  Widget app({required bool panel}) => MaterialApp(
    localizationsDelegates: AppStrings.localizationsDelegates,
    supportedLocales: AppStrings.supportedLocales,
    theme: AppTheme.dark(tv: tv),
    home: Directionality(
      textDirection: direction,
      child: AdaptiveBehavior(
        capabilities: PlatformCapabilities(isTv: tv),
        child: Scaffold(
          body: Stack(
            children: [
              Positioned(
                right: 40,
                bottom: 20,
                child: Focus(
                  focusNode: opener,
                  child: const SizedBox(width: 44, height: 44),
                ),
              ),
              if (panel)
                PlayerPanelHost(
                  opener: opener,
                  panelWidth: 320,
                  fitContent: true,
                  alignToOpenerStart: true,
                  title: 'Subtitles',
                  onDismissed: () {},
                  builder: (context, dismiss) => TrackPanel(
                    controller: controller,
                    state: PlaybackState.initial().copyWith(
                      tracks: TrackList(audio: const [], subtitle: _tracks),
                      selected: const TrackSelection(
                        audio: TrackChoice.off(),
                        subtitle: TrackChoice.off(),
                      ),
                    ),
                    dismiss: dismiss,
                    showHeadings: false,
                    compact: true,
                    closeOnSelection: true,
                    type: TrackType.subtitle,
                  ),
                ),
            ],
          ),
        ),
      ),
    ),
  );
  await tester.pumpWidget(app(panel: false));
  await tester.pump();
  await tester.pumpWidget(app(panel: true));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  return tester.getRect(find.byKey(const ValueKey('player-panel-host')));
}

/// Track rows (and Off) that lie completely inside the panel.
int _visibleRows(WidgetTester tester, Rect panel) {
  var n = 0;
  for (final key in ['subtitle-off', for (var i = 0; i < 12; i++) 'track-sub$i']) {
    final f = find.byKey(ValueKey(key));
    if (f.evaluate().isEmpty) continue;
    final r = tester.getRect(f);
    if (r.top >= panel.top && r.bottom <= panel.bottom) n++;
  }
  return n;
}

void main() {
  testWidgets('phone held sideways (800 x 360): full-height side panel, at least 5 rows', (
    tester,
  ) async {
    final panel = await _open(tester, const Size(800, 360), tv: false);
    expect(panel.top, PlayerPanelGeometry.sideInset);
    expect(panel.bottom, 360 - PlayerPanelGeometry.sideInset);
    expect(panel.right, 800 - PlayerPanelGeometry.sideInset);
    expect(_visibleRows(tester, panel), greaterThanOrEqualTo(5));
    expect(tester.takeException(), isNull);
  });

  for (final size in [const Size(960, 540), const Size(1920, 1080)]) {
    testWidgets('TV ${size.width.toInt()} x ${size.height.toInt()}: full-height side panel, at least 8 rows', (
      tester,
    ) async {
      final panel = await _open(tester, size, tv: true);
      expect(panel.top, PlayerPanelGeometry.sideInset);
      expect(panel.bottom, size.height - PlayerPanelGeometry.sideInset);
      expect(_visibleRows(tester, panel), greaterThanOrEqualTo(8));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('right-to-left: the side panel sits at the left edge', (tester) async {
    final panel = await _open(
      tester,
      const Size(800, 360),
      tv: false,
      direction: TextDirection.rtl,
    );
    expect(panel.left, PlayerPanelGeometry.sideInset);
  });

  testWidgets('portrait phone and desktop: the panel takes the room above the rail', (
    tester,
  ) async {
    final phone = await _open(tester, const Size(390, 600), tv: false);
    // top edge to the opener (bottom 20 + 44 high) minus the rail gap
    expect(phone.top, closeTo(PlayerPanelGeometry.topInset, 1));
    expect(phone.bottom, closeTo(600 - 64 - PlayerPanelGeometry.railGap, 1));
    final desktop = await _open(tester, const Size(1280, 800), tv: false);
    expect(desktop.height, greaterThan(PlayerPanelGeometry.maxHeight));
    // 12 rows are shorter than the room, so the card is as tall as its rows.
    expect(desktop.bottom, closeTo(800 - 64 - PlayerPanelGeometry.railGap, 1));
  });

  testWidgets('the D-pad walks every row of a TV panel', (tester) async {
    await _open(tester, const Size(960, 540), tv: true);
    final ids = ['subtitle-off', for (var j = 0; j < 12; j++) 'track-sub$j'];
    String? focusedRow() {
      final node = FocusManager.instance.primaryFocus?.context;
      if (node == null) return null;
      for (final id in ids) {
        for (final e in find.byKey(ValueKey(id)).evaluate()) {
          if (_contains(e, node as Element)) return id;
        }
      }
      return null;
    }

    final seen = <String>[];
    for (var i = 0; i < 20; i++) {
      final row = focusedRow();
      if (row != null && !seen.contains(row)) seen.add(row);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
    }
    expect(seen, containsAll(ids), reason: 'focused in turn: $seen');
  });
}

bool _contains(Element ancestor, Element node) {
  if (ancestor == node) return true;
  var found = false;
  node.visitAncestorElements((e) {
    if (e == ancestor) {
      found = true;
      return false;
    }
    return true;
  });
  return found;
}
