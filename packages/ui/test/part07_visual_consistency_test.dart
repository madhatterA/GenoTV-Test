import 'dart:io';
import 'dart:ui';

import 'package:core/core.dart';
import 'package:contracts/fakes.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:ui/src/focus/focusable_action.dart';
import 'package:ui/ui.dart';

// Part 07 phase 04 proof: one icon family, TV ring, selected != focused,
// error icon by failure type, TV safe zone.

final class _Failure extends AppFailure {
  const _Failure(String code) : super(code: code, message: 'A message');
}

Widget _host(Widget child, {bool tv = false, Size? size}) => MaterialApp(
  localizationsDelegates: AppStrings.localizationsDelegates,
  supportedLocales: AppStrings.supportedLocales,
  theme: AppTheme.dark(tv: tv),
  home: MediaQuery(
    data: MediaQueryData(size: size ?? const Size(1280, 800)),
    child: AdaptiveBehavior(
      capabilities: tv
          ? const PlatformCapabilities.directionalPad()
          : const PlatformCapabilities(),
      child: Scaffold(body: child),
    ),
  ),
);

void main() {
  test('no Material Icons.* under lib/src/player', () {
    final hits = <String>[];
    for (final f in Directory('lib/src/player').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      final lines = f.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (RegExp(r'(?<![\w.])Icons\.\w').hasMatch(lines[i])) {
          hits.add('${f.path}:${i + 1}');
        }
      }
    }
    expect(hits, isEmpty);
  });

  test('TV ring is 3 px with a dark halo; desktop ring unchanged', () {
    expect(FocusRingPainter.tvThickness, 3);
    expect(FocusRingPainter.haloThickness, 2);
    expect(FocusRingPainter.thickness, 2);
    final ring = FocusRingPainter(
      radius: BorderRadius.circular(8),
      color: Colors.amber,
      tv: true,
    );
    final recorder = PictureRecorder();
    final canvas = _RecordingCanvas(recorder);
    ring.paint(canvas, const Size(100, 100));
    expect(canvas.widths, <double>[2, 3], reason: 'halo first, then the ring');
    expect(canvas.alphas.first, closeTo(0.4, 0.01));
    final desktop = _RecordingCanvas(PictureRecorder());
    FocusRingPainter(radius: BorderRadius.circular(8), color: Colors.amber)
        .paint(desktop, const Size(100, 100));
    expect(desktop.widths, <double>[2]);
  });

  testWidgets('selected chip has a check, unselected has none', (tester) async {
    await tester.pumpWidget(
      _host(
        Column(
          children: <Widget>[
            AppChip(key: const ValueKey('on'), label: 'A', selected: true, onActivate: () {}),
            AppChip(key: const ValueKey('off'), label: 'B', onActivate: () {}),
          ],
        ),
      ),
    );
    bool hasCheck(String k) => find
        .descendant(of: find.byKey(ValueKey(k)), matching: find.byIcon(PhosphorIconsBold.check))
        .evaluate()
        .isNotEmpty;
    expect(hasCheck('on'), isTrue);
    expect(hasCheck('off'), isFalse);
  });

  testWidgets('error icon follows the failure type', (tester) async {
    IconData iconFor(String code) => errorIconFor(code);
    expect(iconFor('transport.http.unreachable'), PhosphorIconsRegular.cloudSlash);
    expect(iconFor('playback.decode.failed'), PhosphorIconsRegular.filmSlate);
    expect(iconFor('storage.corrupt'), PhosphorIconsRegular.warningCircle);
    for (final c in <String, IconData>{
      'transport.http.unreachable': PhosphorIconsRegular.cloudSlash,
      'playback.decode.failed': PhosphorIconsRegular.filmSlate,
      'app.unexpected': PhosphorIconsRegular.warningCircle,
    }.entries) {
      await tester.pumpWidget(_host(ErrorView(failure: _Failure(c.key))));
      await tester.pump();
      final icon = tester.widget<Icon>(find.byKey(const ValueKey('error-icon')));
      expect(icon.icon, c.value, reason: c.key);
    }
  });

  testWidgets('Details disclosure shows the code and a Copy button', (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(_host(ErrorView(failure: const _Failure('storage.corrupt'), onRetry: () {})));
    await tester.pump();
    expect(find.text('Details'), findsOneWidget);
    expect(find.byKey(const ValueKey('error-code-detail')), findsNothing);
    await tester.tap(find.text('Details'));
    await tester.pump();
    expect(find.byKey(const ValueKey('error-code-detail')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('error-copy')));
    await tester.pump();
    expect(copied, startsWith('storage.corrupt\n'));
  });

  testWidgets('TV error shows the code as a second line', (tester) async {
    await tester.pumpWidget(
      _host(ErrorView(failure: const _Failure('storage.corrupt'), onRetry: () {}),
          tv: true, size: const Size(960, 540)),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('error-code-detail')), findsOneWidget);
    expect(find.text('Details'), findsNothing);
  });

  testWidgets('TV player overlays stay inside the 5% safe zone', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final controller = FakePlaybackController()
        ..setDuration(const Duration(minutes: 96))
        ..advanceTo(const Duration(minutes: 36));
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppStrings.localizationsDelegates,
          supportedLocales: AppStrings.supportedLocales,
          theme: AppTheme.dark(tv: true),
          home: AdaptiveBehavior(
            capabilities: const PlatformCapabilities.directionalPad(),
            child: PlayerScreen(
              controller: controller,
              videoSurface: const FakeVideoSurface(),
              formFactor: FormFactor.tv,
              title: 'Iron Man 3',
              setSystemUiMode: (_) async {},
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 600));
      final safe = Rect.fromLTRB(
        RivuletSpacing.tvSafeX,
        RivuletSpacing.tvSafeY,
        960 - RivuletSpacing.tvSafeX,
        540 - RivuletSpacing.tvSafeY,
      );
      for (final k in <String>['play-pause', 'player-box-subtitles', 'player-box-audio']) {
        final r = tester.getRect(find.byKey(ValueKey(k)));
        expect(safe.contains(r.topLeft) && safe.contains(r.bottomRight), isTrue, reason: '$k $r vs $safe');
      }
      final seek = tester.getRect(find.byType(ProgressRail));
      expect(seek.left, greaterThanOrEqualTo(safe.left), reason: 'seek $seek');
      expect(seek.right, lessThanOrEqualTo(safe.right), reason: 'seek $seek');
      expect(seek.bottom, lessThanOrEqualTo(safe.bottom), reason: 'seek $seek');
      expect(RivuletSpacing.controlTop(FormFactor.tv), RivuletSpacing.tvSafeY);
      await tester.pumpWidget(const SizedBox.shrink());
      await controller.dispose();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

class _RecordingCanvas implements Canvas {
  _RecordingCanvas(PictureRecorder r);
  final widths = <double>[];
  final alphas = <double>[];

  @override
  void drawRRect(RRect rrect, Paint paint) {
    widths.add(paint.strokeWidth);
    alphas.add(paint.color.a);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
