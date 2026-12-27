// Section P, continued: one short check per format the player must handle
// (Dolby Vision profiles, HDR kinds, lossless audio, subtitle kinds, old
// containers).
// Each format check plays its clip (with backups, see media_sources.dart)
// through the Play link page and reads mpv's own view of the file.

import 'package:contracts/contracts.dart';
import 'package:playback/src/controller/media_kit_playback_controller.dart';

import 'journey_core.dart';
import 'steps_p_engine.dart' show colourSource, playSource, untilProps;

JourneyStep _s(
  String id,
  String title,
  String action,
  String expect,
  Future<String?> Function(JourneyContext) run, [
  double limit = 0,
]) => JourneyStep(
  id: id,
  section: 'P',
  title: title,
  action: action,
  expectation: expect,
  run: run,
  limitSec: limit,
);

const _props = [
  'video-format',
  'width',
  'height',
  'container-fps',
  'video-params/gamma',
  'video-params/primaries',
  'audio-codec-name',
  'audio-params/channel-count',
  'current-tracks/sub/codec',
];

/// One format check: play [key], then [check] mpv's properties; it returns
/// null when right or the reason it is wrong.
JourneyStep _format(
  String id,
  String title,
  String key,
  String expect,
  String? Function(Map<String, String> v, MediaKitPlaybackController p) check, {
  bool selectSubtitle = false,
  bool colour = false,
  bool allowNaturalEnd = false,
  Duration minPosition = const Duration(milliseconds: 300),
}) => _s(id, title, 'Play link: $key clip', expect, (c) async {
  final (p, secs) = await playSource(c, key, minPosition: minPosition);
  try {
    if (colour) {
      // Most clips must advance through 1 s. The verified 1.137 s HDR10+
      // sample can reach natural EOF while mpv's sampled clock is 0.862 s.
      await untilProps(
        c,
        p,
        ['playback-time'],
        (v) =>
            (double.tryParse(v['playback-time'] ?? '') ?? 0) >= 1.0 ||
            (allowNaturalEnd &&
                p.currentState.isCompleted &&
                p.currentState.position >= minPosition),
        allowNaturalEnd
            ? 'playback progress or natural end'
            : 'playback-time 1 s',
        // Software-decoded 4K60 10-bit HEVC (e.g. DV 8.4 on mid-range phones
        // whose hardware decoder rejects Main 10 4K60) can take >8 s to reach 1 s.
        timeoutSec: 20,
      );
    }
    if (selectSubtitle) {
      await p.pause(); // the subtitle clips are about 1 s long
      // The track list can arrive after the first frame of these ~1 s clips.
      for (var i = 0; i < 25 && p.currentState.tracks.subtitle.isEmpty; i++) {
        await c.pause(200);
      }
      final subs = p.currentState.tracks.subtitle;
      if (subs.isEmpty) {
        final mpv = await p.readProperties(['track-list/count']);
        throw StepFail(
          'the file shows no subtitle track after 5 s (mpv track-list/count=${mpv['track-list/count']})',
        );
      }
      await p.selectTrack(
        TrackSelection(subtitle: TrackChoice.specific(subs.first.id)),
      );
      await c.pause(400);
    }
    final v = {
      ...await p.readProperties([..._props, 'sid']),
    };
    final source = colour ? colourSource(p, v) : null;
    if (selectSubtitle) {
      v['track codecs'] = p.currentState.tracks.subtitle
          .map((t) => '${t.id}:${t.codec}')
          .join(',');
    }
    c.app.logger.debug('JOURNEY mpv $v');
    final wrong = check(v, p);
    if (wrong != null) throw StepFail('$wrong; mpv says $v');
    c.measured = secs;
    return [
      if (source != null) 'colour from $source:',
      for (final e in v.entries)
        if (e.value.isNotEmpty) '${e.key}=${e.value}',
    ].join(' ');
  } finally {
    await c.goHome(); // stop the clip as soon as it has been checked
  }
}, 15);

String? _is(Map<String, String> v, String prop, String want) =>
    v[prop] == want ? null : '$prop is ${v[prop]}, expected $want';

String? _all(List<String?> checks) => checks.whereType<String>().firstOrNull;

StepList stepsPFormats() => [
  _format(
    'P30',
    'Dolby Vision profile 5',
    'dv5',
    'HEVC decodes (DV 5 has no HDR10 fallback)',
    (v, _) => _is(v, 'video-format', 'hevc'),
  ),
  _format(
    'P31',
    'Dolby Vision profile 8.1',
    'dv81',
    'HEVC with its HDR10 (PQ) base',
    (v, p) {
      // The TCL's Dolby Vision decoder never reports a transfer (mpv says bt.1886), so pq cannot be read there:
      // the HDR decision the surface took (hdrNative, BT.2020) stands for it. The step result says which.
      final hdr = p.surfaceOutput.mode.value.kind == SurfaceModeKind.hdrNative;
      final viaSurface =
          v['video-params/gamma'] != 'pq' &&
          hdr &&
          v['video-params/primaries'] == 'bt.2020';
      v['hdr via'] = viaSurface
          ? 'surface mode hdrNative + bt.2020 (gamma ${v['video-params/gamma']})'
          : 'gamma pq';
      return _all([
        _is(v, 'video-format', 'hevc'),
        viaSurface ? null : _is(v, 'video-params/gamma', 'pq'),
      ]);
    },
    colour: true,
  ),
  _format(
    'P32',
    'iPhone Dolby Vision 8.4 / HLG, 4K 60',
    'dv84_iphone',
    'HEVC with its HLG base',
    (v, _) => _all([
      _is(v, 'video-format', 'hevc'),
      _is(v, 'video-params/gamma', 'hlg'),
    ]),
    colour: true,
  ),
  _format(
    'P33',
    'Dolby Vision profile 9 (H.264 base)',
    'dv9',
    'H.264 decodes',
    (v, _) => _is(v, 'video-format', 'h264'),
  ),
  _format(
    'P34',
    'Dolby Vision profile 10 (AV1, 4K)',
    'dv10_av1',
    'AV1 decodes',
    (v, _) => _is(v, 'video-format', 'av1'),
  ),
  _format(
    'P35',
    'PGS subtitles (Blu-ray)',
    'pgs',
    'the PGS track selects',
    (v, _) => _is(v, 'current-tracks/sub/codec', 'hdmv_pgs_subtitle'),
    selectSubtitle: true,
  ),
  _format(
    'P36',
    'VobSub subtitles (DVD)',
    'vobsub',
    'the VobSub track selects',
    (v, _) => _is(v, 'current-tracks/sub/codec', 'dvd_subtitle'),
    selectSubtitle: true,
  ),
  _format(
    'P37',
    'ASS subtitles',
    'ass',
    'the ASS track selects',
    (v, _) => _is(v, 'current-tracks/sub/codec', 'ass'),
    selectSubtitle: true,
  ),
  _format(
    'P38',
    'HLG HDR',
    'hlg',
    'HLG transfer, BT.2020',
    (v, _) => _all([
      _is(v, 'video-params/gamma', 'hlg'),
      _is(v, 'video-params/primaries', 'bt.2020'),
    ]),
    colour: true,
  ),
  _format(
    'P39',
    'HDR10+',
    'hdr10plus',
    'PQ transfer, BT.2020',
    (v, _) => _all([
      _is(v, 'video-params/gamma', 'pq'),
      _is(v, 'video-params/primaries', 'bt.2020'),
    ]),
    colour: true,
    allowNaturalEnd: true,
  ),
  _format(
    'P40',
    'TrueHD Atmos',
    'truehd_atmos',
    'the TrueHD track plays',
    (v, _) => _is(v, 'audio-codec-name', 'truehd'),
  ),
  _format(
    'P41',
    'VC-1 video with TrueHD 5.1',
    'truehd_vc1',
    'VC-1 and TrueHD decode',
    (v, _) => _all([
      _is(v, 'video-format', 'vc1'),
      _is(v, 'audio-codec-name', 'truehd'),
    ]),
  ),
  _format(
    'P42',
    'DTS-HD Master Audio 7.1',
    'dtshd_ma',
    'DTS decodes, 8 channels',
    (v, _) => _all([
      _is(v, 'audio-codec-name', 'dts'),
      _is(v, 'audio-params/channel-count', '8'),
    ]),
  ),
  _format(
    'P43',
    'DTS:X',
    'dtsx',
    'DTS decodes',
    (v, _) => _is(v, 'audio-codec-name', 'dts'),
  ),
  _format(
    'P44',
    'AV1 10-bit',
    'av1',
    'AV1 decodes',
    (v, _) => _is(v, 'video-format', 'av1'),
  ),
  _format(
    'P45',
    'VP9 profile 2 (10-bit)',
    'vp9',
    'VP9 decodes',
    (v, _) => _is(v, 'video-format', 'vp9'),
  ),
  _format(
    'P46',
    'CEA-608 closed captions',
    'cea608',
    'the captions show up as a subtitle track',
    (v, p) => p.currentState.tracks.subtitle.isNotEmpty
        ? null
        : 'no caption track offered (CEA-608 inside the H.264 stream)',
  ),
  _format(
    'P47',
    'MPEG-2 1080i broadcast capture',
    'mpeg2_1080i',
    'MPEG-2 decodes at 1920x1080',
    (v, _) =>
        _all([_is(v, 'video-format', 'mpeg2video'), _is(v, 'width', '1920')]),
  ),
  _format(
    'P48',
    'H.264 1080i 25',
    'h264_1080i25',
    'interlaced H.264 decodes at 1920x1080',
    (v, _) => _all([_is(v, 'video-format', 'h264'), _is(v, 'width', '1920')]),
  ),
  _format(
    'P49',
    'Xvid AVI',
    'xvid_avi',
    'MPEG-4 Part 2 decodes',
    (v, _) => _is(v, 'video-format', 'mpeg4'),
  ),
  _format(
    'P51',
    '240p low bitrate',
    'low_240p',
    '240 lines high',
    (v, _) => _is(v, 'height', '240'),
  ),
  _format('P52', '4K 59.94 fps', 'uhd_5994', '3840 wide at 59.94 fps', (v, _) {
    final fps = double.tryParse(v['container-fps'] ?? '') ?? 0;
    return _all([
      _is(v, 'width', '3840'),
      (fps - 59.94).abs() < 0.05
          ? null
          : 'container-fps is $fps, expected 59.94',
    ]);
  }),
  _format(
    'P53',
    'MOV with MP3 audio',
    'mov_mp3',
    'MP3 decodes',
    (v, _) => _is(v, 'audio-codec-name', 'mp3'),
  ),
];
