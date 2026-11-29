import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_surface/video_surface.dart';

void main() {
  test('mpv colours parse with and without alpha, junk is null', () {
    expect(parseMpvColor('#FFFFFF'), const Color(0xFFFFFFFF));
    expect(parseMpvColor('#CC000000'), const Color(0xCC000000));
    expect(parseMpvColor('red'), isNull);
    expect(parseMpvColor(''), isNull);
  });

  test('style comes from the mpv subtitle options; empty values keep defaults', () {
    final s = SubtitleStyle.fromMpv({
      'sub-font': 'Noto Sans',
      'sub-font-size': '50.4',
      'sub-border-size': '4',
      'sub-pos': '90',
      'sub-back-color': '#CC000000',
      'sub-color': '',
    });
    expect(s.font, 'Noto Sans');
    expect(s.size, 50.4);
    expect(s.border, 4);
    expect(s.position, 90);
    expect(s.background, const Color(0xCC000000));
    expect(s.color, const Color(0xFFFFFFFF));
    expect(s.marginY, 36);
  });

  group('VideoFrame.sizeIn', () {
    const box = Size(1920, 1080);
    test('fits a 2.4:1 film with bars', () {
      final s = const VideoFrame(aspect: 2.4).sizeIn(box);
      expect(s.width, 1920);
      expect(s.height, closeTo(800, 0.01));
    });
    test('fits a 4:3 video with side bars', () {
      final s = const VideoFrame(aspect: 4 / 3).sizeIn(box);
      expect(s.height, 1080);
      expect(s.width, closeTo(1440, 0.01));
    });
    test('zoom is log2 and pan is a fraction of the video size', () {
      const f = VideoFrame(aspect: 16 / 9, zoom: 1, panX: 0.1, panY: -0.05);
      final s = f.sizeIn(box);
      expect(s.width, closeTo(3840, 0.01));
      expect(s.height, closeTo(2160, 0.01));
      expect(f.shiftOf(s).dx, closeTo(384, 0.01));
      expect(f.shiftOf(s).dy, closeTo(-108, 0.01));
    });
    test('panscan 1 covers the box, Stretch and unknown fill it', () {
      final cover = const VideoFrame(aspect: 2.4, panscan: 1).sizeIn(box);
      expect(cover.height, 1080);
      expect(cover.width, closeTo(2592, 0.01));
      expect(const VideoFrame(aspect: 2.4, keepAspect: false).sizeIn(box), box);
      expect(const VideoFrame().sizeIn(box), box);
    });
  });

  testWidgets('the overlay shows the cue in the mpv style and clears on an empty cue', (tester) async {
    final text = StreamController<String>();
    final reads = <String>[];
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: SizedBox(
          width: 1280,
          height: 720,
          child: SubtitleOverlay(
            text: text.stream,
            read: (name) async {
              reads.add(name);
              return switch (name) {
                'sub-font-size' => '60',
                'sub-pos' => '100',
                _ => '',
              };
            },
          ),
        ),
      ),
    );
    expect(find.text('Hello'), findsNothing);

    text.add('Hello');
    await tester.pump();
    await tester.pump();
    // Border stroke + fill: two Text widgets with the cue.
    expect(find.text('Hello'), findsNWidgets(2));
    final fill = tester.widget<Text>(find.text('Hello').last);
    // mpv sizes are 720-line pixels; the test surface is 600 high.
    expect(fill.style!.fontSize, closeTo(60 * 600 / 720, 0.001));
    expect(reads, SubtitleStyle.names);

    text.add('');
    await tester.pump();
    await tester.pump();
    expect(find.text('Hello'), findsNothing);
    await text.close();
  });
}
