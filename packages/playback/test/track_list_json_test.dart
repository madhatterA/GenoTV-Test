import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:playback/src/tracks/track_mapper.dart';

void main() {
  test('track-list JSON maps video, both audio tracks and subtitles', () {
    const json = '[{"id":1,"type":"video","codec":"h264"},'
        '{"id":1,"type":"audio","lang":"eng","codec":"ac3","default":true},'
        '{"id":2,"type":"audio","lang":"eng","codec":"aac","title":"Stereo"},'
        '{"id":1,"type":"sub","lang":"fas","codec":"subrip"},'
        '{"id":2,"type":"sub","codec":"dvd_subtitle"}]';
    final t = tracksFromTrackListJson(json);
    expect(t.video.single.codec, 'h264');
    expect(t.audio.map((a) => a.id), ['1', '2']);
    expect(t.audio.first.isDefault, isTrue);
    expect(t.audio.last.title, 'Stereo');
    expect(t.subtitle.map((s) => s.codec), ['subrip', 'dvd_subtitle']);
    expect(t.subtitle.first.type, TrackType.subtitle);
  });
}
