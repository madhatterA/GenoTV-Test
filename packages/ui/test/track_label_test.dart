import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/src/player/track_panel.dart';

Track _t({String? title, String? language, String? codec}) => Track(
  id: '1',
  type: TrackType.subtitle,
  title: title,
  language: language,
  codec: codec,
  isDefault: false,
);

void main() {
  test('a codec-named title is replaced by the language', () {
    final l = trackLabel(_t(title: 'SubRip', language: 'eng', codec: 'subrip'));
    expect(l.title, 'English');
    expect(l.detail, 'ENG · subrip');
  });

  test('persian and unknown tags', () {
    expect(trackLabel(_t(title: 'SubRip', language: 'fas')).title, 'Persian');
    expect(trackLabel(_t(language: 'swe', codec: 'ass')).title, 'SWE');
  });

  test('an informative title is kept and gets the language', () {
    expect(
      trackLabel(_t(title: 'Forced', language: 'eng', codec: 'subrip')).title,
      'English — Forced',
    );
    expect(
      trackLabel(_t(title: 'English SDH', language: 'eng')).title,
      'English SDH',
    );
  });

  test('codec only when nothing else exists', () {
    expect(trackLabel(_t(codec: 'subrip')).title, 'subrip');
    expect(trackLabel(_t(title: 'SubRip', codec: 'subrip')).title, 'subrip');
    expect(trackLabel(_t(language: 'und', codec: 'ass')).title, 'ass');
  });
}
