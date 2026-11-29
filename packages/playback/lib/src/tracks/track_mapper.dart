import 'dart:convert';

import 'package:contracts/contracts.dart';
import 'package:media_kit/media_kit.dart' as mk;

TrackList mapTracks(mk.Tracks tracks) => TrackList(
  video: tracks.video.where(_isReal).map(_video).toList(growable: false),
  audio: tracks.audio.where(_isReal).map(_audio).toList(growable: false),
  subtitle: tracks.subtitle
      .where(_isReal)
      .map(_subtitle)
      .toList(growable: false),
);

bool _isReal(dynamic track) => track.id != 'auto' && track.id != 'no';

Track _video(mk.VideoTrack track) => Track(
  id: track.id,
  type: TrackType.video,
  title: track.title,
  language: track.language,
  codec: track.codec,
  isDefault: track.isDefault ?? false,
);

Track _audio(mk.AudioTrack track) => Track(
  id: track.id,
  type: TrackType.audio,
  title: track.title,
  language: track.language,
  codec: track.codec,
  isDefault: track.isDefault ?? false,
);

Track _subtitle(mk.SubtitleTrack track) => Track(
  id: track.id,
  type: TrackType.subtitle,
  title: track.title,
  language: track.language,
  codec: track.codec,
  isDefault: track.isDefault ?? false,
);

TrackChoice _choice(String id) => switch (id) {
  'auto' => const TrackChoice.auto(),
  'no' => const TrackChoice.off(),
  _ => TrackChoice.specific(id),
};

TrackSelection mapSelection(mk.Track track) => TrackSelection(
  video: _choice(track.video.id),
  audio: _choice(track.audio.id),
  subtitle: _choice(track.subtitle.id),
);

/// The engine's `track-list` property (JSON) as a [TrackList]: the same tracks
/// [mapTracks] gives, read directly. A reused engine reopening the same file
/// sees an unchanged track-list and sends no change event (G8b, 2026-11-09).
TrackList tracksFromTrackListJson(String json) {
  final video = <Track>[], audio = <Track>[], subtitle = <Track>[];
  for (final t in jsonDecode(json) as List) {
    if (t is! Map) continue;
    final (type, list) = switch (t['type']) {
      'video' => (TrackType.video, video),
      'audio' => (TrackType.audio, audio),
      'sub' => (TrackType.subtitle, subtitle),
      _ => (null, null),
    };
    if (type == null || list == null) continue;
    list.add(Track(
      id: '${t['id']}',
      type: type,
      title: t['title'] as String?,
      language: t['lang'] as String?,
      codec: t['codec'] as String?,
      isDefault: t['default'] == true,
    ));
  }
  return TrackList(video: video, audio: audio, subtitle: subtitle);
}
