import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/subtitle_online.dart';
import 'package:video_player/subtitle_import.dart'
    show SubtitleEntry, stageSubtitles;

SubtitleEntry _e(String n) => (name: n, bytes: Uint8List(0));

void main() {
  test('season zip: the entry for the playing episode is chosen', () {
    final zip = [
      _e('Show.S01E01.srt'),
      _e('Show.S01E02.srt'),
      _e('Show.S02E02.srt'),
      _e('Show.1x03.srt'),
    ];
    expect(OnlineSubtitles.pickEntry(zip, 1, 2).name, 'Show.S01E02.srt');
    expect(OnlineSubtitles.pickEntry(zip, 2, 2).name, 'Show.S02E02.srt');
    expect(OnlineSubtitles.pickEntry(zip, 1, 3).name, 'Show.1x03.srt');
    expect(OnlineSubtitles.pickEntry(zip, 9, 9).name, 'Show.S01E01.srt');
    expect(OnlineSubtitles.pickEntry(zip, null, null).name, 'Show.S01E01.srt');
  });

  test('Windows-1256 bytes are staged as UTF-8 Persian', () async {
    final staged = await stageSubtitles([
      (name: 'fa.srt', bytes: Uint8List.fromList([0xC7, 0xE1, 0xD3, 0xE1, 0xC7, 0xE3])),
    ]);
    final text = await File.fromUri(staged.first.uri).readAsString();
    expect(RegExp(r'[\u0600-\u06FF]{4}').hasMatch(text), isTrue, reason: text);
  });
}
